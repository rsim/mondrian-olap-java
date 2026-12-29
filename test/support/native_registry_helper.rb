# frozen_string_literal: true

# InvocationHandler for the package-private RolapNative.Listener interface.
# Tracks whether native evaluation was used (foundEvaluator) and whether
# it executed SQL (executingSql).
class NativeListenerHandler
  include java.lang.reflect.InvocationHandler

  attr_reader :evaluator_found
  attr_accessor :execute_sql

  def initialize
    @evaluator_found = false
    @execute_sql = false
  end

  def invoke(_proxy, method, _args)
    case method.getName
    when "foundEvaluator" then @evaluator_found = true
    when "executingSql" then @execute_sql = true
    end
    nil
  end
end

# Reflection helpers for the package-private RolapNativeRegistry API.
# Mirrors the native evaluation checks of Java's BatchTestCase.
module NativeRegistryHelper
  def invoke_method(object, method_name, param_types = [], *args)
    cls = object.getClass
    method = nil
    while cls
      begin
        method = cls.getDeclaredMethod(method_name, param_types.to_java(java.lang.Class))
        break
      rescue java.lang.NoSuchMethodException
        cls = cls.getSuperclass
      end
    end
    raise "Method #{method_name} not found on #{object.getClass.getName}" unless method
    method.setAccessible(true)
    args.empty? ? method.invoke(object) : method.invoke(object, *args)
  end

  def get_native_registry(olap)
    schema = olap.raw_mondrian_connection.getSchema
    invoke_method(schema, "getNativeRegistry")
  end

  def native_enabled?(registry)
    invoke_method(registry, "isEnabled")
  end

  def set_native_enabled(registry, enabled)
    invoke_method(registry, "setEnabled", [java.lang.Boolean::TYPE], enabled)
  end

  def set_native_listener(registry, listener)
    listener_class = java.lang.Class.forName(
      "mondrian.rolap.RolapNative$Listener", true, registry.getClass.getClassLoader
    )
    invoke_method(registry, "setListener", [listener_class], listener)
  end

  def set_native_hard_cache(registry, hard)
    invoke_method(registry, "useHardCache", [java.lang.Boolean::TYPE], hard)
  end

  def create_native_listener(registry)
    class_loader = registry.getClass.getClassLoader
    listener_interface = java.lang.Class.forName(
      "mondrian.rolap.RolapNative$Listener", true, class_loader
    )
    handler = NativeListenerHandler.new
    proxy = java.lang.reflect.Proxy.newProxyInstance(
      class_loader,
      [listener_interface].to_java(java.lang.Class),
      handler
    )
    [proxy, handler]
  end

  # Connects to a new schema, as Java TestContext.withSchemaPool(false). The
  # schema reads the native properties when it is created.
  def with_fresh_connection(params = CONNECTION_PARAMS)
    Mondrian::OLAP::Connection.flush_schema_cache
    olap = Mondrian::OLAP::Connection.create(params)
    yield olap
  ensure
    olap&.close
  end

  # Matches Java BatchTestCase.getRowCount: the number of positions on the last axis.
  def row_count_of(result)
    axes = result.raw_cell_set.getAxes
    axes.get(axes.size - 1).getPositions.size
  end

  # Verifies the number of positions on the last axis with a result limit.
  # Matches Java BatchTestCase.TestCase#run.
  def execute_test_case(olap, result_limit, row_count, mdx)
    with_properties(ResultLimit: result_limit) do
      result = olap.execute(mdx)
      assert_equal row_count, row_count_of(result)
      result
    end
  end

  # Verifies that MDX is NOT executed natively.
  # Matches Java BatchTestCase.checkNotNative.
  def check_not_native(row_count, mdx, expected_result = nil, params: CONNECTION_PARAMS)
    with_fresh_connection(params) do |olap|
      registry = get_native_registry(olap)
      proxy, handler = create_native_listener(registry)
      set_native_listener(registry, proxy)
      begin
        actual = format_result(execute_test_case(olap, 0, row_count, mdx))
        assert_equal false, handler.evaluator_found, "Should not be executed native"
        assert_like expected_result, actual if expected_result
      ensure
        set_native_listener(registry, nil)
      end
    end
  end

  # Verifies that MDX IS executed natively, that the second run gets the
  # result from the cache, and that the interpreter gives the same result.
  # Matches Java BatchTestCase.checkNative.
  def check_native(result_limit, row_count, mdx, expected_result = nil, params: CONNECTION_PARAMS)
    native_result = with_fresh_connection(params) do |olap|
      registry = get_native_registry(olap)
      set_native_hard_cache(registry, true)
      proxy, handler = create_native_listener(registry)
      set_native_listener(registry, proxy)
      begin
        result = format_result(execute_test_case(olap, result_limit, row_count, mdx))
        assert_equal true, handler.evaluator_found, "Expected native execution of #{mdx}"
        assert_equal true, handler.execute_sql, "Cache is empty: expected SQL query to be executed"
        if mondrian_property(:EnableRolapCubeMemberCache).get
          handler.execute_sql = false
          execute_test_case(olap, result_limit, row_count, mdx)
          assert_equal false, handler.execute_sql, "Expected result from cache when query runs twice"
        end
        result
      ensure
        set_native_listener(registry, nil)
        set_native_hard_cache(registry, false)
      end
    end

    interpreted_result = with_fresh_connection(params) do |olap|
      registry = get_native_registry(olap)
      proxy, handler = create_native_listener(registry)
      set_native_listener(registry, proxy)
      set_native_enabled(registry, false)
      begin
        result = format_result(olap.execute(mdx))
        assert_equal false, handler.evaluator_found, "Did not expect native execution"
        result
      ensure
        set_native_enabled(registry, true)
        set_native_listener(registry, nil)
      end
    end

    if expected_result
      assert_like expected_result, native_result,
        "Native implementation returned different result than expected; MDX=#{mdx}"
      assert_like expected_result, interpreted_result,
        "Interpreter implementation returned different result than expected; MDX=#{mdx}"
    end
    assert_equal interpreted_result, native_result,
      "Native implementation returned different result than interpreter; MDX=#{mdx}"
  end
end
