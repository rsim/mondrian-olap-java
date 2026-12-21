# frozen_string_literal: true

require_relative "test_helper"

# Mondrian caches the set argument of Sum, Count and other aggregate functions within a query. The cache shares
# the result of identical set expressions. The profiling timing counts the evaluations of a calculated member.
describe "Expression cache" do
  before(:all) do
    @properties = Java::mondrian.olap.MondrianProperties.instance
    @native_filter_before = @properties.EnableNativeFilter.get
    # A native filter evaluates the condition in SQL, then the profiling timing does not count the evaluations.
    # The schema reads the property when it is created, so the pooled schema is created again.
    @properties.EnableNativeFilter.set(false)
    create_olap_connection
    @olap.flush_schema
    @olap.close
    create_olap_connection
  end

  after(:all) do
    @properties.EnableNativeFilter.set(@native_filter_before)
    @olap.flush_schema
    @olap.close
  end

  let(:cities_with_sales) { "Filter([Customers].[City].Members, [Measures].[Has Sales] = 1)" }

  # The profiling timing counts an evaluation also in the first pass when the cells which it reads are already loaded,
  # for example by another test. Each query starts without loaded cells, so that the counts can be compared.
  def value_and_condition_evaluations(formula)
    cube = @olap.cube('Sales').raw_cube.unwrap(Java::MondrianOlap::Cube.java_class)
    @olap.raw_cache_control.flush(@olap.raw_cache_control.create_measures_region(cube))
    result = @olap.execute(<<~MDX, profiling: true)
      WITH MEMBER [Measures].[Has Sales] AS 'IIF([Measures].[Unit Sales] > 1000, 1, 0)'
      MEMBER [Measures].[m] AS '#{formula}'
      SELECT {[Measures].[m]} ON COLUMNS
      FROM [Sales]
    MDX
    [result.values.first, result.profiling_timing_string[/\[Measures\]\.\[Has Sales\] invoked (\d+) times/, 1].to_i]
  end

  it "should evaluate identical set expressions of a formula once" do
    average, evaluations =
      value_and_condition_evaluations("Sum(#{cities_with_sales}, [Measures].[Unit Sales]) / Count(#{cities_with_sales})")
    expected_average, expected_evaluations =
      value_and_condition_evaluations("Avg(#{cities_with_sales}, [Measures].[Unit Sales])")
    refute_equal 0, expected_evaluations
    assert_equal [expected_average, expected_evaluations], [average, evaluations]
  end

  # Count reads the set with evaluateIterable, and Filter of a CrossJoin can return a lazy iterable, which Sum would
  # evaluate again.
  it "should evaluate identical set expressions of a formula once when Count reads the set first" do
    set = "Filter(CrossJoin([Customers].[City].Members, {[Gender].[F]}), [Measures].[Has Sales] = 1)"
    _count, evaluations = value_and_condition_evaluations("Count(#{set}) + Sum(#{set}, [Measures].[Unit Sales])")
    _sum, expected_evaluations = value_and_condition_evaluations("Sum(#{set}, [Measures].[Unit Sales])")
    refute_equal 0, expected_evaluations
    assert_equal expected_evaluations, evaluations
  end

  # Both Count calls have the same set expression. The set has the same member twice, so the context of the two
  # evaluations differs only in the iteration position.
  it "should evaluate an identical set expression with the current ordinal of a named set in each aggregate" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[F]}'
      MEMBER [Measures].[Counts] AS 'Sum([Genders], IIF([Genders].CurrentOrdinal = 0,
        Count(Head([Genders], [Genders].CurrentOrdinal + 1)),
        10 * Count(Head([Genders], [Genders].CurrentOrdinal + 1))))'
      SELECT {[Measures].[Counts]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 21, result.values.first
  end

  it "should evaluate an identical set expression with the current ordinal in a calculated member in each aggregate" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[F]}'
      MEMBER [Measures].[Ordinal] AS '[Genders].CurrentOrdinal'
      MEMBER [Measures].[Counts] AS 'Sum([Genders], IIF([Measures].[Ordinal] = 0,
        Count(Head([Genders], [Measures].[Ordinal] + 1)),
        10 * Count(Head([Genders], [Measures].[Ordinal] + 1))))'
      SELECT {[Measures].[Counts]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 21, result.values.first
  end

  # The check of the set expressions does not follow StrToMember, so the query check keeps a key for each expression.
  # The set has the same member twice, so the context of the two evaluations differs only in the iteration position.
  it "should evaluate identical set expressions which read the current ordinal through StrToMember separately" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[F]}'
      MEMBER [Measures].[Ordinal] AS '[Genders].CurrentOrdinal'
      MEMBER [Measures].[Counts] AS 'Sum([Genders], IIf([Genders].CurrentOrdinal = 0,
        Count(Filter({[Gender].[F]}, StrToMember("[Measures].[Ordinal]") = 0)),
        10 * Count(Filter({[Gender].[F]}, StrToMember("[Measures].[Ordinal]") = 0))))'
      SELECT {[Measures].[Counts]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 1, result.values.first
  end

  # The member argument depends on all hierarchies, so the cache key has the same members in both modes. In non-empty
  # mode NonEmptyCrossJoin reads only the customers with sales in the slicer month.
  it "should evaluate identical set expressions in non-empty mode separately" do
    customer = '"[Customers].[USA].[WA].[Bremerton]"'
    descendants = "Cache(Descendants(StrToMember(IIf([Measures].[Unit Sales] > 0 OR [Measures].CurrentMember.Name = \"x\", " \
      "#{customer}, #{customer})), [Customers].[Name]))"
    result = @olap.execute <<~MDX
      WITH MEMBER [Measures].[Counts] AS 'Count(NonEmptyCrossJoin(#{descendants}, {[Gender].[F]})) * 1000 +
        Count(#{descendants})'
      SELECT {[Measures].[Counts]} ON COLUMNS
      FROM [Sales]
      WHERE [Time].[1997].[Q1].[1]
    MDX
    assert_equal 30091, result.values.first
  end

  # The default value of the set parameter is the list of the named set, which sets the position while Sum iterates it.
  it "should keep the position of a named set which a set parameter returns" do
    result = @olap.execute <<~MDX
      WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ordinals] AS 'Sum(Parameter("Genders", [Gender], [Genders]), [Genders].CurrentOrdinal)'
      SELECT {[Measures].[Ordinals]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 1, result.values.first
  end

  # Filter sets the Gender member of its set, so only the position distinguishes the evaluations of its set argument.
  %w(CurrentOrdinal\ =\ 1 Current.Name\ =\ "M").each do |condition|
    it "should evaluate a filter with the named set #{condition[/\A\w+/]} in each iteration position" do
      result = @olap.execute <<~MDX
        WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
        MEMBER [Measures].[Count] AS 'Sum([Genders], Count(Filter({[Gender].[F]}, [Genders].#{condition})))'
        SELECT {[Measures].[Count]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal 1, result.values.first
    end
  end

  # The list of a named set sets its position while the aggregate iterates it. {[S]} and Tail([S], 10) return that list.
  ["{[S]}", "Tail([S], 10)"].each do |set|
    it "should iterate the named set positions of #{set} in an aggregate" do
      result = @olap.execute <<~MDX
        WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
        MEMBER [Measures].[Ordinals] AS 'Sum(#{set}, [S].CurrentOrdinal)'
        SELECT {[Measures].[Ordinals]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal 1, result.values.first
    end
  end

  # Rank caches the sorted Head set, and the set depends on the current ordinal of the iterated named set.
  it "should rank in a set which depends on the current ordinal of a named set" do
    result = @olap.execute <<~MDX
      WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ranks] AS 'Sum([S], Rank([Gender].CurrentMember, Head([S], [S].CurrentOrdinal + 1)))'
      SELECT {[Measures].[Ranks]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 3, result.values.first
  end

  # Filter sets the Gender member of its set, so only the position distinguishes the evaluations of the Rank set.
  {
    "Filter({[Gender].[F]}, [S].CurrentOrdinal = 1)" => "CurrentOrdinal in a filter",
    'Head({[Gender].[F]}, IIf([S].Current.Name = "M", 1, 0))' => "Current tuple"
  }.each do |set, description|
    it "should rank in a set with the named set #{description} in each iteration position" do
      result = @olap.execute <<~MDX
        WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
        MEMBER [Measures].[Ranks] AS 'Sum([S], Rank([Gender].[F], #{set}))'
        SELECT {[Measures].[Ranks]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal 1, result.values.first
    end
  end

  # The sort key orders F after M at the position 0 and before M at the position 1.
  it "should rank with a sort key which uses the current ordinal of a named set in each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ranks] AS 'Sum([S], Rank([Gender].[F], [Gender].[Gender].Members,
        IIf([S].CurrentOrdinal = 0, IIf([Gender].CurrentMember IS [Gender].[F], 2, 1),
          IIf([Gender].CurrentMember IS [Gender].[F], 1, 2))))'
      SELECT {[Measures].[Ranks]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 3, result.values.first
  end

  it "should evaluate set aliases with the same name in two formulas separately" do
    result = @olap.execute <<~MDX
      WITH MEMBER [Measures].[Female] AS 'Count(Filter({[Gender].[F]} AS g, Sum([g], [Measures].[Unit Sales]) > 133000))'
      MEMBER [Measures].[Male] AS 'Count(Filter({[Gender].[M]} AS g, Sum([g], [Measures].[Unit Sales]) > 133000))'
      SELECT {[Measures].[Female], [Measures].[Male]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal [0, 1], result.values
  end

  describe "with a query calculated member which redefines a cube calculated member" do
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
          measure 'Unit Sales', column: 'unit_sales', aggregator: 'sum'
          calculated_member 'Above Limit', dimension: 'Measures', formula: '[Measures].[Unit Sales] - 100000'
          calculated_member 'Genders Above Limit', dimension: 'Measures',
            formula: 'Count(Filter([Gender].[Gender].Members, [Measures].[Above Limit] > 0))'
        end
      end
      @schema_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(schema: schema))
    end

    after(:all) do
      @schema_olap.close
    end

    # The formulas of both Count calls have the same MDX text, which names another member in each formula.
    it "should evaluate the identical set expressions of the two members separately" do
      result = @schema_olap.execute <<~MDX
        WITH MEMBER [Measures].[Above Limit] AS '[Measures].[Unit Sales] - 200000'
        MEMBER [Measures].[Query Genders Above Limit] AS
          'Count(Filter([Gender].[Gender].Members, [Measures].[Above Limit] > 0))'
        SELECT {[Measures].[Genders Above Limit], [Measures].[Query Genders Above Limit]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal [2, 0], result.values
    end

    # The formula of [Genders Above Limit] names the cube [Above Limit], which has the same unique name as the query
    # [Above Limit]. The current ordinal of the query member must still prevent the shared Cache() result.
    it "should evaluate a filter with the current ordinal in a redefined member in each iteration position" do
      result = @schema_olap.execute <<~MDX
        WITH SET [Genders] AS '{[Gender].[F], [Gender].[M]}'
        MEMBER [Measures].[Above Limit] AS '[Genders].CurrentOrdinal'
        MEMBER [Measures].[Count] AS 'Sum([Genders], Count(Filter({[Gender].[F]},
          [Measures].[Genders Above Limit] >= 0 AND [Measures].[Above Limit] = 1)))'
        SELECT {[Measures].[Count]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal 1, result.values.first
    end
  end

  describe "with members which have the same name under one parent" do
    before(:all) do
      schema = define_schema do
        cube 'Sales' do
          table 'sales_fact_1997'
          dimension 'Customer', foreign_key: 'customer_id' do
            hierarchy has_all: true, all_member_name: 'All Customers', primary_key: 'customer_id' do
              table 'customer'
              level 'Customer', column: 'customer_id', name_column: 'gender', unique_members: true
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
      end
      @schema_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(schema: schema))
      @properties = Java::mondrian.olap.MondrianProperties.instance
      @cache_enabled_before = @properties.EnableCalculatedMemberCache.get
    end

    after(:all) do
      @properties.EnableCalculatedMemberCache.set(@cache_enabled_before)
      @schema_olap.close
    end

    def customer_values(formula)
      @schema_olap.execute(<<~MDX).values
        WITH MEMBER [Measures].[m] AS '#{formula}'
        SELECT {[Measures].[m]} ON COLUMNS,
          {[Customer].[Customer].&[3], [Customer].[Customer].&[6]} ON ROWS
        FROM [Sales]
      MDX
    end

    it "should evaluate Descendants of the current member for each member" do
      assert_equal [[50], [22]], customer_values("Sum(Descendants([Customer].CurrentMember), [Measures].[Unit Sales])")
    end

    it "should evaluate a cached calculated measure for each member" do
      @properties.EnableCalculatedMemberCache.set(true)
      assert_equal [[50], [22]], customer_values("([Measures].[Unit Sales], [Gender].[All Genders]) + 0")
    ensure
      @properties.EnableCalculatedMemberCache.set(@cache_enabled_before)
    end

    # Without the in-memory rollup, each Aggregate sets the Customer member to All and adds its customer to the
    # aggregation lists, and then the Gender member evaluates the cached measure. Only the aggregation lists distinguish
    # the two evaluations.
    it "should evaluate a cached calculated measure for each aggregated member" do
      in_memory_rollup_before = @properties.EnableInMemoryRollup.get
      @properties.EnableInMemoryRollup.set(false)
      @properties.EnableCalculatedMemberCache.set(true)
      result = @schema_olap.execute <<~MDX
        WITH MEMBER [Customer].[Customer 3] AS 'Aggregate({[Customer].[Customer].&[3]})', SOLVE_ORDER = 10
        MEMBER [Customer].[Customer 6] AS 'Aggregate({[Customer].[Customer].&[6]})', SOLVE_ORDER = 10
        MEMBER [Measures].[m] AS '([Measures].[Unit Sales], [Gender].[All Genders]) + 0'
        MEMBER [Gender].[m] AS '[Measures].[m]', SOLVE_ORDER = 5
        SELECT {[Gender].[m]} ON COLUMNS, {[Customer].[Customer 3], [Customer].[Customer 6]} ON ROWS
        FROM [Sales]
        WHERE [Measures].[Unit Sales]
      MDX
      assert_equal [[50], [22]], result.values
    ensure
      @properties.EnableInMemoryRollup.set(in_memory_rollup_before)
      @properties.EnableCalculatedMemberCache.set(@cache_enabled_before)
    end

    # The customers 3 and 6 are named F, so both formulas have the same MDX text.
    it "should evaluate the identical set expressions of the two members separately" do
      result = @schema_olap.execute <<~MDX
        WITH MEMBER [Measures].[Customer 3] AS 'Sum(Descendants([Customer].[Customer].&[3]), [Measures].[Unit Sales])'
        MEMBER [Measures].[Customer 6] AS 'Sum(Descendants([Customer].[Customer].&[6]), [Measures].[Unit Sales])'
        SELECT {[Measures].[Customer 3], [Measures].[Customer 6]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal [50, 22], result.values
    end
  end

  # The schema definition DSL has no schema named sets, so the schema is XML. Only the cube calculated member reads the
  # position of the schema named set, and the query reaches it through StrToMember. The cube has no named sets. A cube
  # calculated member of the schema cannot name a schema named set, which the schema creates after the cubes.
  describe "with a cube calculated member which reads the position of a schema named set" do
    before(:all) do
      schema = <<~XML
        <Schema name="Schema Named Set">
          <Cube name="Sales">
            <Table name="sales_fact_1997"/>
            <Dimension name="Gender" foreignKey="customer_id">
              <Hierarchy hasAll="true" allMemberName="All Genders" primaryKey="customer_id">
                <Table name="customer"/>
                <Level name="Gender" column="gender" uniqueMembers="true"/>
              </Hierarchy>
            </Dimension>
            <Measure name="Unit Sales" column="unit_sales" aggregator="sum"/>
          </Cube>
          <NamedSet name="Genders" formula="{[Gender].[F], [Gender].[F]}"/>
        </Schema>
      XML
      @named_set_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(catalog_content: schema))
      @named_set_olap.raw_mondrian_connection.getSchema.lookupCube('Sales', true).createCalculatedMember(
        '<CalculatedMember name="Ordinal" dimension="Measures" formula="[Genders].CurrentOrdinal"/>'
      )
    end

    # The test adds a calculated member to the pooled schema.
    after(:all) do
      @named_set_olap.flush_schema
      @named_set_olap.close
    end

    it "should evaluate identical set expressions in each position" do
      condition = 'StrToMember("[Measures].[Ordinal]") = 0'
      result = @named_set_olap.execute <<~MDX
        WITH MEMBER [Measures].[Counts] AS 'Sum([Genders], IIf(#{condition},
          Count(Filter({[Gender].[F]}, #{condition})), 10 * Count(Filter({[Gender].[F]}, #{condition}))))'
        SELECT {[Measures].[Counts]} ON COLUMNS
        FROM [Sales]
      MDX
      assert_equal 1, result.values.first
    end
  end

  # The schema definition DSL has no cube usages, so the schema is XML. Sum of a set which uses a named set position
  # reads the set as a list, so it pushes the unrelated Gender members to All for the Warehouse measure.
  describe "in a virtual cube which ignores unrelated dimensions" do
    before(:all) do
      schema = <<~XML
        <Schema name="Warehouse and Sales">
          <Cube name="Sales">
            <Table name="sales_fact_1997"/>
            <Dimension name="Gender" foreignKey="customer_id">
              <Hierarchy hasAll="true" allMemberName="All Genders" primaryKey="customer_id">
                <Table name="customer"/>
                <Level name="Gender" column="gender" uniqueMembers="true"/>
              </Hierarchy>
            </Dimension>
            <Measure name="Unit Sales" column="unit_sales" aggregator="sum"/>
          </Cube>
          <Cube name="Warehouse">
            <Table name="inventory_fact_1997"/>
            <Dimension name="Warehouse" foreignKey="warehouse_id">
              <Hierarchy hasAll="true" allMemberName="All Warehouses" primaryKey="warehouse_id">
                <Table name="warehouse"/>
                <Level name="Country" column="warehouse_country" uniqueMembers="true"/>
              </Hierarchy>
            </Dimension>
            <Measure name="Units Shipped" column="units_shipped" aggregator="sum"/>
          </Cube>
          <VirtualCube name="Warehouse and Sales">
            <CubeUsages>
              <CubeUsage cubeName="Warehouse" ignoreUnrelatedDimensions="true"/>
            </CubeUsages>
            <VirtualCubeDimension cubeName="Sales" name="Gender"/>
            <VirtualCubeDimension cubeName="Warehouse" name="Warehouse"/>
            <VirtualCubeMeasure cubeName="Sales" name="[Measures].[Unit Sales]"/>
            <VirtualCubeMeasure cubeName="Warehouse" name="[Measures].[Units Shipped]"/>
          </VirtualCube>
        </Schema>
      XML
      @virtual_cube_olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(catalog_content: schema))
    end

    after(:all) do
      @virtual_cube_olap.close
    end

    it "should sum a set with a named set position once for the unrelated members" do
      result = @virtual_cube_olap.execute <<~MDX
        WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
        MEMBER [Gender].[Sum] AS 'Sum(Filter([S], [S].CurrentOrdinal >= 0))'
        SELECT {[Measures].[Units Shipped]} ON COLUMNS, {[Gender].[Sum], [Gender].[All Genders]} ON ROWS
        FROM [Warehouse and Sales]
      MDX
      assert_equal [[207726], [207726]], result.values
    end
  end
end
