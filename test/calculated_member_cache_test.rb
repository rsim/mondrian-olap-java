# frozen_string_literal: true

require_relative "test_helper"

# With the mondrian.expCache.calculatedMembers.enable property, RolapEvaluator
# caches the value of a calculated member whose formula does not depend on the
# current member of all hierarchies. The value is reused for all current
# members of the hierarchies that the formula does not depend on.
# The profiling timing counts the evaluations of the calculated member formula.
describe "Calculated member cache" do
  before(:all) do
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
    end
    @olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(schema: schema))
    @properties = Java::mondrian.olap.MondrianProperties.instance
    @cache_enabled_before = @properties.EnableCalculatedMemberCache.get
  end

  after(:all) do
    @properties.EnableCalculatedMemberCache.set(@cache_enabled_before)
    @olap.close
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
end
