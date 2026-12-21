# frozen_string_literal: true

require_relative "test_helper"

# With the mondrian.expCache.calculatedMembers.enable property, RolapEvaluator
# caches the value of a calculated member whose formula does not depend on the
# current member of all hierarchies. The value is reused for all current
# members of the hierarchies that the formula does not depend on.
# The profiling timing counts the evaluations of the calculated member formula.
describe "Calculated member cache" do
  before(:all) do
    declared_member_name_class =
      declared_member_udf_class_name('DeclaredMemberName', Java::mondrian.olap.type.StringType.new, &:getName)
    declared_member_set_class = declared_member_udf_class_name(
      'DeclaredMemberSet', Java::mondrian.olap.type.SetType.new(Java::mondrian.olap.type.MemberType::Unknown)
    ) { |member| java.util.ArrayList.new([member]) }
    @counted_members = counted_members = []
    member_type = Java::mondrian.olap.type.MemberType::Unknown
    counted_member_class = declared_member_udf_class_name('CountedMember', member_type) do |member|
      counted_members << member
      member
    end
    schema = define_schema do
      cube 'Sales' do
        table 'sales_fact_1997'
        dimension 'Gender', foreign_key: 'customer_id' do
          hierarchy has_all: true, all_member_name: 'All Genders', primary_key: 'customer_id' do
            table 'customer'
            level 'Gender', column: 'gender', unique_members: true
          end
        end
        dimension 'Marital Status', foreign_key: 'customer_id' do
          hierarchy has_all: true, all_member_name: 'All Marital Status', primary_key: 'customer_id' do
            table 'customer'
            level 'Marital Status', column: 'marital_status', unique_members: true
          end
        end
        measure 'Unit Sales', column: 'unit_sales', aggregator: 'sum'
      end
      # Mondrian assumes that a function which does not implement HierarchyDependentFunction depends on all hierarchies.
      user_defined_function 'MemberName' do
        ruby do
          parameters :member
          returns :string
          def call(member)
            member.getName
          end
        end
      end
      # Mondrian adds the dependencies of the arguments to the dependencies which the function declares.
      user_defined_function 'DeclaredMemberName', class_name: declared_member_name_class
      user_defined_function 'DeclaredMemberSet', class_name: declared_member_set_class
      user_defined_function 'CountedMember', class_name: counted_member_class
    end
    @olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(schema: schema))
    @properties = Java::mondrian.olap.MondrianProperties.instance
    @cache_enabled_before = @properties.EnableCalculatedMemberCache.get
    @reuse_check_before = @properties.ExpCacheReuseCheckMinStoredValues.get
  end

  after(:all) do
    @properties.EnableCalculatedMemberCache.set(@cache_enabled_before)
    @properties.ExpCacheReuseCheckMinStoredValues.set(@reuse_check_before)
    @olap.close
  end

  # Returns the Java class name of a function with a member argument which declares no hierarchy dependencies.
  # The block returns the result for the member.
  # The Ruby UDF of the schema definition cannot implement a second interface, because the Java class which
  # become_java! generates for it then has no methods of the UserDefinedFunction interface.
  def declared_member_udf_class_name(name, return_type, &result)
    class_loader = JRuby.runtime.jruby_class_loader
    type_array_class = java.lang.Class.forName('[Lmondrian.olap.type.Type;', true, class_loader)
    argument_array_class = java.lang.Class.forName('[Lmondrian.spi.UserDefinedFunction$Argument;', true, class_loader)
    string_array_class = java.lang.Class.forName('[Ljava.lang.String;', true, class_loader)
    expression_array_class = java.lang.Class.forName('[Lmondrian.olap.Exp;', true, class_loader)
    udf_class = Class.new do
      include Java::mondrian.spi.UserDefinedFunction
      include Java::mondrian.spi.HierarchyDependentFunction

      define_method(:getName) { name }
      add_method_signature 'getName', [java.lang.String]
      def getDescription = getName
      add_method_signature 'getDescription', [java.lang.String]
      def getSyntax = Java::mondrian.olap.Syntax::Function
      add_method_signature 'getSyntax', [Java::mondrian.olap.Syntax]
      def getParameterTypes = [Java::mondrian.olap.type.MemberType::Unknown].to_java(Java::mondrian.olap.type.Type)
      add_method_signature 'getParameterTypes', [type_array_class]
      define_method(:getReturnType) { |_parameter_types| return_type }
      add_method_signature 'getReturnType', [Java::mondrian.olap.type.Type, type_array_class]
      def getReservedWords = nil
      add_method_signature 'getReservedWords', [string_array_class]
      define_method(:execute) { |evaluator, arguments| result.call(arguments[0].evaluate(evaluator)) }
      add_method_signature 'execute', [java.lang.Object, Java::mondrian.olap.Evaluator, argument_array_class]
      def dependsOn(_hierarchy, _arguments) = false
      add_method_signature 'dependsOn', [java.lang.Boolean::TYPE, Java::mondrian.olap.Hierarchy, expression_array_class]
    end
    udf_class.become_java!(false).getName
  end

  before do
    @properties.EnableCalculatedMemberCache.set(true)
    flush_cells
  end

  # The profiling timing counts an evaluation also in the first pass when the cells which it reads are already loaded.
  # Each test starts without loaded cells, so the count does not depend on the order of the tests.
  def flush_cells
    cube = @olap.cube('Sales').raw_cube.unwrap(Java::MondrianOlap::Cube.java_class)
    cache_control = @olap.raw_cache_control
    cache_control.flush(cache_control.create_measures_region(cube))
  end

  # Returns the values of four cells, two genders by two marital statuses, and the number of formula evaluations.
  def gender_by_marital_status_values(formula)
    result = @olap.execute(<<~MDX, profiling: true)
      WITH MEMBER [Measures].[m] AS '#{formula}'
      SELECT [Marital Status].[Marital Status].Members ON COLUMNS,
        [Gender].[Gender].Members ON ROWS
      FROM [Sales]
      WHERE [Measures].[m]
    MDX
    [result.values, result.profiling_timing_string[/\[Measures\]\.\[m\] invoked (\d+) times/, 1].to_i]
  end

  it "should evaluate a formula once for each member of the hierarchies it depends on" do
    assert_equal [[%w(F F), %w(M M)], 2], gender_by_marital_status_values("[Gender].CurrentMember.Name")
  end

  it "should evaluate a formula for each cell when the cache is disabled" do
    @properties.EnableCalculatedMemberCache.set(false)
    assert_equal [[%w(F F), %w(M M)], 4], gender_by_marital_status_values("[Gender].CurrentMember.Name")
  end

  it "should evaluate a formula for each cell when a function does not declare its dependencies" do
    assert_equal [[%w(F F), %w(M M)], 4], gender_by_marital_status_values("MemberName([Gender].CurrentMember)")
  end

  it "should evaluate a function which declares its dependencies once for each member of its argument hierarchies" do
    assert_equal [[%w(F F), %w(M M)], 2], gender_by_marital_status_values("DeclaredMemberName([Gender].CurrentMember)")
  end

  it "should evaluate a set function which declares its dependencies once for each member of its argument hierarchies" do
    formula = "DeclaredMemberSet([Gender].CurrentMember).Item(0).Name"
    assert_equal [[%w(F F), %w(M M)], 2], gender_by_marital_status_values(formula)
  end

  it "should evaluate a formula with a cell value for each cell" do
    formula = %q([Gender].CurrentMember.Name || [Measures].[Unit Sales])
    assert_equal [[%w(F65336 F66222), %w(M66460 M68755)], 4], gender_by_marital_status_values(formula)
  end

  # The tuple does not depend on the Marital Status hierarchy. A cell lookup is cheaper than the cache key, which
  # has the current member of each other hierarchy.
  it "should evaluate a tuple formula for each cell" do
    formula = "([Measures].[Unit Sales], [Marital Status].[M])"
    assert_equal [[[65336.0, 65336.0], [66460.0, 66460.0]], 4], gender_by_marital_status_values(formula)
  end

  # The Levels function with a string argument returns a level whose hierarchy is not known when Mondrian compiles
  # the formula. ParallelPeriod then reads the current member of that hierarchy when it evaluates the formula.
  it "should evaluate a parallel period of a level from a string for each cell" do
    formula = %q(ParallelPeriod(Levels("[Gender].[Gender]")).Name)
    assert_equal [[%w(#null #null), %w(F F)], 4], gender_by_marital_status_values(formula)
  end

  it "should evaluate periods to date of a level from a string for each cell" do
    formula = %q(Tail(PeriodsToDate(Levels("[Gender].[Gender]"))).Item(0).Name)
    assert_equal [[%w(F F), %w(M M)], 4], gender_by_marital_status_values(formula)
  end

  it "should evaluate Existing with the dependencies of its set argument" do
    formula = %q(Count(Existing Filter([Gender].[Gender].Members, [Measures].[Unit Sales] > 66000)))
    assert_equal [[[0, 1], [1, 1]], 4], gender_by_marital_status_values(formula)
  end

  # The set of the Rank depends on Marital Status, which the member and the sort key do not use.
  it "should evaluate Rank with the dependencies of its set argument" do
    formula = 'Rank([Gender].[M], Filter([Gender].[Gender].Members, [Marital Status].CurrentMember.Name = "S" OR ' \
      '[Gender].CurrentMember.Name = "M"), IIf([Gender].CurrentMember.Name = "M", 1, 2))'
    assert_equal [[[1, 2], [1, 2]], 4], gender_by_marital_status_values(formula)
  end

  it "should evaluate a named set current tuple for each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Is M] AS 'IIf([Genders].Current.Name = "M", 1, 0)'
      MEMBER [Measures].[M Count] AS 'Sum([Genders], [Measures].[Is M])'
      SELECT {[Measures].[M Count]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 1, result.values.first
  end

  # The tuple sets the Gender context, so the formula of [Ordinal of All] does not depend on Gender.
  it "should evaluate a named set current ordinal through a tuple for each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ordinal] AS '[Genders].CurrentOrdinal'
      MEMBER [Measures].[Ordinal of All] AS '([Measures].[Ordinal], [Gender].[All Genders]) + 0'
      MEMBER [Measures].[Ordinals] AS 'Sum([Genders], [Measures].[Ordinal of All])'
      SELECT {[Measures].[Ordinals]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 1, result.values.first
  end

  # The tuple sets the Gender context, so the formula of [Is M of All] does not depend on Gender.
  it "should evaluate a named set current tuple through a tuple for each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Is M] AS 'IIf([Genders].Current.Name = "M", 1, 0)'
      MEMBER [Measures].[Is M of All] AS '([Measures].[Is M], [Gender].[All Genders]) + 0'
      MEMBER [Measures].[M Count] AS 'Sum([Genders], [Measures].[Is M of All])'
      SELECT {[Measures].[M Count]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 1, result.values.first
  end

  # The check of each formula does not follow StrToMember, so the query check turns off the cache.
  it "should evaluate a named set current ordinal through StrToMember for each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ordinal] AS '[Genders].CurrentOrdinal'
      MEMBER [Measures].[Ordinal of All] AS '(StrToMember("[Measures].[Ordinal]"), [Gender].[All Genders]) + 0'
      MEMBER [Measures].[Ordinals] AS 'Sum([Genders], [Measures].[Ordinal of All])'
      SELECT {[Measures].[Ordinals]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 1, result.values.first
  end

  it "should evaluate a named set current ordinal for each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ordinal] AS '[Genders].CurrentOrdinal'
      MEMBER [Measures].[Ordinals] AS 'Sum([Genders], [Measures].[Ordinal])'
      SELECT {[Measures].[Ordinals]} ON COLUMNS
      FROM [Sales]
    MDX
    # The ordinals are 0, 1 and 2, the first two in the same Gender context.
    assert_equal 3, result.values.first
  end

  describe "with the reuse check" do
    before(:all) do
      @reuse_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS)
    end

    after(:all) do
      @reuse_olap.close
    end

    after do
      @properties.ExpCacheReuseCheckMinStoredValues.set(@reuse_check_before)
    end

    # Returns the state names of the rows and the number of formula evaluations. The formula does not depend on
    # the quarter, so a state name is evaluated once when the cache stores it.
    def state_name_evaluations(rows)
      result = @reuse_olap.execute(<<~MDX, profiling: true)
        WITH MEMBER [Measures].[m] AS '[Customers].CurrentMember.Name'
        SELECT {[Measures].[m]} ON COLUMNS, #{rows} ON ROWS
        FROM [Sales]
      MDX
      [result.values.flatten, result.profiling_timing_string[/\[Measures\]\.\[m\] invoked (\d+) times/, 1].to_i]
    end

    let(:states) { "{[Customers].[USA].[CA], [Customers].[USA].[OR], [Customers].[USA].[WA]}" }
    let(:quarters) { "{[Time].[1997].[Q1], [Time].[1997].[Q2]}" }

    # The first quarter stores two state names without reuse, so the third state name is not stored.
    it "should stop storing the values of a formula after the minimum stored values without reuse" do
      @properties.ExpCacheReuseCheckMinStoredValues.set(2)
      assert_equal [%w(CA OR WA CA OR WA), 4], state_name_evaluations("Crossjoin(#{quarters}, #{states})")
    end

    # Each state name is reused in the second quarter before the next state name is stored.
    it "should keep storing the values of a formula which are reused" do
      @properties.ExpCacheReuseCheckMinStoredValues.set(2)
      assert_equal [%w(CA CA OR OR WA WA), 3], state_name_evaluations("Crossjoin(#{states}, #{quarters})")
    end

    # Each test starts without loaded cells, so the first pass stores two temporary values without reuse, which
    # reaches the minimum. The second pass stores and reuses the values again. The tuple sets the Gender member, so
    # the formula depends only on Marital Status.
    it "should store the values of a formula again after the temporary values of a pass" do
      @properties.ExpCacheReuseCheckMinStoredValues.set(2)
      formula = '[Marital Status].CurrentMember.Name || IIf(([Measures].[Unit Sales], [Gender].[All Genders]) > 0, "", "x")'
      assert_equal [[%w(M S), %w(M S)], 2], gender_by_marital_status_values(formula)
    end

    # Identical Descendants calls share the cached lists, so the hits of the second call count for the first call,
    # which stores the lists. The member argument depends on Gender and Marital Status, so each cell has its own list.
    it "should share the reuse counts of identical Descendants calls" do
      @properties.EnableCalculatedMemberCache.set(false)
      @properties.ExpCacheReuseCheckMinStoredValues.set(4)
      @counted_members.clear
      descendants = "Descendants(IIf([Gender].CurrentMember.Name = \"F\", CountedMember([Marital Status].CurrentMember), " \
        "CountedMember([Marital Status].CurrentMember)).Parent, [Marital Status].[Marital Status])"
      values, _evaluations = gender_by_marital_status_values("#{descendants}.Item(1).Name || #{descendants}.Item(0).Name")
      assert_equal [[%w(SM SM), %w(SM SM)], 4], [values, @counted_members.size]
    end

    # The descendants of the All member are two marital statuses, which count as two stored values. The member
    # argument is evaluated only when the descendants are not in the cache. Item is not an aggregate function, which
    # would cache its set argument with Cache().
    it "should count the members of a stored Descendants list as values" do
      @properties.EnableCalculatedMemberCache.set(false)
      @properties.ExpCacheReuseCheckMinStoredValues.set(2)
      @counted_members.clear
      values, _evaluations = gender_by_marital_status_values(
        "Descendants(CountedMember([Marital Status].CurrentMember).Parent, [Marital Status].[Marital Status]).Item(1).Name"
      )
      assert_equal [[%w(S S), %w(S S)], 3], [values, @counted_members.size]
    end
  end

  # The formula sets the Marital Status member, so the cache reuses its value for all Marital Status members.
  # Each query must return the same values with and without the cache.
  describe "in FoodMart queries" do
    before(:all) do
      @foodmart_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS)
    end

    after(:all) do
      @foodmart_olap.role_name = nil
      @foodmart_olap.close
    end

    # Returns the values and the number of formula evaluations without and with the cache. Each query starts without
    # loaded cells, so that both queries have the same evaluation passes.
    def results_without_and_with_cache(select)
      [false, true].map do |enabled|
        @properties.EnableCalculatedMemberCache.set(enabled)
        @foodmart_olap.raw_cache_control.flushSchemaCache
        result = @foodmart_olap.execute(<<~MDX, profiling: true)
          WITH MEMBER [Measures].[m] AS '([Measures].[Unit Sales], [Marital Status].[M]) + 0'
          #{select}
        MDX
        [result.values, result.profiling_timing_string[/\[Measures\]\.\[m\] invoked (\d+) times/, 1].to_i]
      end
    end

    def assert_same_values_with_cache(select)
      (without_cache, evaluations_without_cache), (with_cache, evaluations_with_cache) =
        results_without_and_with_cache(select)
      refute_empty without_cache.flatten.compact
      assert_equal without_cache, with_cache
      assert_operator evaluations_with_cache, :<, evaluations_without_cache
    end

    it "should return the same values with a compound slicer" do
      assert_same_values_with_cache <<~MDX
        SELECT {[Measures].[m]} ON COLUMNS, [Marital Status].[Marital Status].Members ON ROWS
        FROM [Sales]
        WHERE {[Time].[1997].[Q1], [Time].[1997].[Q2]}
      MDX
    end

    it "should return the same values on a NON EMPTY axis" do
      assert_same_values_with_cache <<~MDX
        SELECT {[Measures].[m]} ON COLUMNS,
          NON EMPTY Crossjoin([Marital Status].[Marital Status].Members, [Store].[Store State].Members) ON ROWS
        FROM [Sales]
      MDX
    end

    it "should return the same values with a role" do
      @foodmart_olap.role_name = "California manager"
      assert_same_values_with_cache <<~MDX
        SELECT {[Measures].[m]} ON COLUMNS,
          Crossjoin([Marital Status].[Marital Status].Members, [Store].[Store City].Members) ON ROWS
        FROM [Sales]
      MDX
    ensure
      @foodmart_olap.role_name = nil
    end

    it "should return the same values in a virtual cube" do
      assert_same_values_with_cache <<~MDX
        SELECT {[Measures].[m], [Measures].[Warehouse Sales]} ON COLUMNS,
          Crossjoin([Marital Status].[Marital Status].Members, [Product].[Product Family].Members) ON ROWS
        FROM [Warehouse and Sales]
      MDX
    end
  end

  # With a partial rollup, the member reader returns a new LimitedRollupMember object for USA on each read.
  describe "with a role with a partial rollup" do
    before(:all) do
      schema = define_schema do
        cube 'Sales' do
          table 'sales_fact_1997'
          dimension 'Store', foreign_key: 'store_id' do
            hierarchy has_all: true, all_member_name: 'All Stores', primary_key: 'store_id' do
              table 'store'
              level 'Store Country', column: 'store_country', unique_members: true
              level 'Store State', column: 'store_state', unique_members: true
            end
          end
          dimension 'Gender', foreign_key: 'customer_id' do
            hierarchy has_all: true, all_member_name: 'All Genders', primary_key: 'customer_id' do
              table 'customer'
              level 'Gender', column: 'gender', unique_members: true
            end
          end
          measure 'Unit Sales', column: 'unit_sales', aggregator: 'sum'
        end
        role 'California' do
          schema_grant access: 'none' do
            cube_grant cube: 'Sales', access: 'all' do
              hierarchy_grant hierarchy: '[Store]', access: 'custom', rollup_policy: 'partial' do
                member_grant member: '[Store].[USA].[CA]', access: 'all'
              end
            end
          end
        end
      end
      @role_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(schema: schema))
      @role_olap.role_name = 'California'
    end

    after(:all) do
      @role_olap.close
    end

    # The Gender condition makes the Filter set depend on Gender, so the Filter reads the countries for each column.
    it "should reuse the value of a calculated measure for a new object of the same member" do
      result = @role_olap.execute(<<~MDX, profiling: true)
        WITH MEMBER [Measures].[Store Name] AS '[Store].CurrentMember.Name'
        MEMBER [Measures].[m] AS
          'Count(Filter([Store].[Store Country].Members, Len([Measures].[Store Name]) > 0 AND
            Len([Gender].CurrentMember.Name) > 0))'
        SELECT [Gender].[Gender].Members ON COLUMNS
        FROM [Sales]
        WHERE [Measures].[m]
      MDX
      evaluations = result.profiling_timing_string[/\[Measures\]\.\[Store Name\] invoked (\d+) times/, 1].to_i
      assert_equal [[1, 1], 1], [result.values, evaluations]
    end
  end
end
