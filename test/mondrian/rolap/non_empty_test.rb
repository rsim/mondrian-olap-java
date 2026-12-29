# This software is subject to the terms of the Eclipse Public License v1.0
# Agreement, available at the following URL:
# http://www.eclipse.org/legal/epl-v10.html.
# You must accept the terms of that agreement to use this software.
#
# Copyright (C) 2003-2005 Julian Hyde
# Copyright (C) 2005-2021 Hitachi Vantara and others
# Copyright (C) 2026 eazyBI
# All Rights Reserved.

# frozen_string_literal: true

require_relative "../../test_helper"

# JRuby equivalent of Java TestAppender: captures Log4j events. Defined at
# file level, because a Ruby class that extends a Java class has constant
# lookup problems inside a describe block.
class NonEmptyLogEventCapture < Java::OrgApacheLoggingLog4jCoreAppender::AbstractAppender
  attr_reader :log_events

  def initialize(name)
    @log_events = java.util.concurrent.CopyOnWriteArrayList.new
    super(
      name,
      nil,
      Java::OrgApacheLoggingLog4jCoreLayout::PatternLayout.createDefaultLayout,
      true,
      Java::OrgApacheLoggingLog4jCoreConfig::Property::EMPTY_ARRAY
    )
  end

  def append(event)
    @log_events.add(event.toImmutable)
  end
end

NON_EMPTY_STORE_TYPE_LEVEL = "[Store Type].[Store Type]"
NON_EMPTY_EDUCATION_LEVEL_LEVEL = "[Education Level].[Education Level]"

# Java: mondrian/rolap/NonEmptyTest.java
describe "NonEmpty" do
  before(:all) do
    properties = Java::MondrianOlap::MondrianProperties.instance
    @original_properties = {
      EnableNativeCrossJoin: properties.EnableNativeCrossJoin.get,
      EnableNativeNonEmpty: properties.EnableNativeNonEmpty.get,
      LevelPreCacheThreshold: properties.LevelPreCacheThreshold.get
    }
    properties.EnableNativeCrossJoin.set(true)
    properties.EnableNativeNonEmpty.set(true)
    properties.LevelPreCacheThreshold.set(0)
    # A new schema reads EnableNativeCrossJoin when it is created, so connect after the
    # properties are set, and do not use a schema from the pool.
    Mondrian::OLAP::Connection.flush_schema_cache
    create_olap_connection
  end

  after(:all) do
    if @original_properties
      properties = Java::MondrianOlap::MondrianProperties.instance
      @original_properties.each do |name, value|
        properties.public_send(name).set(value)
      end
    end
    @olap.close if @olap
    # Some tests load the schema with other property values, for example with native
    # CrossJoin off. Remove these schemas from the pool, so that later test files do not get them.
    Mondrian::OLAP::Connection.flush_schema_cache
  end

  # Verifies the number of positions on the last axis with a result limit.
  # Matches Java BatchTestCase.TestCase#run.
  def run_test_case(result_limit, row_count, mdx)
    with_fresh_connection { |olap| execute_test_case(olap, result_limit, row_count, mdx) }
  end

  # Verifies that the query gives the same result with the native properties
  # enabled and disabled. Matches Java FoodMartTestCase.verifySameNativeAndNot.
  # The schema reads EnableNativeCrossJoin, EnableNativeFilter and
  # EnableNativeTopCount when it is created, so the non-native run also
  # disables the native registry of the schema.
  def verify_same_native_and_not(mdx, message, olap: @olap)
    native_properties = %i(EnableNativeCrossJoin EnableNativeFilter EnableNativeNonEmpty EnableNativeTopCount)
    native_result = with_properties(**native_properties.to_h { |name| [name, true] }) { format_result(olap.execute(mdx)) }
    registry = get_native_registry(olap)
    registry_enabled = native_enabled?(registry)
    set_native_enabled(registry, false)
    begin
      non_native_result = with_properties(**native_properties.to_h { |name| [name, false] }) { format_result(olap.execute(mdx)) }
    ensure
      set_native_enabled(registry, registry_enabled)
    end
    assert_equal native_result, non_native_result, message
  end

  # -- Member cache helpers (Java NonEmptyTest and BatchTestCase) --

  def private_field(object, name)
    cls = object.getClass
    while cls
      begin
        field = cls.getDeclaredField(name)
        field.setAccessible(true)
        return field.get(object)
      rescue java.lang.NoSuchFieldException
        cls = cls.getSuperclass
      end
    end
    raise "Field #{name} not found on #{object.getClass.getName}"
  end

  # Matches Java getSmartMemberReader, or getSharedSmartMemberReader when shared.
  def smart_member_reader(olap, hierarchy_name, shared: false)
    cube = olap.raw_mondrian_connection.getSchema.lookupCube("Sales", true)
    segment = Java::MondrianOlap::Id::NameSegment.new(hierarchy_name, Java::MondrianOlap::Id::Quoting::UNQUOTED)
    hierarchy = cube.lookupHierarchy(segment, false)
    refute_nil hierarchy
    hierarchy = hierarchy.getRolapHierarchy if shared
    invoke_method(hierarchy, "createMemberReader", [Java::MondrianOlap::Role.java_class], cube.getSchemaReader.getRole)
  end

  # Matches Java BatchTestCase.clearAndHardenCache.
  def clear_and_harden_cache(helper)
    smart_cache = Java::MondrianRolapCache::SmartCache.java_class
    %w(mapLevelToMembers mapMemberToChildren mapParentToNamedChildren).each do |name|
      invoke_method(private_field(helper, name), "setCache", [smart_cache], Java::MondrianRolapCache::HardSmartCache.new)
    end
    private_field(helper, "mapKeyToMember").clear
  end

  # Executes MDX on the Mondrian connection and returns the mondrian.olap.Result.
  def execute_raw(olap, mdx)
    connection = olap.raw_mondrian_connection
    statement = connection.getInternalStatement
    execution = Java::MondrianServer::Execution.new(statement, 0)
    query = Java::MondrianServer::Locus.execute(execution, "NonEmptyTest") { connection.parseQuery(mdx) }
    connection.execute(query)
  end

  # Matches Java BatchTestCase.TestCase.run on a mondrian.olap.Result.
  def execute_raw_test_case(olap, result_limit, row_count, mdx)
    with_properties(ResultLimit: result_limit) do
      result = execute_raw(olap, mdx)
      assert_equal row_count, result.getAxes.to_a.last.getPositions.size
      result
    end
  end

  # Matches Java NonEmptyTest.getEvaluator.
  def raw_evaluator(result, positions)
    result = private_field(result, "underlying") while result.getClass.getName == "mondrian.rolap.RolapConnection$NonEmptyResult"
    invoke_method(result, "getEvaluator", [java.lang.Class.forName("[I")], positions.to_java(:int))
  end

  # The schema of Java NonEmptyTest#testMondrian1133 and testMondrian1133WithAggs.
  def mondrian_1133_schema
    <<~XML
      <?xml version="1.0"?>
      <Schema name="custom">
        <Dimension name="Store">
          <Hierarchy hasAll="true" primaryKey="store_id">
            <Table name="store"/>
            <Level name="Store Country" column="store_country" uniqueMembers="true"/>
            <Level name="Store State" column="store_state" uniqueMembers="true"/>
            <Level name="Store City" column="store_city" uniqueMembers="false"/>
            <Level name="Store Name" column="store_name" uniqueMembers="true">
            </Level>
          </Hierarchy>
        </Dimension>
        <Dimension name="Time" type="TimeDimension">
          <Hierarchy hasAll="true" primaryKey="time_id">
            <Table name="time_by_day"/>
            <Level name="Year" column="the_year" type="Numeric" uniqueMembers="true"
                levelType="TimeYears"/>
            <Level name="Quarter" column="quarter" uniqueMembers="false"
                levelType="TimeQuarters"/>
            <Level name="Month" column="month_of_year" uniqueMembers="false" type="Numeric"
                levelType="TimeMonths"/>
          </Hierarchy>
        </Dimension>
        <Cube name="Sales1" defaultMeasure="Unit Sales">
          <Table name="sales_fact_1997">
              <AggExclude name="agg_c_special_sales_fact_1997" />
          </Table>
          <DimensionUsage name="Store" source="Store" foreignKey="store_id"/>
          <DimensionUsage name="Time" source="Time" foreignKey="time_id"/>
          <Measure name="Unit Sales" column="unit_sales" aggregator="sum"
            formatString="Standard"/>
          <Measure name="Store Cost" column="store_cost" aggregator="sum"
            formatString="#,###.00"/>
          <Measure name="Store Sales" column="store_sales" aggregator="sum"
            formatString="#,###.00"/>
        </Cube>
      <Role name="Role1">
        <SchemaGrant access="none">
          <CubeGrant cube="Sales1" access="all">
            <HierarchyGrant hierarchy="[Time]" access="custom" rollupPolicy="partial">
              <MemberGrant member="[Time].[Year].[1997]" access="all"/>
            </HierarchyGrant>
          </CubeGrant>
        </SchemaGrant>
      </Role>
      </Schema>
    XML
  end

  # Checks the Java testMondrian1133 queries. The filter condition does not
  # require a join to the fact table. In a non-empty context where a role is
  # in effect, the query will pessimistically join the fact table and apply
  # the constraint, since the filter condition could be influenced by role
  # limitations.
  def check_mondrian_1133(fact_table:, year_column:, mysql_fact_join:, oracle_fact_join:)
    query =
      "With\n" \
      "Set [*BASE_MEMBERS_Product] as 'Filter([Store].[Store State].Members,[Store].CurrentMember.Caption Matches" \
      " (\"(?i).*CA.*\"))'\n" \
      "Select\n" \
      "[*BASE_MEMBERS_Product] on columns\n" \
      "From [Sales1] \n"
    non_empty_query =
      "Select\n" \
      "NON EMPTY Filter([Store].[Store State].Members,[Store].CurrentMember.Caption Matches (\"(?i).*CA.*\")) on " \
      "columns\n" \
      "From [Sales1] \n"
    store_fragments = ["select store.store_country as c0, store.store_state as c1",
                       "group by store.store_country, store.store_state"]
    mysql =
      "select `store`.`store_country` as `c0`, `store`.`store_state` as `c1` from `store` as `store` " \
      "group by `store`.`store_country`, `store`.`store_state` " \
      "having c1 IS NOT NULL AND UPPER(c1) REGEXP '.*CA.*' " \
      "order by ISNULL(`c0`) ASC, `c0` ASC, ISNULL(`c1`) ASC, `c1` ASC"
    oracle =
      "select \"store\".\"store_country\" as \"c0\", \"store\".\"store_state\" as \"c1\" from \"store\" \"store\" " \
      "group by \"store\".\"store_country\", \"store\".\"store_state\" " \
      "having \"store\".\"store_state\" IS NOT NULL AND REGEXP_LIKE(\"store\".\"store_state\", '.*CA.*', 'i') " \
      "order by \"store\".\"store_country\" ASC NULLS LAST, \"store\".\"store_state\" ASC NULLS LAST"

    [nil, "Role1"].each do |role|
      assert_query_sql(query, catalog: mondrian_1133_schema, role: role,
        fragments: store_fragments, absent: [fact_table, "time_by_day"], mysql: mysql, oracle: oracle)
    end
    assert_query_sql(non_empty_query, catalog: mondrian_1133_schema, role: "Role1",
      fragments: store_fragments + ["#{fact_table}.store_id = store.store_id", "#{year_column} = 1997"],
      mysql: mysql_fact_join, oracle: oracle_fact_join)
  end

  # Matches Java TestContext.create(dimension, cube, ...): adds a shared
  # dimension and a cube to the FoodMart schema.
  def catalog_with(dimension:, cube:)
    SchemaHelper::FOODMART_SCHEMA
      .sub("<Cube ", "#{dimension}<Cube ")
      .sub("<VirtualCube ", "#{cube}<VirtualCube ")
  end

  # -- End of helper methods --

  # Java: NonEmptyTest#testBugMondrian584EnumOrder
  it "bug mondrian 584 enum order" do
    # The interpreter results include males before females, which is
    # correct because it is consistent with the explicit order present
    # in the query. Native evaluation returns the females before males,
    # which is probably a reflection of the database ordering.
    skip "Bug.BugMondrian584Fixed is false: native evaluation returns the females first"
    check_native(
      4, 4,
      "SELECT non empty { CrossJoin( " \
      "  {Gender.M, Gender.F}, " \
      "  { [Marital Status].[Marital Status].members } " \
      ") } on 0 from sales")
  end

  # Java: NonEmptyTest#testBugCantRestrictSlicerToCalcMember
  it "bug cant restrict slicer to calc member" do
    assert_query_returns @olap,
      "WITH Member [Time].[Time].[Aggr] AS 'Aggregate({[Time].[1998].[Q1], [Time].[1998].[Q2]})' " \
      "SELECT {[Measures].[Store Sales]} ON COLUMNS, " \
      "NON EMPTY Order(TopCount([Customers].[Name].Members,3,[Measures].[Store Sales]),[Measures].[Store Sales]," \
      "BASC) ON ROWS " \
      "FROM [Sales] " \
      "WHERE ([Time].[Aggr])",
      <<~RESULT
        Axis #0:
        {[Time].[Aggr]}
        Axis #1:
        {[Measures].[Store Sales]}
        Axis #2:
      RESULT
  end

  # Java: NonEmptyTest#testBug1961163
  it "bug 1961163" do
    assert_query_returns @olap,
      "with member [Measures].[AvgRevenue] as 'Avg([Store].[Store Name].Members, [Measures].[Store Sales])' " \
      "select NON EMPTY {[Measures].[Store Sales], [Measures].[AvgRevenue]} ON COLUMNS, " \
      "NON EMPTY Filter([Store].[Store Name].Members, ([Measures].[AvgRevenue] < [Measures].[Store Sales])) ON " \
      "ROWS " \
      "from [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Store Sales]}
        {[Measures].[AvgRevenue]}
        Axis #2:
        {[Store].[USA].[CA].[Beverly Hills].[Store 6]}
        {[Store].[USA].[CA].[Los Angeles].[Store 7]}
        {[Store].[USA].[CA].[San Diego].[Store 24]}
        {[Store].[USA].[OR].[Portland].[Store 11]}
        {[Store].[USA].[OR].[Salem].[Store 13]}
        {[Store].[USA].[WA].[Bremerton].[Store 3]}
        {[Store].[USA].[WA].[Seattle].[Store 15]}
        {[Store].[USA].[WA].[Spokane].[Store 16]}
        {[Store].[USA].[WA].[Tacoma].[Store 17]}
        Row #0: 45,750.24
        Row #0: 43,479.86
        Row #1: 54,545.28
        Row #1: 43,479.86
        Row #2: 54,431.14
        Row #2: 43,479.86
        Row #3: 55,058.79
        Row #3: 43,479.86
        Row #4: 87,218.28
        Row #4: 43,479.86
        Row #5: 52,896.30
        Row #5: 43,479.86
        Row #6: 52,644.07
        Row #6: 43,479.86
        Row #7: 49,634.46
        Row #7: 43,479.86
        Row #8: 74,843.96
        Row #8: 43,479.86
      RESULT
  end

  # Java: NonEmptyTest#testTopCountWithCalcMemberInSlicer
  it "top count with calc member in slicer" do
    assert_query_returns @olap,
      "with member [Time].[Time].[First Term] as 'Aggregate({[Time].[1997].[Q1], [Time].[1997].[Q2]})' " \
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "TopCount([Product].[Product Subcategory].Members, 3, [Measures].[Unit Sales]) ON ROWS " \
      "from [Sales] " \
      "where ([Time].[First Term]) ",
      <<~RESULT
        Axis #0:
        {[Time].[First Term]}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables]}
        {[Product].[Food].[Produce].[Fruit].[Fresh Fruit]}
        {[Product].[Food].[Canned Foods].[Canned Soup].[Soup]}
        Row #0: 10,215
        Row #1: 5,711
        Row #2: 3,926
      RESULT
  end

  # Java: NonEmptyTest#testTopCountCacheKeyMustIncludeCount
  it "top count cache key must include count" do
    # fill cache
    assert_query_returns @olap,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "TopCount([Product].[Product Subcategory].Members, 2, [Measures].[Unit Sales]) ON ROWS " \
      "from [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables]}
        {[Product].[Food].[Produce].[Fruit].[Fresh Fruit]}
        Row #0: 20,739
        Row #1: 11,767
      RESULT
    # run again with different count
    assert_query_returns @olap,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "TopCount([Product].[Product Subcategory].Members, 3, [Measures].[Unit Sales]) ON ROWS " \
      "from [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables]}
        {[Product].[Food].[Produce].[Fruit].[Fresh Fruit]}
        {[Product].[Food].[Canned Foods].[Canned Soup].[Soup]}
        Row #0: 20,739
        Row #1: 11,767
        Row #2: 8,006
      RESULT
  end

  # Java: NonEmptyTest#testStrMeasure
  it "string measure" do
    cube_xml = <<~XML
      <Cube name="StrMeasure">
        <Table name="promotion"/>
        <Dimension name="Promotions">
          <Hierarchy hasAll="true" >
            <Level name="Promotion Name" column="promotion_name" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
        <Measure name="Media" column="media_type" aggregator="max" datatype="String"/>
      </Cube>
    XML
    schema = SchemaHelper::FOODMART_SCHEMA.sub("<VirtualCube", "#{cube_xml}<VirtualCube")
    params = CONNECTION_PARAMS.merge(catalog_content: schema)
    params.delete(:catalog)
    olap = Mondrian::OLAP::Connection.create(params)
    begin
      assert_query_returns olap,
        "select {[Measures].[Media]} on columns from [StrMeasure]",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Measures].[Media]}
          Row #0: TV
        RESULT
    ensure
      olap.close
    end
  end

  # Java: NonEmptyTest#testVirtualCube
  it "virtual cube non-native" do
    # Must not use native sql optimization because it chooses the wrong
    # RolapStar in SqlContextConstraint/SqlConstraintUtils.
    # Test ensures that no exception is thrown.
    run_test_case(99, 3,
      "select NON EMPTY {[Measures].[Unit Sales], [Measures].[Warehouse Sales]} ON COLUMNS, " \
      "NON EMPTY [Product].[All Products].Children ON ROWS " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testVirtualCubeMembers
  it "virtual cube members" do
    run_test_case(6, 3,
      "select NON EMPTY {[Measures].[Unit Sales], [Measures].[Warehouse Sales]} ON COLUMNS, " \
      "NON EMPTY {[Product].[Product Family].Members} ON ROWS " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testMeasureAndAggregateInSlicer
  it "measure and aggregate in slicer" do
    assert_query_returns @olap,
      "with member [Store Type].[All Store Types].[All Types] as 'Aggregate({[Store Type].[All Store Types].[Deluxe " \
      "Supermarket],  " \
      "[Store Type].[All Store Types].[Gourmet Supermarket],  " \
      "[Store Type].[All Store Types].[HeadQuarters],  " \
      "[Store Type].[All Store Types].[Mid-Size Grocery],  " \
      "[Store Type].[All Store Types].[Small Grocery],  " \
      "[Store Type].[All Store Types].[Supermarket]})'  " \
      "select NON EMPTY {[Time].[1997]} ON COLUMNS,   " \
      "NON EMPTY [Store].[All Stores].[USA].[CA].Children ON ROWS   " \
      "from [Sales] " \
      "where ([Store Type].[All Store Types].[All Types], [Measures].[Unit Sales], [Customers].[All Customers]" \
      ".[USA], [Product].[All Products].[Drink])  ",
      <<~RESULT
        Axis #0:
        {[Store Type].[All Store Types].[All Types], [Measures].[Unit Sales], [Customers].[USA], [Product].[Drink]}
        Axis #1:
        {[Time].[1997]}
        Axis #2:
        {[Store].[USA].[CA].[Beverly Hills]}
        {[Store].[USA].[CA].[Los Angeles]}
        {[Store].[USA].[CA].[San Diego]}
        {[Store].[USA].[CA].[San Francisco]}
        Row #0: 1,945
        Row #1: 2,422
        Row #2: 2,560
        Row #3: 175
      RESULT
  end

  # Java: NonEmptyTest#testMeasureInSlicer
  it "measure in slicer" do
    assert_query_returns @olap,
      "select NON EMPTY {[Time].[1997]} ON COLUMNS,   " \
      "NON EMPTY [Store].[All Stores].[USA].[CA].Children ON ROWS  " \
      "from [Sales]  " \
      "where ([Measures].[Unit Sales], [Customers].[All Customers].[USA], [Product].[All Products].[Drink])",
      <<~RESULT
        Axis #0:
        {[Measures].[Unit Sales], [Customers].[USA], [Product].[Drink]}
        Axis #1:
        {[Time].[1997]}
        Axis #2:
        {[Store].[USA].[CA].[Beverly Hills]}
        {[Store].[USA].[CA].[Los Angeles]}
        {[Store].[USA].[CA].[San Diego]}
        {[Store].[USA].[CA].[San Francisco]}
        Row #0: 1,945
        Row #1: 2,422
        Row #2: 2,560
        Row #3: 175
      RESULT
  end

  # Java: NonEmptyTest#testCmInSlicerResults
  it "calculated member in slicer results" do
    assert_query_returns @olap,
      "with member [Time].[Time].[Jan] as  " \
      "'Aggregate({[Time].[1998].[Q1].[1], [Time].[1997].[Q1].[1]})'  " \
      "select NON EMPTY {[Measures].[Unit Sales]} ON columns,  " \
      "NON EMPTY [Product].Children ON rows from [Sales] " \
      "where ([Time].[Jan]) ",
      <<~RESULT
        Axis #0:
        {[Time].[Jan]}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Drink]}
        {[Product].[Food]}
        {[Product].[Non-Consumable]}
        Row #0: 1,910
        Row #1: 15,604
        Row #2: 4,114
      RESULT
  end

  # Java: NonEmptyTest#testSetInSlicerResults
  it "set in slicer results" do
    assert_query_returns @olap,
      "select NON EMPTY {[Measures].[Unit Sales]} ON columns,  " \
      "NON EMPTY [Product].Children ON rows from [Sales] " \
      "where {[Time].[1998].[Q1].[1], [Time].[1997].[Q1].[1]} ",
      <<~RESULT
        Axis #0:
        {[Time].[1998].[Q1].[1]}
        {[Time].[1997].[Q1].[1]}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Drink]}
        {[Product].[Food]}
        {[Product].[Non-Consumable]}
        Row #0: 1,910
        Row #1: 15,604
        Row #2: 4,114
      RESULT
  end

  # Java: NonEmptyTest#testNonEmptyUnionQuery
  it "non empty union query" do
    result = @olap.execute(
      "select {[Measures].[Unit Sales], [Measures].[Store Cost], [Measures].[Store Sales]} on columns,\n" \
      " NON EMPTY Hierarchize(\n" \
      "   Union(\n" \
      "     Crossjoin(\n" \
      "       Crossjoin([Gender].[All Gender].children,\n" \
      "                 [Marital Status].[All Marital Status].children),\n" \
      "       Crossjoin([Customers].[All Customers].children,\n" \
      "                 [Product].[All Products].children) ),\n" \
      "     Crossjoin({([Gender].[All Gender].[M], [Marital Status].[All Marital Status].[M])},\n" \
      "       Crossjoin(\n" \
      "         [Customers].[All Customers].[USA].children,\n" \
      "         [Product].[All Products].children) ) )) on rows\n" \
      "from Sales where ([Time].[1997])")
    rows_axis = result.raw_cell_set.getAxes.get(1)
    assert_equal 21, rows_axis.getPositions.size
  end

  # Java: NonEmptyTest#testLookupMember
  it "lookup member" do
    # ok if no exception occurs
    result = @olap.execute(
      "SELECT DESCENDANTS([Time].[1997], [Month]) ON COLUMNS FROM [Sales]")
    refute_nil result
  end

  # Java: NonEmptyTest#testNonEmptyCrossJoinList
  it "non empty cross join list" do
    # The second set is empty after NON EMPTY. check_not_native uses a new
    # schema, which reads EnableNativeCrossJoin when it is created.
    with_properties(EnableNativeCrossJoin: false, EnableNativeNonEmpty: false) do
      check_not_native(0,
        "select non empty CrossJoin([Customers].[Name].Members, " \
        "{[Promotions].[All Promotions].[Fantastic Discounts]}) " \
        "ON COLUMNS FROM [Sales]")
    end
  end

  # Java: NonEmptyTest#testLookupMember2
  it "lookup member 2" do
    # ok if no exception occurs
    result = @olap.execute(
      "select {[Store].[USA].[Washington]} on columns from [Sales Ragged]")
    refute_nil result
  end

  # Java: NonEmptyTest#testCalcMemberWithNonEmptyCrossJoin
  it "calc member with non empty cross join" do
    with_fresh_connection do |olap|
      result = olap.execute(
        "with member [Measures].[CustomerCount] as \n" \
        "'Count(CrossJoin({[Product].[All Products]}, [Customers].[Name].Members))'\n" \
        "select \n" \
        "NON EMPTY{[Measures].[CustomerCount]} ON columns,\n" \
        "NON EMPTY{[Product].[All Products]} ON rows\n" \
        "from [Sales]\n" \
        "where ([Store].[All Stores].[USA].[CA].[San Francisco].[Store 14], [Time].[1997].[Q1].[1])")
      # we expect 10281 customers, although there are only 20 non-empty ones
      cell_value = result.formatted_values.flatten.first
      assert_equal "10,281", cell_value
    end
  end

  # Java: NonEmptyTest#testBug1412384
  it "bug 1412384" do
    assert_query_returns @olap,
      "select NON EMPTY {[Time].[1997]} ON COLUMNS,\n" \
      "NON EMPTY Hierarchize(Union({[Customers].[All Customers]},\n" \
      "[Customers].[All Customers].Children)) ON ROWS\n" \
      "from [Sales]\n" \
      "where [Measures].[Profit]",
      <<~RESULT
        Axis #0:
        {[Measures].[Profit]}
        Axis #1:
        {[Time].[1997]}
        Axis #2:
        {[Customers].[All Customers]}
        {[Customers].[USA]}
        Row #0: $339,610.90
        Row #1: $339,610.90
      RESULT
  end

  # Java: NonEmptyTest#testNonEmptyResults
  it "non empty results" do
    assert_query_returns @olap,
      "select NON EMPTY {[Measures].[Unit Sales], [Measures].[Store Cost]} ON columns, " \
      "NON EMPTY Filter([Product].[Brand Name].Members, ([Measures].[Unit Sales] > 100000.0)) ON rows " \
      "from [Sales] where [Time].[1997]",
      <<~RESULT
        Axis #0:
        {[Time].[1997]}
        Axis #1:
        Axis #2:
      RESULT
  end

  # Java: NonEmptyTest#testBugMondrian412
  it "bug mondrian 412" do
    assert_query_returns @olap,
      "with member [Measures].[AvgRevenue] as 'Avg([Store].[Store Name].Members, [Measures].[Store Sales])' " \
      "select NON EMPTY {[Measures].[Store Sales], [Measures].[AvgRevenue]} ON COLUMNS, " \
      "NON EMPTY Filter([Store].[Store Name].Members, ([Measures].[AvgRevenue] < [Measures].[Store Sales])) ON " \
      "ROWS " \
      "from [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Store Sales]}
        {[Measures].[AvgRevenue]}
        Axis #2:
        {[Store].[USA].[CA].[Beverly Hills].[Store 6]}
        {[Store].[USA].[CA].[Los Angeles].[Store 7]}
        {[Store].[USA].[CA].[San Diego].[Store 24]}
        {[Store].[USA].[OR].[Portland].[Store 11]}
        {[Store].[USA].[OR].[Salem].[Store 13]}
        {[Store].[USA].[WA].[Bremerton].[Store 3]}
        {[Store].[USA].[WA].[Seattle].[Store 15]}
        {[Store].[USA].[WA].[Spokane].[Store 16]}
        {[Store].[USA].[WA].[Tacoma].[Store 17]}
        Row #0: 45,750.24
        Row #0: 43,479.86
        Row #1: 54,545.28
        Row #1: 43,479.86
        Row #2: 54,431.14
        Row #2: 43,479.86
        Row #3: 55,058.79
        Row #3: 43,479.86
        Row #4: 87,218.28
        Row #4: 43,479.86
        Row #5: 52,896.30
        Row #5: 43,479.86
        Row #6: 52,644.07
        Row #6: 43,479.86
        Row #7: 49,634.46
        Row #7: 43,479.86
        Row #8: 74,843.96
        Row #8: 43,479.86
      RESULT
  end

  # Java: NonEmptyTest#testBugMondrian321
  it "bug mondrian 321" do
    assert_query_returns @olap,
      "WITH SET [#DataSet#] AS 'Crossjoin({Descendants([Customers].[All Customers], 2)}, {[Product].[All Products]})'" \
      " \n" \
      "SELECT {[Measures].[Unit Sales], [Measures].[Store Sales]} on columns, \n" \
      "NON EMPTY Hierarchize({[#DataSet#]}) on rows FROM [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Unit Sales]}
        {[Measures].[Store Sales]}
        Axis #2:
        {[Customers].[USA].[CA], [Product].[All Products]}
        {[Customers].[USA].[OR], [Product].[All Products]}
        {[Customers].[USA].[WA], [Product].[All Products]}
        Row #0: 74,748
        Row #0: 159,167.84
        Row #1: 67,659
        Row #1: 142,277.07
        Row #2: 124,366
        Row #2: 263,793.22
      RESULT

    verify_same_native_and_not(
      "WITH SET [#DataSet#] AS 'Crossjoin({Descendants([Customers].[All Customers], 2)}, {[Product].[All Products]})'" \
      " \n" \
      "SELECT {[Measures].[Unit Sales], [Measures].[Store Sales]} on columns, \n" \
      "NON EMPTY Hierarchize({[#DataSet#]}) on rows FROM [Sales]",
      "testBugMondrian321 failed")
  end

  # Java: NonEmptyTest#testMeasureConstraintsInACrossjoinHaveCorrectResults
  it "measure constraints in a crossjoin have correct results" do
    with_properties(EnableNativeNonEmpty: true) do
      assert_query_returns @olap,
        "with " \
        "  member [Measures].[aa] as '([Measures].[Store Cost],[Gender].[M])'" \
        "  member [Measures].[bb] as '([Measures].[Store Cost],[Gender].[F])'" \
        " select" \
        "  non empty " \
        "  crossjoin({[Store].[All Stores].[USA].[CA]}," \
        "      {[Measures].[aa], [Measures].[bb]}) on columns," \
        "  non empty " \
        "  [Marital Status].[Marital Status].members on rows" \
        " from sales",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Store].[USA].[CA], [Measures].[aa]}
          {[Store].[USA].[CA], [Measures].[bb]}
          Axis #2:
          {[Marital Status].[M]}
          {[Marital Status].[S]}
          Row #0: 15,339.94
          Row #0: 15,941.98
          Row #1: 16,598.87
          Row #1: 15,649.64
        RESULT
    end
  end

  # Java: NonEmptyTest#testMondrian1658
  it "mondrian 1658" do
    with_properties(ExpandNonNative: true) do
      assert_query_returns @olap,
        "Select\n" \
        "  [Measures].[Unit Sales] on columns,\n" \
        "  Non Empty \n" \
        "  Union(\n" \
        "    {([Gender].[M],[Time].[1997].[Q1])},\n" \
        "      Union(\n" \
        "        CrossJoin({[Gender].[F]},{}),\n" \
        "          {([Gender].[F],[Time].[1997].[Q2])}))\n" \
        "  on rows\n" \
        "From [Sales]\n",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Measures].[Unit Sales]}
          Axis #2:
          {[Gender].[M], [Time].[1997].[Q1]}
          {[Gender].[F], [Time].[1997].[Q2]}
          Row #0: 33,381
          Row #1: 30,992
        RESULT
    end
  end

  # Java: NonEmptyTest#testMondrian2202WithCrossjoin
  it "mondrian 2202 with crossjoin" do
    assert_query_returns @olap,
      "WITH  member measures.[overrideContext] as '( measures.[unit sales], Time.[1997].Q1 )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "NON EMPTY crossjoin( Time.[1998].Q1, [Marital Status].[M]) on 1\n" \
      "FROM sales\n",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Time].[1998].[Q1], [Marital Status].[M]}
        Row #0: 33,101
      RESULT
    # same thing w/ nonemptycrossjoin().
    assert_query_returns @olap,
      "WITH  member measures.[overrideContext] as '( measures.[unit sales], Time.[1997].Q1 )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "NonEmptyCrossjoin( Time.[1998].Q1, [Marital Status].[M]) on 1\n" \
      "FROM sales\n",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Time].[1998].[Q1], [Marital Status].[M]}
        Row #0: 33,101
      RESULT
  end

  # Java: NonEmptyTest#testMondrian2202WithLevelMembers
  it "mondrian 2202 with level members" do
    assert_query_returns @olap,
      "WITH  member measures.[overrideContext] as '( measures.[unit sales], Time.[1997].Q1 )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "NON EMPTY [Marital Status].[Marital Status].members on 1,\n" \
      "NON EMPTY Time.[1998].Q1 on 2\n" \
      "FROM sales\n",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Marital Status].[M]}
        {[Marital Status].[S]}
        Axis #3:
        {[Time].[1998].[Q1]}
        Row #0: 33,101
        Row #1: 33,190
      RESULT
  end

  # Java: NonEmptyTest#testMondrian2202WithFilter
  it "mondrian 2202 with filter" do
    assert_query_returns @olap,
      "WITH  member measures.[overrideContext] as " \
      " '( measures.[unit sales], Time.[1997].Q1 )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "filter ( Crossjoin(Time.[1998].Q1, [Marital Status].[marital status].members), " \
      "measures.[overrideContext] >= 0) on 1\n" \
      "FROM sales",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Time].[1998].[Q1], [Marital Status].[M]}
        {[Time].[1998].[Q1], [Marital Status].[S]}
        Row #0: 33,101
        Row #1: 33,190
      RESULT
  end

  # Java: NonEmptyTest#testMondrian2202WithTopCount
  it "mondrian 2202 with top count" do
    assert_query_returns @olap,
      "WITH  member measures.[overrideContext] as " \
      " '( measures.[unit sales], Time.[1997].Q1 )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "TopCount ( Crossjoin(Time.[1998].Q1.children, " \
      "[Marital Status].[marital status].members), " \
      "2, measures.[overrideContext] ) on 1\n" \
      "FROM sales",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Time].[1998].[Q1].[1], [Marital Status].[S]}
        {[Time].[1998].[Q1].[2], [Marital Status].[S]}
        Row #0: 33,190
        Row #1: 33,190
      RESULT
  end

  # Java: NonEmptyTest#testMondrian2202WithMeasureContainingCJ
  it "mondrian 2202 with measure containing CJ" do
    assert_query_returns @olap,
      "with  " \
      " member gender.agg as 'aggregate(NonEmptyCrossJoin({Gender.F}, {[Marital Status].[Marital Status]" \
      ".members}))' " \
      "member measures.lastYear as '(parallelperiod([Time].[Year], 1, [Time].CurrentMember), Measures.[unit " \
      "sales])' " \
      "member measures.ratioCurrentOverAgg as 'Measures.[Unit Sales] / (gender.agg, Measures.[Unit Sales])' " \
      " select gender.agg on 0, {measures.lastYear, measures.ratioCurrentOverAgg} on 1 from sales where [Time]" \
      ".[1998].[Q2]",
      <<~RESULT
        Axis #0:
        {[Time].[1998].[Q2]}
        Axis #1:
        {[Gender].[agg]}
        Axis #2:
        {[Measures].[lastYear]}
        {[Measures].[ratioCurrentOverAgg]}
        Row #0: 30,992
        Row #1:#{' '}
      RESULT
  end

  # Java: NonEmptyTest#testMondrian2202WithParameter
  it "mondrian 2202 with parameter" do
    assert_query_returns @olap,
      "WITH " \
      "member measures.[overrideContext] as " \
      "'( measures.[unit sales], " \
      "Parameter(\"timeParam\",[Time],[Time].[1997].[Q1],\"?\") )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "NON EMPTY crossjoin( Time.[1998].Q1, [Marital Status].[M]) on 1\n" \
      "FROM sales\n",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Time].[1998].[Q1], [Marital Status].[M]}
        Row #0: 33,101
      RESULT
    assert_query_returns @olap,
      "WITH member Time.param as 'Parameter(\"timeParam\",[Time],[Time].[1997].[Q1],\"?\")' " \
      "member measures.[overrideContext] as '( measures.[unit sales], Time.param )'\n" \
      "SELECT measures.[overrideContext] on 0, \n" \
      "NON EMPTY crossjoin( Time.[1998].Q1, [Marital Status].[M]) on 1\n" \
      "FROM sales\n",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[overrideContext]}
        Axis #2:
        {[Time].[1998].[Q1], [Marital Status].[M]}
        Row #0: 33,101
      RESULT
  end

  # Java: NonEmptyTest#testExpandNonNativeResourceLimitFailure
  it "expand non native resource limit failure" do
    with_properties(ExpandNonNative: true, EnableNativeCrossJoin: true, ResultLimit: 2) do
      error = assert_raises(Mondrian::OLAP::Error) do
        @olap.execute(
          "select " \
          "NonEmptyCrossJoin({[Gender].Children, [Gender].[F]}, {[Store].Children, [Store].[Mexico]}) on columns " \
          "from [Sales]")
      end
      cause = error
      cause = cause.cause while cause.cause && cause.cause != cause
      assert_equal "Mondrian Error:Size of CrossJoin result (3) exceeded limit (2)", cause.message
    end
  end

  # Java: NonEmptyTest#testNonEmptyLevelMembers
  it "non empty level members" do
    with_properties(EnableNativeNonEmpty: false, EnableNonEmptyOnAllAxis: true) do
      assert_query_returns @olap,
        "WITH MEMBER [Measures].[One] AS '1' " \
        "SELECT " \
        "NON EMPTY {[Measures].[One], [Measures].[Store Sales]} ON rows, " \
        "NON EMPTY [Store].[Store State].MEMBERS on columns " \
        "FROM sales",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Store].[Canada].[BC]}
          {[Store].[Mexico].[DF]}
          {[Store].[Mexico].[Guerrero]}
          {[Store].[Mexico].[Jalisco]}
          {[Store].[Mexico].[Veracruz]}
          {[Store].[Mexico].[Yucatan]}
          {[Store].[Mexico].[Zacatecas]}
          {[Store].[USA].[CA]}
          {[Store].[USA].[OR]}
          {[Store].[USA].[WA]}
          Axis #2:
          {[Measures].[One]}
          {[Measures].[Store Sales]}
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #0: 1
          Row #1:#{' '}
          Row #1:#{' '}
          Row #1:#{' '}
          Row #1:#{' '}
          Row #1:#{' '}
          Row #1:#{' '}
          Row #1:#{' '}
          Row #1: 159,167.84
          Row #1: 142,277.07
          Row #1: 263,793.22
        RESULT
    end
  end

  # Java: NonEmptyTest#testIndependentSlicerMemberNonNative
  it "independent slicer member non native" do
    with_properties(EnableNativeCrossJoin: false) do
      with_fresh_connection do |olap|
        assert_query_returns olap,
          "with set [p] as '[Product].[Product Family].members' " \
          "set [s] as '[Store].[Store Country].members' " \
          "set [ne] as 'nonemptycrossjoin([p],[s])' " \
          "set [nep] as 'Generate([ne],{[Product].CurrentMember})' " \
          "select [nep] on columns from sales " \
          "where ([Store].[Store Country].[Mexico])",
          <<~RESULT
            Axis #0:
            {[Store].[Mexico]}
            Axis #1:
            {[Product].[Drink]}
            {[Product].[Food]}
            {[Product].[Non-Consumable]}
            Row #0:#{' '}
            Row #0:#{' '}
            Row #0:#{' '}
          RESULT
      end
    end
  end

  # Java: NonEmptyTest#testIndependentSlicerMemberNative
  it "independent slicer member native" do
    with_properties(EnableNativeCrossJoin: true) do
      with_fresh_connection do |olap|
        assert_query_returns olap,
          "with set [p] as '[Product].[Product Family].members' " \
          "set [s] as '[Store].[Store Country].members' " \
          "set [ne] as 'nonemptycrossjoin([p],[s])' " \
          "set [nep] as 'Generate([ne],{[Product].CurrentMember})' " \
          "select [nep] on columns from sales " \
          "where ([Store].[Store Country].[Mexico])",
          <<~RESULT
            Axis #0:
            {[Store].[Mexico]}
            Axis #1:
            {[Product].[Drink]}
            {[Product].[Food]}
            {[Product].[Non-Consumable]}
            Row #0:#{' '}
            Row #0:#{' '}
            Row #0:#{' '}
          RESULT
      end
    end
  end

  # Java: NonEmptyTest#testDependentSlicerMemberNonNative
  it "dependent slicer member non native" do
    with_properties(EnableNativeCrossJoin: false) do
      with_fresh_connection do |olap|
        assert_query_returns olap,
          "with set [p] as '[Product].[Product Family].members' " \
          "set [s] as '[Store].[Store Country].members' " \
          "set [ne] as 'nonemptycrossjoin([p],[s])' " \
          "set [nep] as 'Generate([ne],{[Product].CurrentMember})' " \
          "select [nep] on columns from sales " \
          "where ([Time].[1998])",
          <<~RESULT
            Axis #0:
            {[Time].[1998]}
            Axis #1:
          RESULT
      end
    end
  end

  # Java: NonEmptyTest#testDependentSlicerMemberNative
  it "dependent slicer member native" do
    with_properties(EnableNativeCrossJoin: true) do
      with_fresh_connection do |olap|
        assert_query_returns olap,
          "with set [p] as '[Product].[Product Family].members' " \
          "set [s] as '[Store].[Store Country].members' " \
          "set [ne] as 'nonemptycrossjoin([p],[s])' " \
          "set [nep] as 'Generate([ne],{[Product].CurrentMember})' " \
          "select [nep] on columns from sales " \
          "where ([Time].[1998])",
          <<~RESULT
            Axis #0:
            {[Time].[1998]}
            Axis #1:
          RESULT
      end
    end
  end

  # Java: NonEmptyTest#testBugMondrian897DoubleNamedSetDefinitions
  it "bug mondrian 897 double named set definitions" do
    assert_query_returns @olap,
      "WITH SET [CustomerSet] as {[Customers].[Canada].[BC].[Burnaby].[Alexandra Wellington], [Customers].[USA].[WA]" \
      ".[Tacoma].[Eric Coleman]} " \
      "SET [InterestingCustomers] as [CustomerSet] " \
      "SET [TimeRange] as {[Time].[1998].[Q1], [Time].[1998].[Q2]} " \
      "SELECT {[Measures].[Store Sales]} ON COLUMNS, " \
      "CrossJoin([InterestingCustomers], [TimeRange]) ON ROWS " \
      "FROM [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Store Sales]}
        Axis #2:
        {[Customers].[Canada].[BC].[Burnaby].[Alexandra Wellington], [Time].[1998].[Q1]}
        {[Customers].[Canada].[BC].[Burnaby].[Alexandra Wellington], [Time].[1998].[Q2]}
        {[Customers].[USA].[WA].[Tacoma].[Eric Coleman], [Time].[1998].[Q1]}
        {[Customers].[USA].[WA].[Tacoma].[Eric Coleman], [Time].[1998].[Q2]}
        Row #0:#{' '}
        Row #1:#{' '}
        Row #2:#{' '}
        Row #3:#{' '}
      RESULT
  end

  # Java: NonEmptyTest#testFilterChildlessSnowflakeMembers2
  # The Java test runs only when FilterChildlessSnowflakeMembers is false,
  # because otherwise [Product].[Drink].[Baking Goods].[Dry Goods].[Coffee]
  # does not even exist. The property is read when members load, so the
  # test uses a fresh connection.
  it "filter childless snowflake members 2" do
    with_properties(FilterChildlessSnowflakeMembers: false) do
      Mondrian::OLAP::Connection.flush_schema_cache
      olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS)
      begin
        # children across a snowflake boundary
        assert_query_returns olap,
          "select [Product].[Drink].[Baking Goods].[Dry Goods].[Coffee].Children on 0\n" \
          "from [Sales]",
          <<~RESULT
            Axis #0:
            {}
            Axis #1:
          RESULT
      ensure
        olap.close
        Mondrian::OLAP::Connection.flush_schema_cache
      end
    end
  end

  # Java: NonEmptyTest#testExpandNonNativeWithEnableNativeCrossJoin
  it "expand non native with enable native cross join" do
    with_properties(EnableNativeCrossJoin: true, ExpandNonNative: true) do
      assert_query_returns @olap,
        "select NON EMPTY {[Measures].[Unit Sales]} ON COLUMNS," \
        " NON EMPTY Crossjoin(Hierarchize(Crossjoin({[Store].[All Stores]}, Crossjoin({[Store Size in SQFT].[All " \
        "Store Size in SQFTs]}, Crossjoin({[Store Type].[All Store Types]}, Union(Crossjoin({[Time].[1997]}, " \
        "{[Product].[All Products]}), Crossjoin({[Time].[1997]}, [Product].[All Products].Children)))))), {" \
        "([Promotion Media].[All Media], [Promotions].[All Promotions], [Customers].[All Customers], [Education " \
        "Level].[All Education Levels], [Gender].[All Gender], [Marital Status].[All Marital Status], [Yearly " \
        "Income].[All Yearly Incomes])}) ON ROWS" \
        " from [Sales]",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Measures].[Unit Sales]}
          Axis #2:
          {[Store].[All Stores], [Store Size in SQFT].[All Store Size in SQFTs], [Store Type].[All Store Types], [Time].[1997], [Product].[All Products], [Promotion Media].[All Media], [Promotions].[All Promotions], [Customers].[All Customers], [Education Level].[All Education Levels], [Gender].[All Gender], [Marital Status].[All Marital Status], [Yearly Income].[All Yearly Incomes]}
          {[Store].[All Stores], [Store Size in SQFT].[All Store Size in SQFTs], [Store Type].[All Store Types], [Time].[1997], [Product].[Drink], [Promotion Media].[All Media], [Promotions].[All Promotions], [Customers].[All Customers], [Education Level].[All Education Levels], [Gender].[All Gender], [Marital Status].[All Marital Status], [Yearly Income].[All Yearly Incomes]}
          {[Store].[All Stores], [Store Size in SQFT].[All Store Size in SQFTs], [Store Type].[All Store Types], [Time].[1997], [Product].[Food], [Promotion Media].[All Media], [Promotions].[All Promotions], [Customers].[All Customers], [Education Level].[All Education Levels], [Gender].[All Gender], [Marital Status].[All Marital Status], [Yearly Income].[All Yearly Incomes]}
          {[Store].[All Stores], [Store Size in SQFT].[All Store Size in SQFTs], [Store Type].[All Store Types], [Time].[1997], [Product].[Non-Consumable], [Promotion Media].[All Media], [Promotions].[All Promotions], [Customers].[All Customers], [Education Level].[All Education Levels], [Gender].[All Gender], [Marital Status].[All Marital Status], [Yearly Income].[All Yearly Incomes]}
          Row #0: 266,773
          Row #1: 24,597
          Row #2: 191,940
          Row #3: 50,236
        RESULT
    end
  end

  # Java: NonEmptyTest#testAnalyzerPerformanceIssue
  it "analyzer performance issue" do
    # Mondrian failed to use native evaluation for this crossjoin. Then the
    # crossjoin was done in memory, and the result limit was exceeded.
    with_properties(EnableNativeCrossJoin: true, EnableNativeTopCount: false,
                    EnableNativeFilter: true, EnableNativeNonEmpty: false,
                    ResultLimit: 5_000_000) do
      assert_query_returns(@olap,
        "with set [*NATIVE_CJ_SET] as 'NonEmptyCrossJoin([*BASE_MEMBERS_Education Level], NonEmptyCrossJoin" \
        "([*BASE_MEMBERS_Product], NonEmptyCrossJoin([*BASE_MEMBERS_Customers], [*BASE_MEMBERS_Time])))' " \
        "set [*METRIC_CJ_SET] as 'Filter([*NATIVE_CJ_SET], ([Measures].[*TOP_Unit Sales_SEL~SUM] <= 2.0))' " \
        "set [*SORTED_ROW_AXIS] as 'Order([*CJ_ROW_AXIS], [Product].CurrentMember.OrderKey, BASC, Ancestor" \
        "([Product].CurrentMember, [Product].[Brand Name]).OrderKey, BASC, [Customers].CurrentMember.OrderKey, " \
        "BASC, Ancestor([Customers].CurrentMember, [Customers].[City]).OrderKey, BASC)' " \
        "set [*SORTED_COL_AXIS] as 'Order([*CJ_COL_AXIS], [Education Level].CurrentMember.OrderKey, BASC)' " \
        "set [*BASE_MEMBERS_Time] as '{[Time].[1997].[Q1]}' " \
        "set [*NATIVE_MEMBERS_Customers] as 'Generate([*NATIVE_CJ_SET], {[Customers].CurrentMember})' " \
        "set [*TOP_SET] as 'Order(Generate([*NATIVE_CJ_SET], {[Product].CurrentMember}), ([Measures].[Unit Sales], " \
        "[Customers].[*CTX_MEMBER_SEL~SUM], [Education Level].[*CTX_MEMBER_SEL~SUM], [Time].[*CTX_MEMBER_SEL~AGG])," \
        " BDESC)' " \
        "set [*BASE_MEMBERS_Education Level] as '[Education Level].[Education Level].Members' " \
        "set [*NATIVE_MEMBERS_Education Level] as 'Generate([*NATIVE_CJ_SET], {[Education Level].CurrentMember})' " \
        "set [*METRIC_MEMBERS_Time] as 'Generate([*METRIC_CJ_SET], {[Time].[Time].CurrentMember})' " \
        "set [*NATIVE_MEMBERS_Time] as 'Generate([*NATIVE_CJ_SET], {[Time].[Time].CurrentMember})' " \
        "set [*BASE_MEMBERS_Customers] as '[Customers].[Name].Members' " \
        "set [*BASE_MEMBERS_Product] as '[Product].[Product Name].Members' " \
        "set [*BASE_MEMBERS_Measures] as '{[Measures].[*FORMATTED_MEASURE_0]}' " \
        "set [*CJ_COL_AXIS] as 'Generate([*METRIC_CJ_SET], {[Education Level].CurrentMember})' " \
        "set [*CJ_ROW_AXIS] as 'Generate([*METRIC_CJ_SET], {([Product].CurrentMember, [Customers].CurrentMember)})' " \
        "member [Customers].[*DEFAULT_MEMBER] as '[Customers].DefaultMember', SOLVE_ORDER = (- 500.0) " \
        "member [Product].[*TOTAL_MEMBER_SEL~SUM] as 'Sum(Generate([*METRIC_CJ_SET], {([Product].CurrentMember, " \
        "[Customers].CurrentMember)}))', SOLVE_ORDER = (- 100.0) " \
        "member [Customers].[*TOTAL_MEMBER_SEL~SUM] as 'Sum(Generate(Exists([*METRIC_CJ_SET], {[Product]" \
        ".CurrentMember}), {([Product].CurrentMember, [Customers].CurrentMember)}))', SOLVE_ORDER = (- 101.0) " \
        "member [Measures].[*TOP_Unit Sales_SEL~SUM] as 'Rank([Product].CurrentMember, [*TOP_SET])', SOLVE_ORDER = " \
        "300.0 " \
        "member [Measures].[*FORMATTED_MEASURE_0] as '[Measures].[Unit Sales]', FORMAT_STRING = \"Standard\", " \
        "SOLVE_ORDER = 400.0 " \
        "member [Customers].[*CTX_MEMBER_SEL~SUM] as 'Sum({[Customers].[All Customers]})', SOLVE_ORDER = (- 101.0) " \
        "member [Education Level].[*TOTAL_MEMBER_SEL~SUM] as 'Sum(Generate([*METRIC_CJ_SET], {[Education Level]" \
        ".CurrentMember}))', SOLVE_ORDER = (- 102.0) " \
        "member [Education Level].[*CTX_MEMBER_SEL~SUM] as 'Sum({[Education Level].[All Education Levels]})', " \
        "SOLVE_ORDER = (- 102.0) " \
        "member [Time].[Time].[*CTX_MEMBER_SEL~AGG] as 'Aggregate([*NATIVE_MEMBERS_Time])', SOLVE_ORDER = (- 402.0) " \
        "member [Time].[Time].[*SLICER_MEMBER] as 'Aggregate([*METRIC_MEMBERS_Time])', SOLVE_ORDER = (- 400.0) " \
        "select Union(Crossjoin({[Education Level].[*TOTAL_MEMBER_SEL~SUM]}, [*BASE_MEMBERS_Measures]), Crossjoin" \
        "([*SORTED_COL_AXIS], [*BASE_MEMBERS_Measures])) ON COLUMNS, " \
        "NON EMPTY Union(Crossjoin({[Product].[*TOTAL_MEMBER_SEL~SUM]}, {[Customers].[*DEFAULT_MEMBER]}), Union" \
        "(Crossjoin(Generate([*METRIC_CJ_SET], {[Product].CurrentMember}), {[Customers].[*TOTAL_MEMBER_SEL~SUM]}), " \
        "[*SORTED_ROW_AXIS])) ON ROWS " \
        "from [Sales] " \
        "where [Time].[*SLICER_MEMBER] ", <<~RESULT)
        Axis #0:
        {[Time].[*SLICER_MEMBER]}
        Axis #1:
        {[Education Level].[*TOTAL_MEMBER_SEL~SUM], [Measures].[*FORMATTED_MEASURE_0]}
        {[Education Level].[Bachelors Degree], [Measures].[*FORMATTED_MEASURE_0]}
        {[Education Level].[Graduate Degree], [Measures].[*FORMATTED_MEASURE_0]}
        {[Education Level].[High School Degree], [Measures].[*FORMATTED_MEASURE_0]}
        {[Education Level].[Partial College], [Measures].[*FORMATTED_MEASURE_0]}
        {[Education Level].[Partial High School], [Measures].[*FORMATTED_MEASURE_0]}
        Axis #2:
        {[Product].[*TOTAL_MEMBER_SEL~SUM], [Customers].[*DEFAULT_MEMBER]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[*TOTAL_MEMBER_SEL~SUM]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[*TOTAL_MEMBER_SEL~SUM]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Puyallup].[Cheryl Herring]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[OR].[Salem].[Robert Ahlering]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Port Orchard].[Judy Zugelder]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Marysville].[Brian Johnston]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[OR].[Corvallis].[Judy Doolittle]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Spokane].[Greg Morgan]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[West Covina].[Sandra Young]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[Long Beach].[Dana Chappell]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[La Mesa].[Georgia Thompson]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Tacoma].[Jessica Dugan]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[OR].[Milwaukie].[Adrian Torrez]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Spokane].[Grace McLaughlin]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Bremerton].[Julia Stewart]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Port Orchard].[Maureen Overholser]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Yakima].[Mary Craig]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[Spring Valley].[Deborah Adams]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[Woodland Hills].[Warren Kaufman]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[OR].[Woodburn].[David Moss]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[Newport Beach].[Michael Sample]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[OR].[Portland].[Ofelia Trembath]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Bremerton].[Alexander Case]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Bremerton].[Gloria Duncan]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[WA].[Olympia].[Jeanette Foster]}
        {[Product].[Food].[Baking Goods].[Baking Goods].[Spices].[BBB Best].[BBB Best Pepper], [Customers].[USA].[CA].[Lakewood].[Shyla Bettis]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[OR].[Portland].[Tomas Manzanares]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Bremerton].[Kerry Westgaard]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Yakima].[Beatrice Barney]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Seattle].[James La Monica]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Spokane].[Martha Griego]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Bremerton].[Michelle Neri]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Spokane].[Herman Webb]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Spokane].[Bob Alexander]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Issaquah].[Gery Scott]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Spokane].[Grace McLaughlin]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Kirkland].[Brandon Rohlke]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Port Orchard].[Elwood Carter]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[CA].[Beverly Hills].[Samuel Arden]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[OR].[Woodburn].[Ida Cezar]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Olympia].[Barbara Smith]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Spokane].[Matt Bellah]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Sedro Woolley].[William Akin]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[OR].[Albany].[Karie Taylor]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[OR].[Milwaukie].[Bertie Wherrett]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[CA].[Lincoln Acres].[L. Troy Barnes]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Tacoma].[Patricia Martin]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Bremerton].[Martha Clifton]}
        {[Product].[Food].[Produce].[Vegetables].[Fresh Vegetables].[Hermanos].[Hermanos Garlic], [Customers].[USA].[WA].[Bremerton].[Marla Bell]}
        Row #0: 170
        Row #0: 45
        Row #0: 7
        Row #0: 47
        Row #0: 16
        Row #0: 55
        Row #1: 87
        Row #1: 25
        Row #1: 5
        Row #1: 21
        Row #1: 8
        Row #1: 28
        Row #2: 83
        Row #2: 20
        Row #2: 2
        Row #2: 26
        Row #2: 8
        Row #2: 27
        Row #3: 4
        Row #3: 
        Row #3: 
        Row #3: 
        Row #3: 4
        Row #3: 
        Row #4: 4
        Row #4: 
        Row #4: 
        Row #4: 
        Row #4: 4
        Row #4: 
        Row #5: 3
        Row #5: 3
        Row #5: 
        Row #5: 
        Row #5: 
        Row #5: 
        Row #6: 4
        Row #6: 4
        Row #6: 
        Row #6: 
        Row #6: 
        Row #6: 
        Row #7: 4
        Row #7: 
        Row #7: 
        Row #7: 
        Row #7: 
        Row #7: 4
        Row #8: 4
        Row #8: 4
        Row #8: 
        Row #8: 
        Row #8: 
        Row #8: 
        Row #9: 3
        Row #9: 
        Row #9: 
        Row #9: 
        Row #9: 
        Row #9: 3
        Row #10: 2
        Row #10: 2
        Row #10: 
        Row #10: 
        Row #10: 
        Row #10: 
        Row #11: 3
        Row #11: 
        Row #11: 
        Row #11: 
        Row #11: 
        Row #11: 3
        Row #12: 3
        Row #12: 
        Row #12: 
        Row #12: 3
        Row #12: 
        Row #12: 
        Row #13: 4
        Row #13: 4
        Row #13: 
        Row #13: 
        Row #13: 
        Row #13: 
        Row #14: 4
        Row #14: 
        Row #14: 
        Row #14: 4
        Row #14: 
        Row #14: 
        Row #15: 3
        Row #15: 
        Row #15: 
        Row #15: 
        Row #15: 
        Row #15: 3
        Row #16: 4
        Row #16: 
        Row #16: 
        Row #16: 4
        Row #16: 
        Row #16: 
        Row #17: 5
        Row #17: 
        Row #17: 5
        Row #17: 
        Row #17: 
        Row #17: 
        Row #18: 4
        Row #18: 
        Row #18: 
        Row #18: 
        Row #18: 
        Row #18: 4
        Row #19: 3
        Row #19: 
        Row #19: 
        Row #19: 3
        Row #19: 
        Row #19: 
        Row #20: 3
        Row #20: 
        Row #20: 
        Row #20: 3
        Row #20: 
        Row #20: 
        Row #21: 4
        Row #21: 
        Row #21: 
        Row #21: 4
        Row #21: 
        Row #21: 
        Row #22: 4
        Row #22: 4
        Row #22: 
        Row #22: 
        Row #22: 
        Row #22: 
        Row #23: 4
        Row #23: 
        Row #23: 
        Row #23: 
        Row #23: 
        Row #23: 4
        Row #24: 4
        Row #24: 
        Row #24: 
        Row #24: 
        Row #24: 
        Row #24: 4
        Row #25: 3
        Row #25: 
        Row #25: 
        Row #25: 
        Row #25: 
        Row #25: 3
        Row #26: 4
        Row #26: 4
        Row #26: 
        Row #26: 
        Row #26: 
        Row #26: 
        Row #27: 4
        Row #27: 4
        Row #27: 
        Row #27: 
        Row #27: 
        Row #27: 
        Row #28: 4
        Row #28: 4
        Row #28: 
        Row #28: 
        Row #28: 
        Row #28: 
        Row #29: 3
        Row #29: 
        Row #29: 
        Row #29: 3
        Row #29: 
        Row #29: 
        Row #30: 2
        Row #30: 
        Row #30: 
        Row #30: 
        Row #30: 
        Row #30: 2
        Row #31: 4
        Row #31: 
        Row #31: 
        Row #31: 
        Row #31: 4
        Row #31: 
        Row #32: 5
        Row #32: 
        Row #32: 
        Row #32: 5
        Row #32: 
        Row #32: 
        Row #33: 3
        Row #33: 
        Row #33: 
        Row #33: 
        Row #33: 
        Row #33: 3
        Row #34: 4
        Row #34: 4
        Row #34: 
        Row #34: 
        Row #34: 
        Row #34: 
        Row #35: 3
        Row #35: 3
        Row #35: 
        Row #35: 
        Row #35: 
        Row #35: 
        Row #36: 4
        Row #36: 
        Row #36: 
        Row #36: 4
        Row #36: 
        Row #36: 
        Row #37: 4
        Row #37: 
        Row #37: 
        Row #37: 4
        Row #37: 
        Row #37: 
        Row #38: 3
        Row #38: 
        Row #38: 
        Row #38: 3
        Row #38: 
        Row #38: 
        Row #39: 3
        Row #39: 3
        Row #39: 
        Row #39: 
        Row #39: 
        Row #39: 
        Row #40: 2
        Row #40: 
        Row #40: 2
        Row #40: 
        Row #40: 
        Row #40: 
        Row #41: 4
        Row #41: 
        Row #41: 
        Row #41: 
        Row #41: 4
        Row #41: 
        Row #42: 4
        Row #42: 
        Row #42: 
        Row #42: 
        Row #42: 
        Row #42: 4
        Row #43: 2
        Row #43: 2
        Row #43: 
        Row #43: 
        Row #43: 
        Row #43: 
        Row #44: 3
        Row #44: 
        Row #44: 
        Row #44: 3
        Row #44: 
        Row #44: 
        Row #45: 4
        Row #45: 
        Row #45: 
        Row #45: 4
        Row #45: 
        Row #45: 
        Row #46: 4
        Row #46: 
        Row #46: 
        Row #46: 
        Row #46: 
        Row #46: 4
        Row #47: 3
        Row #47: 
        Row #47: 
        Row #47: 
        Row #47: 
        Row #47: 3
        Row #48: 4
        Row #48: 
        Row #48: 
        Row #48: 
        Row #48: 
        Row #48: 4
        Row #49: 7
        Row #49: 
        Row #49: 
        Row #49: 
        Row #49: 
        Row #49: 7
      RESULT
    end
  end

  # -- Tests that use TestCase inner class with resultLimit are
  # -- migrated as simple query execution tests:

  # Java: NonEmptyTest#testDimensionMembers
  it "dimension members" do
    # No query should return more than 20 rows. (1 row at 'all' level,
    # 1 row at nation level, 1 at state level, 20 at city level, and 11
    # at customers level = 34.)
    run_test_case(34, 34,
      "select \n" \
      "{[Measures].[Unit Sales]} ON columns,\n" \
      "NON EMPTY [Customers].Members ON rows\n" \
      "from [Sales]\n" \
      "where ([Store].[All Stores].[USA].[CA].[San Francisco].[Store 14], [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testMemberChildrenOfRolapMember
  it "member children of rolap member" do
    run_test_case(50, 4,
      "select \n" \
      "{[Measures].[Unit Sales]} ON columns,\n" \
      "NON EMPTY [Customers].[All Customers].[USA].[CA].[Palo Alto].Children ON rows\n" \
      "from [Sales]\n" \
      "where ([Store].[All Stores].[USA].[CA].[San Francisco].[Store 14], [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testMemberChildrenOfAllMember
  it "member children of all member" do
    run_test_case(50, 14,
      "select {[Measures].[Unit Sales]} ON columns,\n" \
      "NON EMPTY [Promotions].[All Promotions].Children ON rows from [Sales]\n" \
      "where ([Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testMemberChildrenNoWhere
  it "member children no where" do
    run_test_case(50, 48,
      "select {[Measures].[Unit Sales]} ON columns,\n" \
      "NON EMPTY [Promotions].[All Promotions].Children ON rows " \
      "from [Sales]\n")
  end

  # Java: NonEmptyTest#testMemberChildrenNameCol
  it "member children name col" do
    run_test_case(3, 1,
      "select " \
      " {[Measures].[Count]} ON columns," \
      " {[Time].[1997].[Q2].[April]} on rows " \
      "from [HR]")
  end

  # Java: NonEmptyTest#testCrossjoin
  it "crossjoin" do
    run_test_case(45, 4,
      "select \n" \
      "{[Measures].[Unit Sales]} ON columns,\n" \
      "NON EMPTY Crossjoin(" \
      "{[Store].[USA].[CA].[San Francisco].[Store 14]}," \
      " [Customers].[USA].[CA].[Palo Alto].Children) ON rows\n" \
      "from [Sales] where ([Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjEnumDifferentLevelsChildren
  it "crossjoin enum different levels children" do
    run_test_case(8, 5,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "NON EMPTY Crossjoin(" \
      "  {[Product].[All Products].[Food], [Product].[All Products].[Drink].[Dairy]}, " \
      "  [Customers].[All Customers].[USA].[WA].Children) ON ROWS " \
      "from [Sales] " \
      "where ([Promotions].[All Promotions].[Bag Stuffers])")
  end

  # Java: NonEmptyTest#testNativeWithOverriddenNullMemberRepAndNullConstraint
  it "native with overridden null member rep and null constraint" do
    # Run a first query with default NullMemberRepresentation
    @olap.execute("SELECT FROM [Sales]")

    begin
      with_properties(NullMemberRepresentation: "~Missing ", EnableNonEmptyOnAllAxis: true) do
        Java::MondrianRolap::RolapUtil.reloadNullLiteral
        result = @olap.execute(
          "SELECT \n" \
          "  [Gender].[Gender].MEMBERS ON ROWS\n" \
          " ,{[Measures].[Unit Sales]} ON COLUMNS\n" \
          "FROM [Sales]\n" \
          "WHERE \n" \
          "  [Store Size in SQFT].[All Store Size in SQFTs].[~Missing ]")
        refute_nil result
      end
    ensure
      # Restore default null literal
      Java::MondrianRolap::RolapUtil.reloadNullLiteral
    end
  end

  # Java: NonEmptyTest#testNonEmptyCJWithMultiPositionSlicer
  it "non empty CJ with multi position slicer" do
    with_properties(EnableNativeCrossJoin: true, ExpandNonNative: true) do
      check_native(
        0, 5,
        "select NON EMPTY NonEmptyCrossJoin([Measures].[Sales Count], [Store].[USA].Children) ON COLUMNS, " \
        "       NON EMPTY CrossJoin({[Customers].[All Customers]}, {([Promotions].[Bag Stuffers] : [Promotions]" \
        ".[Bye Bye Baby])}) ON ROWS " \
        "from [Sales Ragged] " \
        "where ({[Product].[Drink]} * {[Time].[1997].[Q1], [Time].[1997].[Q2]})",
        "Axis #0:\n" \
        "{[Product].[Drink], [Time].[1997].[Q1]}\n" \
        "{[Product].[Drink], [Time].[1997].[Q2]}\n" \
        "Axis #1:\n" \
        "{[Measures].[Sales Count], [Store].[USA].[CA]}\n" \
        "{[Measures].[Sales Count], [Store].[USA].[USA].[Washington]}\n" \
        "{[Measures].[Sales Count], [Store].[USA].[WA]}\n" \
        "Axis #2:\n" \
        "{[Customers].[All Customers], [Promotions].[Bag Stuffers]}\n" \
        "{[Customers].[All Customers], [Promotions].[Best Savings]}\n" \
        "{[Customers].[All Customers], [Promotions].[Big Promo]}\n" \
        "{[Customers].[All Customers], [Promotions].[Big Time Savings]}\n" \
        "{[Customers].[All Customers], [Promotions].[Bye Bye Baby]}\n" \
        "Row #0: \n" \
        "Row #0: \n" \
        "Row #0: 2\n" \
        "Row #1: \n" \
        "Row #1: \n" \
        "Row #1: 13\n" \
        "Row #2: \n" \
        "Row #2: \n" \
        "Row #2: 9\n" \
        "Row #3: \n" \
        "Row #3: 12\n" \
        "Row #3: \n" \
        "Row #4: 1\n" \
        "Row #4: 21\n" \
        "Row #4: \n")
    end
  end

  # Java: NonEmptyTest#testNonEmpyOnVirtualCubeWithNonJoiningDimension
  it "non empty on virtual cube with non joining dimension" do
    assert_query_returns @olap,
      "select non empty {[Warehouse].[Warehouse name].members} on 0," \
      "{[Measures].[Units Shipped],[Measures].[Unit Sales]} on 1" \
      " from [Warehouse and Sales]",
      "Axis #0:\n" \
      "{}\n" \
      "Axis #1:\n" \
      "{[Warehouse].[USA].[CA].[Beverly Hills].[Big  Quality Warehouse]}\n" \
      "{[Warehouse].[USA].[CA].[Los Angeles].[Artesia Warehousing, Inc.]}\n" \
      "{[Warehouse].[USA].[CA].[San Diego].[Jorgensen Service Storage]}\n" \
      "{[Warehouse].[USA].[CA].[San Francisco].[Food Service Storage, Inc.]}\n" \
      "{[Warehouse].[USA].[OR].[Portland].[Quality Distribution, Inc.]}\n" \
      "{[Warehouse].[USA].[OR].[Salem].[Treehouse Distribution]}\n" \
      "{[Warehouse].[USA].[WA].[Bellingham].[Foster Products]}\n" \
      "{[Warehouse].[USA].[WA].[Bremerton].[Destination, Inc.]}\n" \
      "{[Warehouse].[USA].[WA].[Seattle].[Quality Warehousing and Trucking]}\n" \
      "{[Warehouse].[USA].[WA].[Spokane].[Jones International]}\n" \
      "{[Warehouse].[USA].[WA].[Tacoma].[Jorge Garcia, Inc.]}\n" \
      "{[Warehouse].[USA].[WA].[Walla Walla].[Valdez Warehousing]}\n" \
      "{[Warehouse].[USA].[WA].[Yakima].[Maddock Stored Foods]}\n" \
      "Axis #2:\n" \
      "{[Measures].[Units Shipped]}\n" \
      "{[Measures].[Unit Sales]}\n" \
      "Row #0: 10759.0\n" \
      "Row #0: 24587.0\n" \
      "Row #0: 23835.0\n" \
      "Row #0: 1696.0\n" \
      "Row #0: 8515.0\n" \
      "Row #0: 32393.0\n" \
      "Row #0: 2348.0\n" \
      "Row #0: 22734.0\n" \
      "Row #0: 24110.0\n" \
      "Row #0: 11889.0\n" \
      "Row #0: 32411.0\n" \
      "Row #0: 1860.0\n" \
      "Row #0: 10589.0\n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n" \
      "Row #1: \n"
  end

  # Java: NonEmptyTest#testNonEmptyOnNonJoiningValidMeasure
  it "non empty on non joining valid measure" do
    assert_query_returns @olap,
      "with member [Measures].[vm] as 'ValidMeasure([Measures].[Unit Sales])'" \
      "select non empty {[Warehouse].[Warehouse name].members} on 0," \
      "{[Measures].[Units Shipped],[Measures].[vm]} on 1" \
      " from [Warehouse and Sales]",
      "Axis #0:\n" \
      "{}\n" \
      "Axis #1:\n" \
      "{[Warehouse].[USA].[CA].[Beverly Hills].[Big  Quality Warehouse]}\n" \
      "{[Warehouse].[USA].[CA].[Los Angeles].[Artesia Warehousing, Inc.]}\n" \
      "{[Warehouse].[USA].[CA].[San Diego].[Jorgensen Service Storage]}\n" \
      "{[Warehouse].[USA].[CA].[San Francisco].[Food Service Storage, Inc.]}\n" \
      "{[Warehouse].[USA].[OR].[Portland].[Quality Distribution, Inc.]}\n" \
      "{[Warehouse].[USA].[OR].[Salem].[Treehouse Distribution]}\n" \
      "{[Warehouse].[USA].[WA].[Bellingham].[Foster Products]}\n" \
      "{[Warehouse].[USA].[WA].[Bremerton].[Destination, Inc.]}\n" \
      "{[Warehouse].[USA].[WA].[Seattle].[Quality Warehousing and Trucking]}\n" \
      "{[Warehouse].[USA].[WA].[Spokane].[Jones International]}\n" \
      "{[Warehouse].[USA].[WA].[Tacoma].[Jorge Garcia, Inc.]}\n" \
      "{[Warehouse].[USA].[WA].[Walla Walla].[Valdez Warehousing]}\n" \
      "{[Warehouse].[USA].[WA].[Yakima].[Maddock Stored Foods]}\n" \
      "Axis #2:\n" \
      "{[Measures].[Units Shipped]}\n" \
      "{[Measures].[vm]}\n" \
      "Row #0: 10759.0\n" \
      "Row #0: 24587.0\n" \
      "Row #0: 23835.0\n" \
      "Row #0: 1696.0\n" \
      "Row #0: 8515.0\n" \
      "Row #0: 32393.0\n" \
      "Row #0: 2348.0\n" \
      "Row #0: 22734.0\n" \
      "Row #0: 24110.0\n" \
      "Row #0: 11889.0\n" \
      "Row #0: 32411.0\n" \
      "Row #0: 1860.0\n" \
      "Row #0: 10589.0\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n" \
      "Row #1: 266,773\n"
  end

  # Java: NonEmptyTest#testVCNativeCJWithIsEmptyOnMeasure
  it "VC native CJ with is empty on measure" do
    assert_query_returns @olap,
      "with " \
      "set BM_PRODUCT as {[Product].[All Products].[Drink]} " \
      "set BM_EDU as [Education Level].[Education Level].Members " \
      "set BM_GENDER as {[Gender].[Gender].[M]} " \
      "set CJ as NonEmptyCrossJoin(BM_GENDER,NonEmptyCrossJoin(BM_EDU,BM_PRODUCT)) " \
      "set GM_PRODUCT as Generate(CJ, {[Product].CurrentMember}) " \
      "set GM_EDU as Generate(CJ, {[Education Level].CurrentMember}) " \
      "set GM_GENDER as Generate(CJ, {[Gender].CurrentMember}) " \
      "set GM_MEASURE as {[Measures].[Unit Sales]} " \
      "member [Education Level].FILTER1 as Aggregate(GM_EDU) " \
      "member [Gender].FILTER2 as Aggregate(GM_GENDER) " \
      "select " \
      "Filter(GM_PRODUCT, Not IsEmpty([Measures].[Unit Sales])) on rows, " \
      "GM_MEASURE on columns " \
      "from [Warehouse and Sales] " \
      "where ([Education Level].FILTER1, [Gender].FILTER2)",
      <<~RESULT
        Axis #0:
        {[Education Level].[FILTER1], [Gender].[FILTER2]}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Drink]}
        Row #0: 12,395
      RESULT
  end

  # Java: NonEmptyTest#testCrossJoinEvaluatorContext1
  it "cross join evaluator context 1" do
    assert_query_returns @olap,
      "With " \
      "Set [*NATIVE_CJ_SET] as " \
      "'NonEmptyCrossJoin([*BASE_MEMBERS_Store], [*BASE_MEMBERS_Products])' " \
      "Set [*TOP_BOTTOM_SET] as " \
      "'Order([*GENERATED_MEMBERS_Store], ([Measures].[Unit Sales], " \
      "[Product].[All Products].[*TOP_BOTTOM_MEMBER]), BDESC)' " \
      "Set [*BASE_MEMBERS_Store] as '[Store].members' " \
      "Set [*GENERATED_MEMBERS_Store] as 'Generate([*NATIVE_CJ_SET], {[Store].CurrentMember})' " \
      "Set [*BASE_MEMBERS_Products] as " \
      "'{[Product].[All Products].[Food], [Product].[All Products].[Drink], " \
      "[Product].[All Products].[Non-Consumable]}' " \
      "Set [*GENERATED_MEMBERS_Products] as " \
      "'Generate([*NATIVE_CJ_SET], {[Product].CurrentMember})' " \
      "Member [Product].[All Products].[*TOP_BOTTOM_MEMBER] as " \
      "'Aggregate([*GENERATED_MEMBERS_Products])'" \
      "Member [Measures].[*TOP_BOTTOM_MEMBER] as 'Rank([Store].CurrentMember,[*TOP_BOTTOM_SET])' " \
      "Member [Store].[All Stores].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "'sum(Filter([*GENERATED_MEMBERS_Store], [Measures].[*TOP_BOTTOM_MEMBER] <= 10))'" \
      "Select {[Measures].[Store Cost]} on columns, " \
      "Non Empty Filter(Generate([*NATIVE_CJ_SET], {([Store].CurrentMember)}), " \
      "[Measures].[*TOP_BOTTOM_MEMBER] <= 10) on rows From [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Store Cost]}
        Axis #2:
        {[Store].[All Stores]}
        {[Store].[USA]}
        {[Store].[USA].[CA]}
        {[Store].[USA].[OR]}
        {[Store].[USA].[OR].[Portland]}
        {[Store].[USA].[OR].[Salem]}
        {[Store].[USA].[OR].[Salem].[Store 13]}
        {[Store].[USA].[WA]}
        {[Store].[USA].[WA].[Tacoma]}
        {[Store].[USA].[WA].[Tacoma].[Store 17]}
        Row #0: 225,627.23
        Row #1: 225,627.23
        Row #2: 63,530.43
        Row #3: 56,772.50
        Row #4: 21,948.94
        Row #5: 34,823.56
        Row #6: 34,823.56
        Row #7: 105,324.31
        Row #8: 29,959.28
        Row #9: 29,959.28
      RESULT
  end

  # Java: NonEmptyTest#testMondrian2202WithConflictingMemberInSlicer
  it "mondrian 2202 with conflicting member in slicer" do
    references_to_time_member = [
      "[Time].[1997].[Q3].[9]",
      "[Time].[Time].CurrentMember",
      "[Time].[1997].[Q4].[10].PrevMember"
    ]

    references_to_time_member.each do |time_member|
      assert_query_returns @olap,
        "with member [Measures].[YTD Unit Sales] as " \
        "'Sum(Ytd(#{time_member}), [Measures].[Unit Sales])'\n" \
        "select\n" \
        "{[Measures].[YTD Unit Sales]}\n" \
        "ON COLUMNS,\n" \
        "NON EMPTY Crossjoin(\n" \
        "{[Customers].[All Customers]}\n" \
        ", [Product].[Drink].[Dairy].[Dairy].[Milk].[Booker].Children) ON ROWS\n" \
        "from [Sales]\n" \
        "where\n" \
        "{ [Time].[1997].[Q3].[9]}",
        <<~RESULT
          Axis #0:
          {[Time].[1997].[Q3].[9]}
          Axis #1:
          {[Measures].[YTD Unit Sales]}
          Axis #2:
          {[Customers].[All Customers], [Product].[Drink].[Dairy].[Dairy].[Milk].[Booker].[Booker 1% Milk]}
          {[Customers].[All Customers], [Product].[Drink].[Dairy].[Dairy].[Milk].[Booker].[Booker 2% Milk]}
          {[Customers].[All Customers], [Product].[Drink].[Dairy].[Dairy].[Milk].[Booker].[Booker Buttermilk]}
          {[Customers].[All Customers], [Product].[Drink].[Dairy].[Dairy].[Milk].[Booker].[Booker Chocolate Milk]}
          {[Customers].[All Customers], [Product].[Drink].[Dairy].[Dairy].[Milk].[Booker].[Booker Whole Milk]}
          Row #0: 147
          Row #1: 136
          Row #2: 84
          Row #3: 94
          Row #4: 101
        RESULT
    end
  end

  # Java: NonEmptyTest#testMondrian2202WithAggTopCountSet
  it "mondrian 2202 with agg top count set" do
    # in slicer
    assert_query_returns @olap,
      "with member measures.top5Prod as " \
      "'aggregate(topcount(" \
      "crossjoin( {time.[1997]}, product.[product name].members), 5, measures.[unit sales]), measures.[unit " \
      "sales])'" \
      " select measures.top5Prod on 0, non empty crossjoin({[Marital Status].[M]}, gender.gender.members) on 1" \
      " from sales where time.[1998].[Q1]",
      <<~RESULT
        Axis #0:
        {[Time].[1998].[Q1]}
        Axis #1:
        {[Measures].[top5Prod]}
        Axis #2:
        {[Marital Status].[M], [Gender].[F]}
        {[Marital Status].[M], [Gender].[M]}
        Row #0: 398
        Row #1: 385
      RESULT
    # in CJ
    assert_query_returns @olap,
      "with member measures.top5Prod as " \
      "'aggregate(topcount(" \
      "crossjoin( {time.[1997]}, product.[product name].members), 5, measures.[unit sales]), measures.[unit " \
      "sales])'" \
      " select measures.top5Prod on 0, non empty crossjoin({[Time].[1998].[Q1]}, gender.gender.members) on 1" \
      " from sales",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[top5Prod]}
        Axis #2:
        {[Time].[1998].[Q1], [Gender].[F]}
        {[Time].[1998].[Q1], [Gender].[M]}
        Row #0: 699
        Row #1: 699
      RESULT
  end

  # Java: NonEmptyTest#testBug1515302
  it "bug 1515302" do
    cube_xml = <<~XML
      <Cube name="Bug1515302">
        <Table name="sales_fact_1997"/>
        <Dimension name="Promotions" foreignKey="promotion_id">
          <Hierarchy hasAll="false" primaryKey="promotion_id">
            <Table name="promotion"/>
            <Level name="Promotion Name" column="promotion_name" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
        <Dimension name="Customers" foreignKey="customer_id">
          <Hierarchy hasAll="true" allMemberName="All Customers" primaryKey="customer_id">
            <Table name="customer"/>
            <Level name="Country" column="country" uniqueMembers="true"/>
            <Level name="State Province" column="state_province" uniqueMembers="true"/>
            <Level name="City" column="city" uniqueMembers="false"/>
            <Level name="Name" column="customer_id" type="Numeric" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
        <Measure name="Unit Sales" column="unit_sales" aggregator="sum"/>
      </Cube>
    XML
    schema = SchemaHelper::FOODMART_SCHEMA.sub("<VirtualCube", "#{cube_xml}<VirtualCube")
    params = CONNECTION_PARAMS.merge(catalog_content: schema)
    params.delete(:catalog)
    olap = Mondrian::OLAP::Connection.create(params)
    begin
      assert_query_returns(olap,
        "select {[Measures].[Unit Sales]} on columns, " \
        "non empty crossjoin({[Promotions].[Big Promo]}, " \
        "Descendants([Customers].[USA], [City], " \
        "SELF_AND_BEFORE)) on rows " \
        "from [Bug1515302]", <<~RESULT)
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Promotions].[Big Promo], [Customers].[USA]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Anacortes]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Ballard]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Bellingham]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Burien]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Everett]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Issaquah]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Kirkland]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Lynnwood]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Marysville]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Olympia]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Puyallup]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Redmond]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Renton]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Seattle]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Sedro Woolley]}
        {[Promotions].[Big Promo], [Customers].[USA].[WA].[Tacoma]}
        Row #0: 1,789
        Row #1: 1,789
        Row #2: 20
        Row #3: 35
        Row #4: 15
        Row #5: 18
        Row #6: 60
        Row #7: 42
        Row #8: 36
        Row #9: 79
        Row #10: 58
        Row #11: 520
        Row #12: 438
        Row #13: 14
        Row #14: 20
        Row #15: 65
        Row #16: 3
        Row #17: 366
      RESULT
    ensure
      olap.close
    end
  end

  # Java: NonEmptyTest#testNonEmptyWithWeirdDefaultMember
  # Tests the behavior if you have NON EMPTY on both axes, and the default
  # member of a hierarchy is not 'all' or the first child.
  #
  # The Java test adds the new [Time] dimension next to the shared one, so
  # the cube has two [Time] dimensions. The test replaces the shared [Time]
  # dimension of the Sales cube instead, so that the new default member
  # applies. The Java test returns early, because Bug.BugMondrian229Fixed is
  # false. This fork gives the expected result, so the test runs.
  it "non empty with weird default member" do
    time_usage = '<DimensionUsage name="Time" source="Time" foreignKey="time_id"/>'
    time_dimension = <<~XML
      <Dimension name="Time" type="TimeDimension" foreignKey="time_id">
        <Hierarchy hasAll="false" primaryKey="time_id" defaultMember="[Time].[1997].[Q1].[1]" >
          <Table name="time_by_day"/>
          <Level name="Year" column="the_year" type="Numeric" uniqueMembers="true"
              levelType="TimeYears"/>
          <Level name="Quarter" column="quarter" uniqueMembers="false"
              levelType="TimeQuarters"/>
          <Level name="Month" column="month_of_year" uniqueMembers="false" type="Numeric"
              levelType="TimeMonths"/>
        </Hierarchy>
      </Dimension>
    XML
    schema = SchemaHelper::FOODMART_SCHEMA.dup
    usage_position = schema.index(time_usage, schema.index('<Cube name="Sales"'))
    schema[usage_position, time_usage.length] = time_dimension
    olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(catalog_content: schema))
    begin
      # Check that the grand total is different than when [Time].[1997] is
      # the default member.
      assert_query_returns olap, "select from [Sales]", <<~RESULT
        Axis #0:
        {}
        21,628
      RESULT

      # Results of this query agree with MSAS 2000 SP1.
      # The query gives the same results if the default member of [Time]
      # is [Time].[1997] or [Time].[1997].[Q1].[1].
      assert_query_returns olap, <<~MDX, <<~RESULT
        select
        NON EMPTY Crossjoin({[Time].[1997].[Q2].[4]}, [Customers].[Country].members) on columns,
        NON EMPTY [Product].[All Products].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Portsmouth].children on rows
        from sales
      MDX
        Axis #0:
        {}
        Axis #1:
        {[Time].[1997].[Q2].[4], [Customers].[USA]}
        Axis #2:
        {[Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Portsmouth].[Portsmouth Imported Beer]}
        {[Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Portsmouth].[Portsmouth Light Beer]}
        Row #0: 3
        Row #1: 21
      RESULT
    ensure
      olap.close
    end
  end

  # Java: NonEmptyTest#testBug1791609NonEmptyCrossJoinEliminatesCalcMember
  # Tests bug 1791609, "CrossJoin non empty optimizer eliminates calculated member".
  # The Java test returns early, because Bug.BugMondrian328Fixed is false. This
  # fork gives the expected result, so the test runs.
  it "bug 1791609 non empty cross join eliminates calc member" do
    # From the bug:
    #   With NON EMPTY (mondrian.rolap.nonempty) behavior set to true
    #   the following mdx return no result. The same mdx returns valid
    #   result when NON EMPTY is turned off.
    assert_query_returns @olap, <<~MDX, <<~RESULT
        WITH
        MEMBER Measures.Calc AS '[Measures].[Profit] * 2', SOLVE_ORDER=1000
        MEMBER Product.Conditional as 'Iif (Measures.CurrentMember IS Measures.[Calc], Measures.CurrentMember, null)', SOLVE_ORDER=2000
        SET [S2] AS '{[Store].MEMBERS}'
        SET [S1] AS 'CROSSJOIN({[Customers].[All Customers]},{Product.Conditional})'
        SELECT
        NON EMPTY GENERATE({Measures.[Calc]},
                  CROSSJOIN(HEAD( {([Measures].CURRENTMEMBER)},
                                   1
                                ),
                             {[S1]}
                          ),
                           ALL
                         )
                                           ON AXIS(0),
        NON EMPTY [S2] ON AXIS(1)
        FROM [Sales]
    MDX
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Calc], [Customers].[All Customers], [Product].[Conditional]}
        Axis #2:
        {[Store].[All Stores]}
        {[Store].[USA]}
        {[Store].[USA].[CA]}
        {[Store].[USA].[CA].[Beverly Hills]}
        {[Store].[USA].[CA].[Beverly Hills].[Store 6]}
        {[Store].[USA].[CA].[Los Angeles]}
        {[Store].[USA].[CA].[Los Angeles].[Store 7]}
        {[Store].[USA].[CA].[San Diego]}
        {[Store].[USA].[CA].[San Diego].[Store 24]}
        {[Store].[USA].[CA].[San Francisco]}
        {[Store].[USA].[CA].[San Francisco].[Store 14]}
        {[Store].[USA].[OR]}
        {[Store].[USA].[OR].[Portland]}
        {[Store].[USA].[OR].[Portland].[Store 11]}
        {[Store].[USA].[OR].[Salem]}
        {[Store].[USA].[OR].[Salem].[Store 13]}
        {[Store].[USA].[WA]}
        {[Store].[USA].[WA].[Bellingham]}
        {[Store].[USA].[WA].[Bellingham].[Store 2]}
        {[Store].[USA].[WA].[Bremerton]}
        {[Store].[USA].[WA].[Bremerton].[Store 3]}
        {[Store].[USA].[WA].[Seattle]}
        {[Store].[USA].[WA].[Seattle].[Store 15]}
        {[Store].[USA].[WA].[Spokane]}
        {[Store].[USA].[WA].[Spokane].[Store 16]}
        {[Store].[USA].[WA].[Tacoma]}
        {[Store].[USA].[WA].[Tacoma].[Store 17]}
        {[Store].[USA].[WA].[Walla Walla]}
        {[Store].[USA].[WA].[Walla Walla].[Store 22]}
        {[Store].[USA].[WA].[Yakima]}
        {[Store].[USA].[WA].[Yakima].[Store 23]}
        Row #0: $679,221.79
        Row #1: $679,221.79
        Row #2: $191,274.83
        Row #3: $54,967.60
        Row #4: $54,967.60
        Row #5: $65,547.49
        Row #6: $65,547.49
        Row #7: $65,435.21
        Row #8: $65,435.21
        Row #9: $5,324.53
        Row #10: $5,324.53
        Row #11: $171,009.14
        Row #12: $66,219.69
        Row #13: $66,219.69
        Row #14: $104,789.45
        Row #15: $104,789.45
        Row #16: $316,937.82
        Row #17: $5,685.23
        Row #18: $5,685.23
        Row #19: $63,548.67
        Row #20: $63,548.67
        Row #21: $63,374.53
        Row #22: $63,374.53
        Row #23: $59,677.94
        Row #24: $59,677.94
        Row #25: $89,769.36
        Row #26: $89,769.36
        Row #27: $5,651.26
        Row #28: $5,651.26
        Row #29: $29,230.83
        Row #30: $29,230.83
    RESULT
  end

  # Java: NonEmptyTest#testCrossJoinEvaluatorContext2
  it "cross join evaluator context 2" do
    assert_query_returns @olap,
      "With Set [*NATIVE_CJ_SET] as " \
      "'NonEmptyCrossJoin([*BASE_MEMBERS_Dates], [*BASE_MEMBERS_Stores])' " \
      "Set [*BASE_MEMBERS_Dates] as '{[Time].[1997].[Q1], [Time].[1997].[Q2]}' " \
      "Set [*GENERATED_MEMBERS_Dates] as " \
      "'Generate([*NATIVE_CJ_SET], {[Time].[Time].CurrentMember})' " \
      "Set [*GENERATED_MEMBERS_Measures] as '{[Measures].[*SUMMARY_METRIC_0]}' " \
      "Set [*BASE_MEMBERS_Stores] as '{[Store].[USA].[CA], [Store].[USA].[WA]}' " \
      "Set [*GENERATED_MEMBERS_Stores] as " \
      "'Generate([*NATIVE_CJ_SET], {[Store].CurrentMember})' " \
      "Member [Time].[Time].[*SM_CTX_SEL] as 'Aggregate([*GENERATED_MEMBERS_Dates])' " \
      "Member [Measures].[*SUMMARY_METRIC_0] as " \
      "'[Measures].[Unit Sales]/([Measures].[Unit Sales],[Time].[*SM_CTX_SEL])', " \
      "FORMAT_STRING = '0.00%' " \
      "Member [Time].[Time].[*SUBTOTAL_MEMBER_SEL~SUM] as 'sum([*GENERATED_MEMBERS_Dates])' " \
      "Member [Store].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "'sum(Filter([*GENERATED_MEMBERS_Stores], " \
      "([Measures].[Unit Sales], [Time].[*SUBTOTAL_MEMBER_SEL~SUM]) > 0.0))' " \
      "Select Union " \
      "(CrossJoin " \
      "(Filter " \
      "(Generate([*NATIVE_CJ_SET], {([Time].[Time].CurrentMember)}), " \
      "Not IsEmpty ([Measures].[Unit Sales])), " \
      "[*GENERATED_MEMBERS_Measures]), " \
      "CrossJoin " \
      "(Filter " \
      "({[Time].[*SUBTOTAL_MEMBER_SEL~SUM]}, " \
      "Not IsEmpty ([Measures].[Unit Sales])), " \
      "[*GENERATED_MEMBERS_Measures])) on columns, " \
      "Non Empty Union " \
      "(Filter " \
      "(Filter " \
      "(Generate([*NATIVE_CJ_SET], " \
      "{([Store].CurrentMember)}), " \
      "([Measures].[Unit Sales], " \
      "[Time].[*SUBTOTAL_MEMBER_SEL~SUM]) > 0.0), " \
      "Not IsEmpty ([Measures].[Unit Sales])), " \
      "Filter(" \
      "{[Store].[*SUBTOTAL_MEMBER_SEL~SUM]}, " \
      "Not IsEmpty ([Measures].[Unit Sales]))) on rows " \
      "From [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Time].[1997].[Q1], [Measures].[*SUMMARY_METRIC_0]}
        {[Time].[1997].[Q2], [Measures].[*SUMMARY_METRIC_0]}
        {[Time].[*SUBTOTAL_MEMBER_SEL~SUM], [Measures].[*SUMMARY_METRIC_0]}
        Axis #2:
        {[Store].[USA].[CA]}
        {[Store].[USA].[WA]}
        {[Store].[*SUBTOTAL_MEMBER_SEL~SUM]}
        Row #0: 48.34%
        Row #0: 51.66%
        Row #0: 100.00%
        Row #1: 50.53%
        Row #1: 49.47%
        Row #1: 100.00%
        Row #2: 49.72%
        Row #2: 50.28%
        Row #2: 100.00%
      RESULT
  end

  # Java: NonEmptyTest#testContextAtAllWorksWithConstraint
  it "context at all works with constraint" do
    cube_xml = <<~XML
      <Cube name="onlyGender">
        <Table name="sales_fact_1997"/>
        <Dimension name="Gender" foreignKey="customer_id">
          <Hierarchy hasAll="true" allMemberName="All Gender" primaryKey="customer_id">
            <Table name="customer"/>
            <Level name="Gender" column="gender" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
        <Measure name="Unit Sales" column="unit_sales" aggregator="sum"/>
      </Cube>
    XML
    schema = SchemaHelper::FOODMART_SCHEMA.sub("<VirtualCube", "#{cube_xml}<VirtualCube")
    params = CONNECTION_PARAMS.merge(catalog_content: schema)
    params.delete(:catalog)
    olap = Mondrian::OLAP::Connection.create(params)
    begin
      assert_query_returns olap,
        " select " \
        " NON EMPTY {[Measures].[Unit Sales]} ON COLUMNS, " \
        " NON EMPTY {[Gender].[Gender].Members} ON ROWS " \
        " from [onlyGender] ",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Measures].[Unit Sales]}
          Axis #2:
          {[Gender].[F]}
          {[Gender].[M]}
          Row #0: 131,558
          Row #1: 135,215
        RESULT
    ensure
      olap.close
    end
  end

  # Java: NonEmptyTest#testDefaultMemberNonEmptyContext
  it "default member non empty context" do
    olap = connection_with_modified_cube("Sales",
      dimensions: <<~XML
        <Dimension name="Store2"  foreignKey="store_id" >
          <Hierarchy hasAll="false" primaryKey="store_id"  defaultMember='[Store2].[USA].[OR]'>
            <Table name="store"/>
            <Level name="Store Country" column="store_country"  uniqueMembers="true"/>
            <Level name="Store State" column="store_state" uniqueMembers="true"/>
            <Level name="Store City" column="store_city" uniqueMembers="false" />
          </Hierarchy>
        </Dimension>
      XML
    )
    begin
      assert_query_returns olap,
        "with member measures.one as '1' select non empty store2.usa.[OR].children on 0, measures.one on 1 from sales",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Store2].[USA].[OR].[Portland]}
          {[Store2].[USA].[OR].[Salem]}
          Axis #2:
          {[Measures].[one]}
          Row #0: 1
          Row #0: 1
        RESULT
      assert_query_returns olap,
        "with member measures.one as '1' " \
        "select store2.usa.[OR].children on 0, measures.one on 1 from sales",
        <<~RESULT
          Axis #0:
          {}
          Axis #1:
          {[Store2].[USA].[OR].[Portland]}
          {[Store2].[USA].[OR].[Salem]}
          Axis #2:
          {[Measures].[one]}
          Row #0: 1
          Row #0: 1
        RESULT
    ensure
      olap.close
    end
  end

  # Java: NonEmptyTest#testLookupMemberCache
  it "lookup member cache" do
    with_fresh_connection do |olap|
      # there currently isn't a cube member to children cache, only
      # a shared cache so use the shared smart member reader
      smart_reader = smart_member_reader(olap, "Store")
      clear_and_harden_cache(private_field(smart_reader, "cacheHelper"))
      clear_and_harden_cache(smart_reader.getRolapCubeMemberCacheHelper)
      shared_cache_helper = private_field(smart_member_reader(olap, "Store", shared: true), "cacheHelper")
      clear_and_harden_cache(shared_cache_helper)

      result = execute_raw(olap, "select {[Store].[All Stores].[USA].[CA].[San Francisco]} on columns from [Sales]")
      key_count = private_field(shared_cache_helper, "mapKeyToMember").size
      assert key_count <= 5, "no additional members should be read: #{key_count}"
      san_francisco = result.getAxes[0].getPositions.get(0).get(0)
      california = san_francisco.getParentMember

      # convert back to shared members
      california = california.getRolapMember
      san_francisco = san_francisco.getRolapMember

      constraint_factory = Java::MondrianRolap::SqlConstraintFactory.instance
      children = private_field(shared_cache_helper, "mapMemberToChildren")
        .get(california, constraint_factory.getMemberChildrenConstraint(nil))
      assert_nil children, "children of [CA] are not in cache"

      named_children = private_field(shared_cache_helper, "mapParentToNamedChildren").get(california)
      refute_nil named_children, "child [San Francisco] of [CA] is in cache"
      assert_equal true, named_children.contains(san_francisco), "[San Francisco] expected"
    end
  end

  # Java: NonEmptyTest#testLevelMembers
  it "level members" do
    with_fresh_connection do |olap|
      smart_reader = smart_member_reader(olap, "Customers")
      # use the RolapCubeHierarchy's member cache for levels
      cube_cache_helper = private_field(smart_reader, "rolapCubeCacheHelper")
      clear_and_harden_cache(cube_cache_helper)
      reader_cache_helper = private_field(smart_reader, "cacheHelper")
      clear_and_harden_cache(reader_cache_helper)

      # use the shared member cache for mapMemberToChildren
      shared_cache_helper = private_field(smart_member_reader(olap, "Customers", shared: true), "cacheHelper")
      clear_and_harden_cache(shared_cache_helper)

      result = execute_raw_test_case(olap, 50, 21,
        "select \n" \
        "{[Measures].[Unit Sales]} ON columns,\n" \
        "NON EMPTY {[Customers].[All Customers], [Customers].[Name].Members} ON rows\n" \
        "from [Sales]\n" \
        "where ([Store].[All Stores].[USA].[CA].[San Francisco].[Store 14], [Time].[1997].[Q1].[1])")
      name_level = smart_reader.getHierarchy.getLevels.to_a.last

      # evaluator for [All Customers], [Store 14], [1/1/1997]
      context = raw_evaluator(result, [0, 0])
      constraint_factory = Java::MondrianRolap::SqlConstraintFactory.instance
      level_members = private_field(cube_cache_helper, "mapLevelToMembers")

      # make sure that [Customers].[Name].Members is NOT in cache
      assert_nil level_members.get(name_level, constraint_factory.getLevelMembersConstraint(nil))
      # make sure that NON EMPTY [Customers].[Name].Members IS in cache
      context.setNonEmpty(true)
      list = level_members.get(name_level, constraint_factory.getLevelMembersConstraint(context))
      if mondrian_property(:EnableRolapCubeMemberCache).get
        refute_nil list
        assert_equal 20, list.size
      end

      # make sure that the parent/child for the context are cached
      # [Customers].[USA].[CA].[Burlingame].[Peggy Justice]
      member = result.getAxes[1].getPositions.get(1).get(0)
      parent = member.getParentMember.getRolapMember
      member = member.getRolapMember

      # lookup all children of [Burlingame] -> not in cache
      assert_nil private_field(shared_cache_helper, "mapMemberToChildren")
        .get(parent, constraint_factory.getMemberChildrenConstraint(nil))

      # lookup NON EMPTY children of [Burlingame] -> yes these are in cache
      list = private_field(reader_cache_helper, "mapMemberToChildren")
        .get(parent, constraint_factory.getMemberChildrenConstraint(context))
      refute_nil list
      assert_equal true, list.contains(member)
    end
  end

  # Java: NonEmptyTest#testLevelMembersWithoutNonEmpty
  it "level members without non empty" do
    with_fresh_connection do |olap|
      smart_reader = smart_member_reader(olap, "Customers")
      cube_cache_helper = private_field(smart_reader, "rolapCubeCacheHelper")
      clear_and_harden_cache(cube_cache_helper)
      clear_and_harden_cache(private_field(smart_reader, "cacheHelper"))
      shared_cache_helper = private_field(smart_member_reader(olap, "Customers", shared: true), "cacheHelper")
      clear_and_harden_cache(shared_cache_helper)

      result = execute_raw(olap,
        "select \n" \
        "{[Measures].[Unit Sales]} ON columns,\n" \
        "{[Customers].[All Customers], [Customers].[Name].Members} ON rows\n" \
        "from [Sales]\n" \
        "where ([Store].[All Stores].[USA].[CA].[San Francisco].[Store 14], [Time].[1997].[Q1].[1])")
      name_level = smart_reader.getHierarchy.getLevels.to_a.last

      # evaluator for [All Customers], [Store 14], [1/1/1997]
      context = raw_evaluator(result, [0, 0])
      constraint_factory = Java::MondrianRolap::SqlConstraintFactory.instance
      level_members = private_field(cube_cache_helper, "mapLevelToMembers")

      # make sure that [Customers].[Name].Members IS in cache
      list = level_members.get(name_level, constraint_factory.getLevelMembersConstraint(nil))
      if mondrian_property(:EnableRolapCubeMemberCache).get
        refute_nil list
        assert_equal 10_281, list.size
      end
      # make sure that NON EMPTY [Customers].[Name].Members is NOT in cache
      context.setNonEmpty(true)
      assert_nil level_members.get(name_level, constraint_factory.getLevelMembersConstraint(context))

      # make sure that the parent/child for the context are cached
      # [Customers].[Canada].[BC].[Burnaby]
      member = result.getAxes[1].getPositions.get(1).get(0)
      parent = member.getParentMember.getRolapMember
      member = member.getRolapMember
      member_to_children = private_field(shared_cache_helper, "mapMemberToChildren")

      # lookup all children of [Burnaby] -> yes, found in cache
      list = member_to_children.get(parent, constraint_factory.getMemberChildrenConstraint(nil))
      refute_nil list
      assert_equal true, list.contains(member)

      # lookup NON EMPTY children of [Burlingame] -> not in cache
      assert_nil member_to_children.get(parent, constraint_factory.getMemberChildrenConstraint(context))
    end
  end

  # Java: NonEmptyTest#testNonEmptyDescendants
  it "non empty descendants" do
    with_fresh_connection do |olap|
      reader_cache_helper = private_field(smart_member_reader(olap, "Customers"), "cacheHelper")
      clear_and_harden_cache(reader_cache_helper)
      shared_cache_helper = private_field(smart_member_reader(olap, "Customers"), "cacheHelper")
      clear_and_harden_cache(shared_cache_helper)

      mdx = "select \n" \
            "{[Measures].[Unit Sales]} ON columns, " \
            "NON EMPTY {[Customers].[All Customers], Descendants([Customers].[All Customers].[USA].[CA], [Customers]" \
            ".[Name])} on rows " \
            "from [Sales] " \
            "where ([Store].[All Stores].[USA].[CA].[San Francisco].[Store 14], [Time].[1997].[Q1].[1])"
      result = execute_raw_test_case(olap, 45, 21, mdx)
      # [Customers].[All Customers].[USA].[CA].[Burlingame].[Peggy Justice]
      peggy = result.getAxes[1].getPositions.get(1).get(0)
      burlingame = peggy.getParentMember.getRolapMember
      peggy = peggy.getRolapMember

      constraint_factory = Java::MondrianRolap::SqlConstraintFactory.instance
      member_to_children = private_field(shared_cache_helper, "mapMemberToChildren")
      # all children of burlingame are not in cache
      assert_nil member_to_children.get(burlingame, constraint_factory.getMemberChildrenConstraint(nil))
      # but non empty children is
      evaluator = raw_evaluator(result, [0, 0])
      evaluator.setNonEmpty(true)
      list = member_to_children.get(burlingame, constraint_factory.getMemberChildrenConstraint(evaluator))
      refute_nil list
      assert_equal true, list.contains(peggy)

      # now we run the same query again, this time everything must come out
      # of the cache
      registry = get_native_registry(olap)
      proxy, handler = create_native_listener(registry)
      set_native_listener(registry, proxy)
      begin
        execute_raw_test_case(olap, 45, 21, mdx)
        assert_equal false, handler.execute_sql, "expected caching"
      ensure
        set_native_listener(registry, nil)
      end
    end
  end

  # Java: NonEmptyTest#testNotNativeVirtualCubeCrossJoinUnsupported
  it "not native virtual cube cross join unsupported" do
    mdx = "select " \
          "{[Measures].AllMembers} on columns, " \
          "NonEmptyCrossJoin([Product].[All Products].children, " \
          "[Store].[All Stores].children) on rows " \
          "from [Warehouse and Sales]"
    expected_message = "Unable to use native SQL evaluation for 'NonEmptyCrossJoin'"

    # Set up a Log4j listener to detect alerts. Mondrian's static LOGGER field
    # gives the LoggerContext that Mondrian logs to.
    logger_field = Java::MondrianRolap::RolapUtil.java_class.getDeclaredField("LOGGER")
    logger_field.accessible = true
    log4j_context = logger_field.get(nil).getContext
    log4j_configuration = log4j_context.getConfiguration
    alert_listener = NonEmptyLogEventCapture.new("NonEmptyAlertListener")
    alert_listener.start
    log4j_configuration.addAppender(alert_listener)
    logger_config = Java::OrgApacheLoggingLog4jCoreConfig::LoggerConfig.new(
      "mondrian.rolap.RolapUtil", Java::OrgApacheLoggingLog4j::Level::WARN, true)
    logger_config.addAppender(alert_listener, nil, nil)
    log4j_configuration.addLogger("mondrian.rolap.RolapUtil", logger_config)
    log4j_context.updateLoggers

    count_events = lambda do |level|
      alert_listener.log_events.count do |event|
        event.getLevel == level && event.getMessage.getFormattedMessage.include?(expected_message)
      end
    end

    begin
      with_properties(EnableNativeCrossJoin: true) do
        # Verify that an exception is thrown if alerting is set to ERROR
        with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
          error = assert_raises(Mondrian::OLAP::Error) { check_not_native(3, mdx) }
          cause = error.root_cause
          cause = cause.getCause while cause.getCause && cause.getCause != cause
          assert_kind_of Java::MondrianOlap::NativeEvaluationUnsupportedException, cause
        end
        assert_equal 1, count_events.call(Java::OrgApacheLoggingLog4j::Level::ERROR), "logged error count check"
        alert_listener.log_events.clear

        # Verify that exactly one warning is posted but execution succeeds
        # if alerting is set to WARN
        with_properties(AlertNativeEvaluationUnsupported: "WARN") do
          check_not_native(3, mdx)
        end
        assert_equal 1, count_events.call(Java::OrgApacheLoggingLog4j::Level::WARN), "logged warning count check"
        alert_listener.log_events.clear

        # Verify that no warning is posted if native evaluation is
        # explicitly disabled
        with_properties(AlertNativeEvaluationUnsupported: "WARN", EnableNativeCrossJoin: false) do
          check_not_native(3, mdx)
        end
        assert_equal 0, count_events.call(Java::OrgApacheLoggingLog4j::Level::WARN), "logged warning count check"
      end
    ensure
      alert_listener.stop
      log4j_configuration.removeLogger("mondrian.rolap.RolapUtil")
      log4j_context.updateLoggers
    end
  end

  # Java: NonEmptyTest#testMultiLevelMemberConstraintNonNullParent
  it "multi level member constraint non null parent" do
    assert_query_sql(
      "with " \
      "set [Filtered Store City Set] as " \
      "{[Store].[USA].[OR].[Portland], " \
      " [Store].[USA].[OR].[Salem], " \
      " [Store].[USA].[CA].[San Francisco], " \
      " [Store].[USA].[WA].[Tacoma]} " \
      "set [NECJ] as NonEmptyCrossJoin([Filtered Store City Set], {[Product].[Product Family].Food}) " \
      "select [NECJ] on columns from [Sales]",
      fragments: [
        "select store.store_country as c0, store.store_state as c1, store.store_city as c2, " \
        "product_class.product_family as c3",
        "store.store_city", "store.store_state", "'portland'", "'salem'", "'san francisco'", "'tacoma'",
        "(product_class.product_family = 'food')"
      ],
      # The Java pattern has the upstream order of the FROM tables and WHERE
      # conditions. This fork adds the fact table and the constraints first
      # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
      mysql:
        "select `store`.`store_country` as `c0`, `store`.`store_state` as `c1`, `store`.`store_city` as " \
        "`c2`, `product_class`.`product_family` as `c3` from `sales_fact_1997` as `sales_fact_1997`, " \
        "`store` as `store`, `product` as `product`, `product_class` as `product_class` where " \
        "`sales_fact_1997`.`store_id` = `store`.`store_id` and ((`store`.`store_city`, " \
        "`store`.`store_state`) in (('Portland', 'OR'), ('Salem', 'OR'), ('San Francisco', 'CA'), " \
        "('Tacoma', 'WA'))) and `product`.`product_class_id` = `product_class`.`product_class_id` and " \
        "`sales_fact_1997`.`product_id` = `product`.`product_id` and (`product_class`.`product_family` = " \
        "'Food') group by `store`.`store_country`, `store`.`store_state`, `store`.`store_city`, " \
        "`product_class`.`product_family` order by ISNULL(`c0`) ASC, `c0` ASC, ISNULL(`c1`) ASC, `c1` " \
        "ASC, ISNULL(`c2`) ASC, `c2` ASC, ISNULL(`c3`) ASC, `c3` ASC")
  end

  # Java: NonEmptyTest#testMultiLevelMemberConstraintNullParent
  it "multi level member constraint null parent" do
    with_properties(GenerateFormattedSql: true) do
      catalog = catalog_with(
        dimension: <<~XML,
          <Dimension name="Warehouse2">
            <Hierarchy hasAll="true" primaryKey="warehouse_id">
              <Table name="warehouse"/>
              <Level name="address3" column="wa_address3" uniqueMembers="true"/>
              <Level name="address2" column="wa_address2" uniqueMembers="true"/>
              <Level name="address1" column="wa_address1" uniqueMembers="false"/>
              <Level name="name" column="warehouse_name" uniqueMembers="false"/>
            </Hierarchy>
          </Dimension>
        XML
        cube: <<~XML
          <Cube name="Warehouse2">
            <Table name="inventory_fact_1997"/>
            <DimensionUsage name="Product" source="Product" foreignKey="product_id"/>
            <DimensionUsage name="Warehouse2" source="Warehouse2" foreignKey="warehouse_id"/>
            <Measure name="Warehouse Cost" column="warehouse_cost" aggregator="sum"/>
            <Measure name="Warehouse Sales" column="warehouse_sales" aggregator="sum"/>
          </Cube>
        XML
      )
      assert_query_sql(
        "with\n" \
        "set [Filtered Warehouse Set] as " \
        "{[Warehouse2].[#null].[#null].[5617 Saclan Terrace].[Arnold and Sons]," \
        " [Warehouse2].[#null].[#null].[3377 Coachman Place].[Jones International]} " \
        "set [NECJ] as NonEmptyCrossJoin([Filtered Warehouse Set], {[Product].[Product Family].Food}) " \
        "select [NECJ] on columns from [Warehouse2]",
        catalog: catalog,
        fragments: ["warehouse.wa_address2 is null", "warehouse.warehouse_name", "warehouse.wa_address1", "'arnold and sons'",
          "'5617 saclan terrace'", "'jones international'", "'3377 coachman place'",
          "(product_class.product_family = 'food')"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        mysql:
          "select `warehouse`.`wa_address3` as `c0`, `warehouse`.`wa_address2` as `c1`, " \
          "`warehouse`.`wa_address1` as `c2`, `warehouse`.`warehouse_name` as `c3`, " \
          "`product_class`.`product_family` as `c4` from `inventory_fact_1997` as `inventory_fact_1997`, " \
          "`warehouse` as `warehouse`, `product` as `product`, `product_class` as `product_class` where " \
          "`inventory_fact_1997`.`warehouse_id` = `warehouse`.`warehouse_id` and ((( " \
          "`warehouse`.`wa_address2` IS NULL ) and (`warehouse`.`warehouse_name`, " \
          "`warehouse`.`wa_address1`) in (('Arnold and Sons', '5617 Saclan Terrace'), ('Jones " \
          "International', '3377 Coachman Place')))) and `product`.`product_class_id` = " \
          "`product_class`.`product_class_id` and `inventory_fact_1997`.`product_id` = " \
          "`product`.`product_id` and (`product_class`.`product_family` = 'Food') group by " \
          "`warehouse`.`wa_address3`, `warehouse`.`wa_address2`, `warehouse`.`wa_address1`, " \
          "`warehouse`.`warehouse_name`, `product_class`.`product_family` order by ISNULL(`c0`) ASC, `c0` " \
          "ASC, ISNULL(`c1`) ASC, `c1` ASC, ISNULL(`c2`) ASC, `c2` ASC, ISNULL(`c3`) ASC, `c3` ASC, " \
          "ISNULL(`c4`) ASC, `c4` ASC")
    end
  end

  # Java: NonEmptyTest#testMultiLevelMemberConstraintMixedNullNonNullParent
  it "multi level member constraint mixed null non null parent" do
    with_properties(GenerateFormattedSql: true) do
      catalog = catalog_with(
        dimension: <<~XML,
          <Dimension name="Warehouse2">
            <Hierarchy hasAll="true" primaryKey="warehouse_id">
              <Table name="warehouse"/>
              <Level name="fax" column="warehouse_fax" uniqueMembers="true"/>
              <Level name="address1" column="wa_address1" uniqueMembers="false"/>
              <Level name="name" column="warehouse_name" uniqueMembers="false"/>
            </Hierarchy>
          </Dimension>
        XML
        cube: <<~XML
          <Cube name="Warehouse2">
            <Table name="inventory_fact_1997"/>
            <DimensionUsage name="Product" source="Product" foreignKey="product_id"/>
            <DimensionUsage name="Warehouse2" source="Warehouse2" foreignKey="warehouse_id"/>
            <Measure name="Warehouse Cost" column="warehouse_cost" aggregator="sum"/>
            <Measure name="Warehouse Sales" column="warehouse_sales" aggregator="sum"/>
          </Cube>
        XML
      )
      assert_query_sql(
        "with\n" \
        "set [Filtered Warehouse Set] as " \
        "{[Warehouse2].[#null].[234 West Covina Pkwy].[Freeman And Co]," \
        " [Warehouse2].[971-555-6213].[3377 Coachman Place].[Jones International]} " \
        "set [NECJ] as NonEmptyCrossJoin([Filtered Warehouse Set], {[Product].[Product Family].Food}) " \
        "select [NECJ] on columns from [Warehouse2]",
        catalog: catalog,
        fragments: ["warehouse.warehouse_fax is null", "'jones international'", "'3377 coachman place'", "'971-555-6213'",
          "'freeman and co'", "'234 west covina pkwy'", "(product_class.product_family = 'food')"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        mysql:
          "select `warehouse`.`warehouse_fax` as `c0`, `warehouse`.`wa_address1` as `c1`, " \
          "`warehouse`.`warehouse_name` as `c2`, `product_class`.`product_family` as `c3` from " \
          "`inventory_fact_1997` as `inventory_fact_1997`, `warehouse` as `warehouse`, `product` as " \
          "`product`, `product_class` as `product_class` where `inventory_fact_1997`.`warehouse_id` = " \
          "`warehouse`.`warehouse_id` and ((`warehouse`.`warehouse_name`, `warehouse`.`wa_address1`, " \
          "`warehouse`.`warehouse_fax`) in (('Jones International', '3377 Coachman Place', " \
          "'971-555-6213')) or (( `warehouse`.`warehouse_fax` IS NULL ) and (`warehouse`.`warehouse_name`, " \
          "`warehouse`.`wa_address1`) in (('Freeman And Co', '234 West Covina Pkwy')))) and " \
          "`product`.`product_class_id` = `product_class`.`product_class_id` and " \
          "`inventory_fact_1997`.`product_id` = `product`.`product_id` and " \
          "(`product_class`.`product_family` = 'Food') group by `warehouse`.`warehouse_fax`, " \
          "`warehouse`.`wa_address1`, `warehouse`.`warehouse_name`, `product_class`.`product_family` order " \
          "by ISNULL(`c0`) ASC, `c0` ASC, ISNULL(`c1`) ASC, `c1` ASC, ISNULL(`c2`) ASC, `c2` ASC, " \
          "ISNULL(`c3`) ASC, `c3` ASC")
    end
  end

  # Java: NonEmptyTest#testMultiLevelMemberConstraintWithMixedNullNonNullChild
  it "multi level member constraint with mixed null non null child" do
    catalog = catalog_with(
      dimension: <<~XML,
        <Dimension name="Warehouse2">
          <Hierarchy hasAll="true" primaryKey="warehouse_id">
            <Table name="warehouse"/>
            <Level name="address3" column="wa_address3" uniqueMembers="true"/>
            <Level name="address2" column="wa_address2" uniqueMembers="false"/>
            <Level name="fax" column="warehouse_fax" uniqueMembers="false"/>
          </Hierarchy>
        </Dimension>
      XML
      cube: <<~XML
        <Cube name="Warehouse2">
          <Table name="inventory_fact_1997"/>
          <DimensionUsage name="Product" source="Product" foreignKey="product_id"/>
          <DimensionUsage name="Warehouse2" source="Warehouse2" foreignKey="warehouse_id"/>
          <Measure name="Warehouse Cost" column="warehouse_cost" aggregator="sum"/>
          <Measure name="Warehouse Sales" column="warehouse_sales" aggregator="sum"/>
        </Cube>
      XML
    )
    assert_query_sql(
      "with\n" \
        "set [Filtered Warehouse Set] as " \
        "{[Warehouse2].[#null].[#null].[#null]," \
        " [Warehouse2].[#null].[#null].[971-555-6213]} " \
        "set [NECJ] as NonEmptyCrossJoin([Filtered Warehouse Set], {[Product].[Product Family].Food}) " \
        "select [NECJ] on columns from [Warehouse2]",
      catalog: catalog,
      fragments: ["warehouse.warehouse_fax = '971-555-6213'", "warehouse.warehouse_fax is null", "warehouse.wa_address2 is null",
          "warehouse.wa_address3 is null", "(product_class.product_family = 'food')"],
      # The Java pattern has the upstream order of the FROM tables and WHERE
      # conditions. This fork adds the fact table and the constraints first
      # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
      mysql:
        "select `warehouse`.`wa_address3` as `c0`, `warehouse`.`wa_address2` as `c1`, " \
        "`warehouse`.`warehouse_fax` as `c2`, `product_class`.`product_family` as `c3` from " \
        "`inventory_fact_1997` as `inventory_fact_1997`, `warehouse` as `warehouse`, `product` as " \
        "`product`, `product_class` as `product_class` where `inventory_fact_1997`.`warehouse_id` = " \
        "`warehouse`.`warehouse_id` and ((`warehouse`.`warehouse_fax` = '971-555-6213' or " \
        "`warehouse`.`warehouse_fax` is null) and `warehouse`.`wa_address2` is null and " \
        "`warehouse`.`wa_address3` is null) and `product`.`product_class_id` = " \
        "`product_class`.`product_class_id` and `inventory_fact_1997`.`product_id` = " \
        "`product`.`product_id` and (`product_class`.`product_family` = 'Food') group by " \
        "`warehouse`.`wa_address3`, `warehouse`.`wa_address2`, `warehouse`.`warehouse_fax`, " \
        "`product_class`.`product_family` order by ISNULL(`c0`) ASC, `c0` ASC, ISNULL(`c1`) ASC, `c1` " \
        "ASC, ISNULL(`c2`) ASC, `c2` ASC, ISNULL(`c3`) ASC, `c3` ASC")
  end

  # Java: NonEmptyTest#testNativeCrossjoinWillConstrainUsingArgsFromAllAxes
  it "native crossjoin will constrain using args from all axes" do
    with_properties(GenerateFormattedSql: true) do
      assert_query_sql(
        "select " \
        "non empty Crossjoin({[Gender].[Gender].[F]},{[Measures].[Unit Sales]}) on 0," \
        "non empty Crossjoin({[Time].[1997]},{[Promotions].[All Promotions].[Bag Stuffers],[Promotions].[All " \
        "Promotions].[Best Savings]}) on 1" \
        " from [Warehouse and Sales]",
        fragments: ["select time_by_day.the_year as c0, promotion.promotion_name as c1",
                    "(customer.gender = 'f')", "(time_by_day.the_year = 1997)",
                    "(promotion.promotion_name in ('bag stuffers', 'best savings'))"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"time_by_day\".\"the_year\" as \"c0\", \"promotion\".\"promotion_name\" as \"c1\" from " \
          "\"sales_fact_1997\" \"sales_fact_1997\", \"customer\" \"customer\", \"time_by_day\" \"time_by_day\", " \
          "\"promotion\" \"promotion\" where \"sales_fact_1997\".\"customer_id\" = \"customer\".\"customer_id\" and " \
          "(\"customer\".\"gender\" = 'F') and \"sales_fact_1997\".\"time_id\" = \"time_by_day\".\"time_id\" and " \
          "(\"time_by_day\".\"the_year\" = 1997) and \"sales_fact_1997\".\"promotion_id\" = " \
          "\"promotion\".\"promotion_id\" and (\"promotion\".\"promotion_name\" in ('Bag Stuffers', 'Best " \
          "Savings')) group by \"time_by_day\".\"the_year\", \"promotion\".\"promotion_name\" order by " \
          "\"time_by_day\".\"the_year\" ASC NULLS LAST, \"promotion\".\"promotion_name\" ASC NULLS LAST")
    end
  end

  # Java: NonEmptyTest#testLevelMembersWillConstrainUsingArgsFromAllAxes
  it "level members will constrain using args from all axes" do
    with_properties(GenerateFormattedSql: true) do
      assert_query_sql(
        "select " \
        "non empty Crossjoin({[Gender].[Gender].[F]},{[Measures].[Unit Sales]}) on 0," \
        "non empty [Promotions].[Promotions].members on 1" \
        " from [Warehouse and Sales]",
        fragments: ["select promotion.promotion_name as c0", "(customer.gender = 'f')",
                    "group by promotion.promotion_name"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"promotion\".\"promotion_name\" as \"c0\" from \"sales_fact_1997\" \"sales_fact_1997\", " \
          "\"customer\" \"customer\", \"promotion\" \"promotion\" where \"sales_fact_1997\".\"customer_id\" = " \
          "\"customer\".\"customer_id\" and (\"customer\".\"gender\" = 'F') and \"sales_fact_1997\".\"promotion_id\" = " \
          "\"promotion\".\"promotion_id\" group by \"promotion\".\"promotion_name\" order by " \
          "\"promotion\".\"promotion_name\" ASC NULLS LAST")
    end
  end

  # Java: NonEmptyTest#testNativeCrossjoinWillExpandFirstLastChild
  it "native crossjoin will expand first last child" do
    with_properties(GenerateFormattedSql: true) do
      assert_query_sql(
        "select " \
        "non empty Crossjoin({[Gender].firstChild,[Gender].lastChild},{[Measures].[Unit Sales]}) on 0," \
        "non empty Crossjoin({[Time].[1997]},{[Promotions].[All Promotions].[Bag Stuffers],[Promotions].[All " \
        "Promotions].[Best Savings]}) on 1" \
        " from [Warehouse and Sales]",
        fragments: ["select time_by_day.the_year as c0, promotion.promotion_name as c1",
                    "(customer.gender in ('f', 'm'))", "(time_by_day.the_year = 1997)",
                    "(promotion.promotion_name in ('bag stuffers', 'best savings'))"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"time_by_day\".\"the_year\" as \"c0\", \"promotion\".\"promotion_name\" as \"c1\" from " \
          "\"sales_fact_1997\" \"sales_fact_1997\", \"customer\" \"customer\", \"time_by_day\" \"time_by_day\", " \
          "\"promotion\" \"promotion\" where \"sales_fact_1997\".\"customer_id\" = \"customer\".\"customer_id\" and " \
          "(\"customer\".\"gender\" in ('F', 'M')) and \"sales_fact_1997\".\"time_id\" = \"time_by_day\".\"time_id\" " \
          "and (\"time_by_day\".\"the_year\" = 1997) and \"sales_fact_1997\".\"promotion_id\" = " \
          "\"promotion\".\"promotion_id\" and (\"promotion\".\"promotion_name\" in ('Bag Stuffers', 'Best " \
          "Savings')) group by \"time_by_day\".\"the_year\", \"promotion\".\"promotion_name\" order by " \
          "\"time_by_day\".\"the_year\" ASC NULLS LAST, \"promotion\".\"promotion_name\" ASC NULLS LAST")
    end
  end

  # Java: NonEmptyTest#testNativeCrossjoinWillExpandLagInNamedSet
  it "native crossjoin will expand lag in named set" do
    with_properties(GenerateFormattedSql: true) do
      assert_query_sql(
        "with set [blah] as '{[Gender].lastChild.lag(1),[Gender].[M]}' " \
        "select " \
        "non empty Crossjoin([blah],{[Measures].[Unit Sales]}) on 0," \
        "non empty Crossjoin({[Time].[1997]},{[Promotions].[All Promotions].[Bag Stuffers],[Promotions].[All " \
        "Promotions].[Best Savings]}) on 1" \
        " from [Warehouse and Sales]",
        fragments: ["select time_by_day.the_year as c0, promotion.promotion_name as c1",
                    "(customer.gender in ('f', 'm'))", "(time_by_day.the_year = 1997)",
                    "(promotion.promotion_name in ('bag stuffers', 'best savings'))"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"time_by_day\".\"the_year\" as \"c0\", \"promotion\".\"promotion_name\" as \"c1\" from " \
          "\"sales_fact_1997\" \"sales_fact_1997\", \"customer\" \"customer\", \"time_by_day\" \"time_by_day\", " \
          "\"promotion\" \"promotion\" where \"sales_fact_1997\".\"customer_id\" = \"customer\".\"customer_id\" and " \
          "(\"customer\".\"gender\" in ('F', 'M')) and \"sales_fact_1997\".\"time_id\" = \"time_by_day\".\"time_id\" " \
          "and (\"time_by_day\".\"the_year\" = 1997) and \"sales_fact_1997\".\"promotion_id\" = " \
          "\"promotion\".\"promotion_id\" and (\"promotion\".\"promotion_name\" in ('Bag Stuffers', 'Best " \
          "Savings')) group by \"time_by_day\".\"the_year\", \"promotion\".\"promotion_name\" order by " \
          "\"time_by_day\".\"the_year\" ASC NULLS LAST, \"promotion\".\"promotion_name\" ASC NULLS LAST")
    end
  end

  # Java: NonEmptyTest#testConstrainedMeasureGetsOptimized
  it "constrained measure gets optimized" do
    assert_query_sql(
      "with member [Measures].[unit sales Male] as '([Measures].[Unit Sales],[Gender].[Gender].[M])' " \
      "member [Measures].[unit sales Female] as '([Measures].[Unit Sales],[Gender].[Gender].[F])' " \
      "member [Measures].[store sales Female] as '([Measures].[Store Sales],[Gender].[Gender].[F])' " \
      "member [Measures].[literal one] as '1' " \
      "select " \
      "non empty {{[Measures].[unit sales Male]}, {([Measures].[literal one])}, " \
      "[Measures].[unit sales Female], [Measures].[store sales Female]} on 0, " \
      "non empty [Customers].[name].members on 1 " \
      "from Sales",
      fragments: ["select customer.country as c0", "(customer.gender in ('m', 'f'))"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"customer\".\"country\" as \"c0\", \"customer\".\"state_province\" as \"c1\", \"customer\".\"city\" as " \
          "\"c2\", \"customer\".\"customer_id\" as \"c3\", \"fname\" || ' ' || \"lname\" as \"c4\", \"fname\" || ' ' || " \
          "\"lname\" as \"c5\", \"customer\".\"gender\" as \"c6\", \"customer\".\"marital_status\" as \"c7\", " \
          "\"customer\".\"education\" as \"c8\", \"customer\".\"yearly_income\" as \"c9\" from \"sales_fact_1997\" " \
          "\"sales_fact_1997\", \"customer\" \"customer\" where \"sales_fact_1997\".\"customer_id\" = " \
          "\"customer\".\"customer_id\" and (\"customer\".\"gender\" in ('M', 'F')) group by \"customer\".\"country\", " \
          "\"customer\".\"state_province\", \"customer\".\"city\", \"customer\".\"customer_id\", \"fname\" || ' ' || " \
          "\"lname\", \"customer\".\"gender\", \"customer\".\"marital_status\", \"customer\".\"education\", " \
          "\"customer\".\"yearly_income\" order by \"customer\".\"country\" ASC NULLS LAST, " \
          "\"customer\".\"state_province\" ASC NULLS LAST, \"customer\".\"city\" ASC NULLS LAST, \"fname\" || ' ' || " \
          "\"lname\" ASC NULLS LAST")
  end

  # Java: NonEmptyTest#testNestedMeasureConstraintsGetOptimized
  it "nested measure constraints get optimized" do
    assert_query_sql(
      "with member [Measures].[unit sales Male] as '([Measures].[Unit Sales],[Gender].[Gender].[M])' " \
      "member [Measures].[unit sales Male Married] as '([Measures].[unit sales Male],[Marital Status].[Marital " \
      "Status].[M])' " \
      "select " \
      "non empty {[Measures].[unit sales Male Married]} on 0, " \
      "non empty [Customers].[name].members on 1 " \
      "from Sales",
      fragments: ["select customer.country as c0", "(customer.gender = 'm')", "(customer.marital_status = 'm')"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"customer\".\"country\" as \"c0\", \"customer\".\"state_province\" as \"c1\", \"customer\".\"city\" as " \
          "\"c2\", \"customer\".\"customer_id\" as \"c3\", \"fname\" || ' ' || \"lname\" as \"c4\", \"fname\" || ' ' || " \
          "\"lname\" as \"c5\", \"customer\".\"gender\" as \"c6\", \"customer\".\"marital_status\" as \"c7\", " \
          "\"customer\".\"education\" as \"c8\", \"customer\".\"yearly_income\" as \"c9\" from \"sales_fact_1997\" " \
          "\"sales_fact_1997\", \"customer\" \"customer\" where \"sales_fact_1997\".\"customer_id\" = " \
          "\"customer\".\"customer_id\" and (\"customer\".\"gender\" = 'M') and (\"customer\".\"marital_status\" = " \
          "'M') group by \"customer\".\"country\", \"customer\".\"state_province\", \"customer\".\"city\", " \
          "\"customer\".\"customer_id\", \"fname\" || ' ' || \"lname\", \"customer\".\"gender\", " \
          "\"customer\".\"marital_status\", \"customer\".\"education\", \"customer\".\"yearly_income\" order by " \
          "\"customer\".\"country\" ASC NULLS LAST, \"customer\".\"state_province\" ASC NULLS LAST, " \
          "\"customer\".\"city\" ASC NULLS LAST, \"fname\" || ' ' || \"lname\" ASC NULLS LAST")
  end

  # Java: NonEmptyTest#testNonUniformNestedMeasureConstraintsGetOptimized
  it "non uniform nested measure constraints get optimized" do
    assert_query_sql(
      "with member [Measures].[unit sales Male] as '([Measures].[Unit Sales],[Gender].[Gender].[M])' " \
      "member [Measures].[unit sales Female] as '([Measures].[Unit Sales],[Gender].[Gender].[F])' " \
      "member [Measures].[unit sales Male Married] as '([Measures].[unit sales Male],[Marital Status].[Marital " \
      "Status].[M])' " \
      "select " \
      "non empty {[Measures].[unit sales Male Married],[Measures].[unit sales Female]} on 0, " \
      "non empty [Customers].[name].members on 1 " \
      "from Sales",
      fragments: ["select customer.country as c0", "(customer.gender in ('m', 'f'))"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle:
          "select \"customer\".\"country\" as \"c0\", \"customer\".\"state_province\" as \"c1\", \"customer\".\"city\" as " \
          "\"c2\", \"customer\".\"customer_id\" as \"c3\", \"fname\" || ' ' || \"lname\" as \"c4\", \"fname\" || ' ' || " \
          "\"lname\" as \"c5\", \"customer\".\"gender\" as \"c6\", \"customer\".\"marital_status\" as \"c7\", " \
          "\"customer\".\"education\" as \"c8\", \"customer\".\"yearly_income\" as \"c9\" from \"sales_fact_1997\" " \
          "\"sales_fact_1997\", \"customer\" \"customer\" where \"sales_fact_1997\".\"customer_id\" = " \
          "\"customer\".\"customer_id\" and (\"customer\".\"gender\" in ('M', 'F')) group by \"customer\".\"country\", " \
          "\"customer\".\"state_province\", \"customer\".\"city\", \"customer\".\"customer_id\", \"fname\" || ' ' || " \
          "\"lname\", \"customer\".\"gender\", \"customer\".\"marital_status\", \"customer\".\"education\", " \
          "\"customer\".\"yearly_income\" order by \"customer\".\"country\" ASC NULLS LAST, " \
          "\"customer\".\"state_province\" ASC NULLS LAST, \"customer\".\"city\" ASC NULLS LAST, \"fname\" || ' ' || " \
          "\"lname\" ASC NULLS LAST")
  end

  # Java: NonEmptyTest#testNonUniformConstraintsAreNotUsedForOptimization
  it "non uniform constraints are not used for optimization" do
    assert_query_sql(
      "with member [Measures].[unit sales Male] as '([Measures].[Unit Sales],[Gender].[Gender].[M])' " \
      "member [Measures].[unit sales Married] as '([Measures].[Unit Sales],[Marital Status].[Marital Status].[M])' " \
      "select " \
      "non empty {[Measures].[unit sales Male], [Measures].[unit sales Married]} on 0, " \
      "non empty [Customers].[name].members on 1 " \
      "from Sales",
      fragments: ["select customer.country as c0", "(customer.gender = 'm')"],
      negative: true)
  end

  # Java: NonEmptyTest#testMondrian1133
  it "mondrian 1133" do
    with_properties(UseAggregates: false, ReadAggregates: false, GenerateFormattedSql: true) do
      check_mondrian_1133(
        fact_table: "sales_fact_1997", year_column: "time_by_day.the_year",
        mysql_fact_join:
          "select `store`.`store_country` as `c0`, `store`.`store_state` as `c1` " \
          "from `store` as `store`, `sales_fact_1997` as `sales_fact_1997`, `time_by_day` as `time_by_day` " \
          "where `sales_fact_1997`.`store_id` = `store`.`store_id` " \
          "and `sales_fact_1997`.`time_id` = `time_by_day`.`time_id` " \
          "and `time_by_day`.`the_year` = 1997 " \
          "group by `store`.`store_country`, `store`.`store_state` " \
          "having c1 IS NOT NULL AND UPPER(c1) REGEXP '.*CA.*' " \
          "order by ISNULL(`c0`) ASC, `c0` ASC, ISNULL(`c1`) ASC, `c1` ASC",
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle_fact_join:
          "select \"store\".\"store_country\" as \"c0\", \"store\".\"store_state\" as \"c1\" from \"sales_fact_1997\" " \
          "\"sales_fact_1997\", \"time_by_day\" \"time_by_day\", \"store\" \"store\" where " \
          "\"sales_fact_1997\".\"time_id\" = \"time_by_day\".\"time_id\" and \"time_by_day\".\"the_year\" = 1997 and " \
          "\"sales_fact_1997\".\"store_id\" = \"store\".\"store_id\" group by \"store\".\"store_country\", " \
          "\"store\".\"store_state\" having \"store\".\"store_state\" IS NOT NULL AND " \
          "REGEXP_LIKE(\"store\".\"store_state\", '.*CA.*', 'i') order by \"store\".\"store_country\" ASC NULLS " \
          "LAST, \"store\".\"store_state\" ASC NULLS LAST")
    end
  end

  # Java: NonEmptyTest#testMondrian1133WithAggs
  it "mondrian 1133 with aggs" do
    with_properties(UseAggregates: true, ReadAggregates: true, GenerateFormattedSql: true) do
      check_mondrian_1133(
        fact_table: "agg_c_14_sales_fact_1997", year_column: "agg_c_14_sales_fact_1997.the_year",
        mysql_fact_join:
          "select `store`.`store_country` as `c0`, `store`.`store_state` as `c1` " \
          "from `store` as `store`, `agg_c_14_sales_fact_1997` as `agg_c_14_sales_fact_1997` " \
          "where `agg_c_14_sales_fact_1997`.`store_id` = `store`.`store_id` " \
          "and `agg_c_14_sales_fact_1997`.`the_year` = 1997 " \
          "group by `store`.`store_country`, `store`.`store_state` " \
          "having c1 IS NOT NULL AND UPPER(c1) REGEXP '.*CA.*' " \
          "order by ISNULL(`c0`) ASC, `c0` ASC, ISNULL(`c1`) ASC, `c1` ASC",
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        oracle_fact_join:
          "select \"store\".\"store_country\" as \"c0\", \"store\".\"store_state\" as \"c1\" from " \
          "\"agg_c_14_sales_fact_1997\" \"agg_c_14_sales_fact_1997\", \"store\" \"store\" where " \
          "\"agg_c_14_sales_fact_1997\".\"the_year\" = 1997 and \"agg_c_14_sales_fact_1997\".\"store_id\" = " \
          "\"store\".\"store_id\" group by \"store\".\"store_country\", \"store\".\"store_state\" having " \
          "\"store\".\"store_state\" IS NOT NULL AND REGEXP_LIKE(\"store\".\"store_state\", '.*CA.*', 'i') order " \
          "by \"store\".\"store_country\" ASC NULLS LAST, \"store\".\"store_state\" ASC NULLS LAST")
    end
  end

  # Java: NonEmptyTest#testNonEmptyAggregateSlicerIsNative
  it "non empty aggregate slicer is native" do
    with_properties(GenerateFormattedSql: true) do
      assert_query_sql(
        "select NON EMPTY\n" \
        " Crossjoin([Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Portsmouth]\n" \
        " , [Customers].[USA].[WA].[Puyallup].Children) ON COLUMNS\n" \
        "from [Sales]\n" \
        "where ([Time].[1997].[Q1].[2] : [Time].[1997].[Q2].[5])",
        fragments: ["sum(sales_fact_1997.unit_sales) as m0", "time_by_day.the_year = 1997",
                    "time_by_day.quarter in ('q1', 'q2')", "time_by_day.month_of_year in (2, 3, 4, 5)",
                    "product.brand_name = 'portsmouth'", "customer.customer_id = 5219"],
        # The Java pattern has the upstream order of the FROM tables and WHERE
        # conditions. This fork adds the fact table and the constraints first
        # (docs/topics/fork-changes.md, sections 1.3 and 1.4).
        mysql:
          "select `time_by_day`.`the_year` as `c0`, `time_by_day`.`quarter` as `c1`, " \
          "`time_by_day`.`month_of_year` as `c2`, `product_class`.`product_family` as `c3`, " \
          "`product_class`.`product_department` as `c4`, `product_class`.`product_category` as `c5`, " \
          "`product_class`.`product_subcategory` as `c6`, `product`.`brand_name` as `c7`, " \
          "`customer`.`customer_id` as `c8`, sum(`sales_fact_1997`.`unit_sales`) as `m0` from " \
          "`sales_fact_1997` as `sales_fact_1997`, `time_by_day` as `time_by_day`, `product` as `product`, " \
          "`product_class` as `product_class`, `customer` as `customer` where `sales_fact_1997`.`time_id` " \
          "= `time_by_day`.`time_id` and `time_by_day`.`the_year` = 1997 and `time_by_day`.`quarter` in " \
          "('Q1', 'Q2') and `time_by_day`.`month_of_year` in (2, 3, 4, 5) and " \
          "`sales_fact_1997`.`product_id` = `product`.`product_id` and `product`.`product_class_id` = " \
          "`product_class`.`product_class_id` and `product_class`.`product_family` = 'Drink' and " \
          "`product_class`.`product_department` = 'Alcoholic Beverages' and " \
          "`product_class`.`product_category` = 'Beer and Wine' and `product_class`.`product_subcategory` " \
          "= 'Beer' and `product`.`brand_name` = 'Portsmouth' and `sales_fact_1997`.`customer_id` = " \
          "`customer`.`customer_id` and `customer`.`customer_id` = 5219 group by `time_by_day`.`the_year`, " \
          "`time_by_day`.`quarter`, `time_by_day`.`month_of_year`, `product_class`.`product_family`, " \
          "`product_class`.`product_department`, `product_class`.`product_category`, " \
          "`product_class`.`product_subcategory`, `product`.`brand_name`, `customer`.`customer_id`")

      check_native(
        20, 1,
        "select NON EMPTY\n" \
        " Crossjoin([Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Portsmouth]\n" \
        " , [Customers].[USA].[WA].[Puyallup].Children) ON COLUMNS\n" \
        "from [Sales]\n" \
        "where ([Time].[1997].[Q1].[2] : [Time].[1997].[Q2].[5])",
        "Axis #0:\n" \
        "{[Time].[1997].[Q1].[2]}\n" \
        "{[Time].[1997].[Q1].[3]}\n" \
        "{[Time].[1997].[Q2].[4]}\n" \
        "{[Time].[1997].[Q2].[5]}\n" \
        "Axis #1:\n" \
        "{[Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Portsmouth], [Customers].[USA].[WA]" \
        ".[Puyallup].[Diane Biondo]}\n" \
        "Row #0: 2\n")
    end
  end

  # Java: NonEmptyTest#testFilterChildlessSnowflakeMembers
  it "filter childless snowflake members" do
    with_properties(FilterChildlessSnowflakeMembers: false) do
      # The product families come from product_class alone, without a join to product.
      assert_query_sql(
        "select [Product].[Product Family].Members on 0\n" \
        "from [Sales]",
        fragments: ["select product_class.product_family as c0", "group by product_class.product_family"],
        absent: ["product.product_class_id", "sales_fact_1997"],
        mysql:
          "select `product_class`.`product_family` as `c0` " \
          "from `product_class` as `product_class` " \
          "group by `product_class`.`product_family` " \
          "order by ISNULL(`c0`) ASC, `c0` ASC")

      with_fresh_connection do |olap|
        # Note that returns an extra member, [Product].[Drink].[Baking Goods]
        assert_query_returns olap,
          "select [Product].[Drink].Children on 0\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n" \
          "{[Product].[Drink].[Alcoholic Beverages]}\n" \
          "{[Product].[Drink].[Baking Goods]}\n" \
          "{[Product].[Drink].[Beverages]}\n" \
          "{[Product].[Drink].[Dairy]}\n" \
          "Row #0: 6,838\n" \
          "Row #0: \n" \
          "Row #0: 13,573\n" \
          "Row #0: 4,186\n"

        # [Product].[Drink].[Baking Goods] has one child, but no fact data
        assert_query_returns olap,
          "select [Product].[Drink].[Baking Goods].Children on 0\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n" \
          "{[Product].[Drink].[Baking Goods].[Dry Goods]}\n" \
          "Row #0: \n"

        # NON EMPTY filters out that child
        assert_query_returns olap,
          "select non empty [Product].[Drink].[Baking Goods].Children on 0\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n"

        # [Product].[Drink].[Baking Goods].[Dry Goods] has one child, but no fact data
        assert_query_returns olap,
          "select [Product].[Drink].[Baking Goods].[Dry Goods].Children on 0\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n" \
          "{[Product].[Drink].[Baking Goods].[Dry Goods].[Coffee]}\n" \
          "Row #0: \n"

        # NON EMPTY filters out that child
        assert_query_returns olap,
          "select non empty [Product].[Drink].[Baking Goods].[Dry Goods].Children on 0\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n"

        # [Coffee] has no children
        assert_query_returns olap,
          "select [Product].[Drink].[Baking Goods].[Dry Goods].[Coffee].Children on 0\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n"

        assert_query_returns olap,
          "select [Measures].[Unit Sales] on 0,\n" \
          " [Product].[Product Family].Members on 1\n" \
          "from [Sales]",
          "Axis #0:\n" \
          "{}\n" \
          "Axis #1:\n" \
          "{[Measures].[Unit Sales]}\n" \
          "Axis #2:\n" \
          "{[Product].[Drink]}\n" \
          "{[Product].[Food]}\n" \
          "{[Product].[Non-Consumable]}\n" \
          "Row #0: 24,597\n" \
          "Row #1: 191,940\n" \
          "Row #2: 50,236\n"
      end
    end
  end

  # Java: NonEmptyTest#testCalculatedDefaultMeasureOnVirtualCubeNoThrowException
  it "calculated default measure on virtual cube no throw exception" do
    custom_schema = <<~XML
      <Schema name="FoodMart">
        <Dimension name="Store">
          <Hierarchy hasAll="true" primaryKey="store_id">
            <Table name="store" />
            <Level name="Store Country" column="store_country" uniqueMembers="true" />
            <Level name="Store State" column="store_state" uniqueMembers="true" />
            <Level name="Store City" column="store_city" uniqueMembers="false" />
            <Level name="Store Name" column="store_name" uniqueMembers="true">
              <Property name="Store Type" column="store_type" />
              <Property name="Store Manager" column="store_manager" />
              <Property name="Store Sqft" column="store_sqft" type="Numeric" />
              <Property name="Grocery Sqft" column="grocery_sqft" type="Numeric" />
              <Property name="Frozen Sqft" column="frozen_sqft" type="Numeric" />
              <Property name="Meat Sqft" column="meat_sqft" type="Numeric" />
              <Property name="Has coffee bar" column="coffee_bar" type="Boolean" />
              <Property name="Street address" column="store_street_address" type="String" />
            </Level>
          </Hierarchy>
        </Dimension>
        <Cube name="Sales" defaultMeasure="Unit Sales">
          <Table name="sales_fact_1997" />
          <DimensionUsage name="Store" source="Store" foreignKey="store_id" />
          <Measure name="Unit Sales" column="unit_sales" aggregator="sum" formatString="Standard" />
          <CalculatedMember name="dummyMeasure" dimension="Measures">
            <Formula>1</Formula>
          </CalculatedMember>
        </Cube>
        <VirtualCube defaultMeasure="dummyMeasure" name="virtual">
          <VirtualCubeDimension name="Store" />
          <VirtualCubeMeasure cubeName="Sales" name="[Measures].[Unit Sales]" />
          <VirtualCubeMeasure name="[Measures].[dummyMeasure]" cubeName="Sales" />
        </VirtualCube>
      </Schema>
    XML
    with_fresh_connection(CONNECTION_PARAMS.except(:catalog).merge(catalog_content: custom_schema)) do |olap|
      assert_query_returns olap,
        "select " \
        " [Measures].[Unit Sales] on COLUMNS, " \
        " NON EMPTY {[Store].[Store State].Members} ON ROWS " \
        " from [virtual] ",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Measures].[Unit Sales]}\n" \
        "Axis #2:\n" \
        "{[Store].[USA].[CA]}\n" \
        "{[Store].[USA].[OR]}\n" \
        "{[Store].[USA].[WA]}\n" \
        "Row #0: 74,748\n" \
        "Row #1: 67,659\n" \
        "Row #2: 124,366\n"
    end
  end

  # Java: NonEmptyTest#testCalcMeasureInVirtualCubeWithoutBaseComponents
  it "calc measure in virtual cube without base components" do
    custom_schema = <<~XML
      <Schema name="FoodMart">
        <Dimension name="Store">
          <Hierarchy hasAll="true" primaryKey="store_id">
            <Table name="store" />
            <Level name="Store Country" column="store_country" uniqueMembers="true" />
            <Level name="Store State" column="store_state" uniqueMembers="true" />
          </Hierarchy>
        </Dimension>
        <Dimension name="Time" type="TimeDimension">
          <Hierarchy hasAll="false" primaryKey="time_id">
            <Table name="time_by_day" />
            <Level name="Year" column="the_year" type="Numeric" uniqueMembers="true" levelType="TimeYears" />
            <Level name="Quarter" column="quarter" uniqueMembers="false" levelType="TimeQuarters" />
          </Hierarchy>
        </Dimension>
        <Cube name="Sales" defaultMeasure="Unit Sales">
          <Table name="sales_fact_1997" />
          <DimensionUsage name="Store" source="Store" foreignKey="store_id" />
          <DimensionUsage name="Time" source="Time" foreignKey="time_id" />
          <Measure name="Unit Sales" column="unit_sales" aggregator="sum" formatString="Standard" />
          <CalculatedMember name="dummyMeasure" dimension="Measures">
            <Formula>[Measures].[Unit Sales]</Formula>
          </CalculatedMember>
          <CalculatedMember name="dummyMeasure2" dimension="Measures">
            <Formula>[Measures].[dummyMeasure]</Formula>
          </CalculatedMember>
        </Cube>
        <VirtualCube defaultMeasure="dummyMeasure" name="virtual">
          <VirtualCubeDimension name="Store" />
          <VirtualCubeDimension name="Time" />
          <VirtualCubeMeasure name="[Measures].[dummyMeasure2]" cubeName="Sales" />
        </VirtualCube>
      </Schema>
    XML
    params = CONNECTION_PARAMS.merge(catalog_content: custom_schema)
    params.delete(:catalog)
    olap = Mondrian::OLAP::Connection.create(params)
    begin
      verify_same_native_and_not(
        "select " \
        " [Measures].[dummyMeasure2] on COLUMNS, " \
        " NON EMPTY CrossJoin([Store].[Store State].Members, Time.[Year].members) ON ROWS " \
        " from [virtual] ",
        "", olap: olap)
    ensure
      olap.close
    end
  end

  # Java: NonEmptyTest#testNativeCJWithRedundantSetBraces
  it "native CJ with redundant set braces" do
    check_native(
      0, 20,
      "select non empty {CrossJoin({[Store].[Store Name].members}, " \
      "                        {{#{NON_EMPTY_STORE_TYPE_LEVEL}.members}})}" \
      "                         on rows, " \
      "{[Measures].[Store Sqft]} on columns " \
      "from [Store]")
  end

  # Java: NonEmptyTest#testExpandAllNonNativeInputs
  it "expand all non native inputs" do
    with_properties(ExpandNonNative: true, EnableNativeCrossJoin: true) do
      check_native(
        0, 2,
        "select " \
        "NonEmptyCrossJoin([Gender].Children, [Store].Children) on columns " \
        "from [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Gender].[F], [Store].[USA]}\n" \
        "{[Gender].[M], [Store].[USA]}\n" \
        "Row #0: 131,558\n" \
        "Row #0: 135,215\n")
    end
  end

  # Java: NonEmptyTest#testExpandOneNonNativeInput
  it "expand one non native input" do
    with_properties(ExpandNonNative: true, EnableNativeCrossJoin: true) do
      check_native(
        0, 1,
        "With " \
        "Set [*Filtered_Set] as Filter([Product].[Product Name].Members, [Product].CurrentMember IS [Product]" \
        ".[Product Name].[Fast Raisins]) " \
        "Set [*NECJ_Set] as NonEmptyCrossJoin([Store].[Store Country].Members, [*Filtered_Set]) " \
        "select [*NECJ_Set] on columns " \
        "From [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Store].[USA], [Product].[Food].[Snack Foods].[Snack Foods].[Dried Fruit].[Fast].[Fast Raisins]}\n" \
        "Row #0: 152\n")
    end
  end

  # Java: NonEmptyTest#testExpandNestedNonNativeInputs
  it "expand nested non native inputs" do
    with_properties(ExpandNonNative: true, EnableNativeCrossJoin: true) do
      check_native(
        0, 6,
        "select " \
        "NonEmptyCrossJoin(" \
        "  NonEmptyCrossJoin([Gender].Children, [Store].Children), " \
        "  [Product].Children) on columns " \
        "from [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Gender].[F], [Store].[USA], [Product].[Drink]}\n" \
        "{[Gender].[F], [Store].[USA], [Product].[Food]}\n" \
        "{[Gender].[F], [Store].[USA], [Product].[Non-Consumable]}\n" \
        "{[Gender].[M], [Store].[USA], [Product].[Drink]}\n" \
        "{[Gender].[M], [Store].[USA], [Product].[Food]}\n" \
        "{[Gender].[M], [Store].[USA], [Product].[Non-Consumable]}\n" \
        "Row #0: 12,202\n" \
        "Row #0: 94,814\n" \
        "Row #0: 24,542\n" \
        "Row #0: 12,395\n" \
        "Row #0: 97,126\n" \
        "Row #0: 25,694\n")
    end
  end

  # Java: NonEmptyTest#testExpandWithOneEmptyInput
  it "expand with one empty input" do
    with_properties(ExpandNonNative: true) do
      check_native(
        0, 0,
        "With " \
        "Set [*NATIVE_CJ_SET] as 'NonEmptyCrossJoin([*BASE_MEMBERS_Gender],[*BASE_MEMBERS_Product])' " \
        "Set [*BASE_MEMBERS_Measures] as '{[Measures].[*FORMATTED_MEASURE_0]}' " \
        "Set [*BASE_MEMBERS_Gender] as 'Filter([Gender].[Gender].Members,[Gender].CurrentMember.Name Matches " \
        "(\"abc\"))' " \
        "Set [*NATIVE_MEMBERS_Gender] as 'Generate([*NATIVE_CJ_SET], {[Gender].CurrentMember})' " \
        "Set [*BASE_MEMBERS_Product] as '[Product].[Product Name].Members' " \
        "Set [*NATIVE_MEMBERS_Product] as 'Generate([*NATIVE_CJ_SET], {[Product].CurrentMember})' " \
        "Member [Measures].[*FORMATTED_MEASURE_0] as '[Measures].[Unit Sales]', FORMAT_STRING = '#,##0', " \
        "SOLVE_ORDER=400 " \
        "Select " \
        "[*BASE_MEMBERS_Measures] on columns, " \
        "Non Empty Generate([*NATIVE_CJ_SET], {([Gender].CurrentMember,[Product].CurrentMember)}) on rows " \
        "From [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Measures].[*FORMATTED_MEASURE_0]}\n" \
        "Axis #2:\n")
    end
  end

  # Java: NonEmptyTest#testNotNativeVirtualCubeCrossJoin1
  it "not native virtual cube cross join 1" do
    # The query does not use an explicit NonEmptyCrossJoin, so no alert is
    # raised, although native evaluation is not supported (AllMembers).
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      check_not_native(
        3,
        "select " \
        "{[Measures].AllMembers} on columns, " \
        "non empty crossjoin([Product].[All Products].children, " \
        "[Store].[All Stores].children) on rows " \
        "from [Warehouse and Sales]")
    end
  end

  # Java: NonEmptyTest#testNotNativeVirtualCubeCrossJoin2
  it "not native virtual cube cross join 2" do
    check_not_native(
      3,
      "select " \
      "{[Measures].[Sales Count] : [Measures].[Unit Sales]} on columns, " \
      "non empty crossjoin([Product].[All Products].children, " \
      "[Store].[All Stores].children) on rows " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testNotNativeVirtualCubeCrossJoinCalculatedMember
  # The Java test expects no native evaluation, because [Measures].CurrentMember
  # has no stored measure, so upstream finds no base cube in the virtual cube.
  # This fork uses the default measure of the cube in that case
  # (SqlContextConstraint#findVirtualCubeBaseCubes), so the cross join is native.
  it "native virtual cube cross join calculated member without stored measure" do
    check_native(
      0, 3,
      "WITH MEMBER [Measures].[CurrMember] as " \
      "'[Measures].CurrentMember' " \
      "select " \
      "{[Measures].[CurrMember]} on columns, " \
      "non empty crossjoin([Product].[All Products].children, " \
      "[Store].[All Stores].children) on rows " \
      "from [Warehouse and Sales]",
      <<~RESULT)
        Axis #0:
        {}
        Axis #1:
        {[Measures].[CurrMember]}
        Axis #2:
        {[Product].[Drink], [Store].[USA]}
        {[Product].[Food], [Store].[USA]}
        {[Product].[Non-Consumable], [Store].[USA]}
        Row #0: 48,836
        Row #1: 409,036
        Row #2: 107,366
      RESULT
  end

  # Java: NonEmptyTest#testCmInTopCount
  it "calc member in top count" do
    check_not_native(
      1,
      "with member [Time].[Time].[Jan] as  " \
      "'Aggregate({[Time].[1998].[Q1].[1], [Time].[1997].[Q1].[1]})'  " \
      "select NON EMPTY {[Measures].[Unit Sales]} ON columns,  " \
      "NON EMPTY TopCount({[Time].[Jan]}, 2) ON rows from [Sales] ")
  end

  # Java: NonEmptyTest#testCmInSlicer
  it "calc member in slicer" do
    check_not_native(
      3,
      "with member [Time].[Time].[Jan] as  " \
      "'Aggregate({[Time].[1998].[Q1].[1], [Time].[1997].[Q1].[1]})'  " \
      "select NON EMPTY {[Measures].[Unit Sales]} ON columns,  " \
      "NON EMPTY [Product].Children ON rows from [Sales] " \
      "where ([Time].[Jan]) ")
  end

  # Java: NonEmptyTest#testAllMembersNECJ1
  it "all members NECJ 1" do
    check_not_native(
      1,
      "select " \
      "NonEmptyCrossJoin({[Store].[All Stores]}, {[Product].[All Products]}) on columns " \
      "from [Sales]",
      "Axis #0:\n" \
      "{}\n" \
      "Axis #1:\n" \
      "{[Store].[All Stores], [Product].[All Products]}\n" \
      "Row #0: 266,773\n")
  end

  # Java: NonEmptyTest#testExpandAllMembersInAllInputs
  it "expand all members in all inputs" do
    with_properties(ExpandNonNative: true, EnableNativeCrossJoin: true) do
      check_not_native(
        1, "select NON EMPTY {[Time].[1997]} ON COLUMNS,\n" \
        "       NON EMPTY Crossjoin(Hierarchize(Union({[Store].[All Stores]},\n" \
        "           [Store].[USA].[CA].[San Francisco].[Store 14].Children)), {[Product].[All Products]}) \n" \
        "           ON ROWS\n" \
        "    from [Sales]\n" \
        "    where [Measures].[Unit Sales]",
        "Axis #0:\n" \
        "{[Measures].[Unit Sales]}\n" \
        "Axis #1:\n" \
        "{[Time].[1997]}\n" \
        "Axis #2:\n" \
        "{[Store].[All Stores], [Product].[All Products]}\n" \
        "Row #0: 266,773\n")
    end
  end

  # Java: NonEmptyTest#testExpandCalcMembersInAllInputs
  it "expand calc members in all inputs" do
    with_properties(ExpandNonNative: true, EnableNativeCrossJoin: true) do
      check_not_native(
        1,
        "With " \
        "Member [Product].[*CTX_MEMBER_SEL~SUM] as 'Sum({[Product].[Product Family].Members})' " \
        "Member [Gender].[*CTX_MEMBER_SEL~SUM] as 'Sum({[Gender].[All Gender]})' " \
        "Select " \
        "NonEmptyCrossJoin({[Gender].[*CTX_MEMBER_SEL~SUM]},{[Product].[*CTX_MEMBER_SEL~SUM]}) " \
        "on columns " \
        "From [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Gender].[*CTX_MEMBER_SEL~SUM], [Product].[*CTX_MEMBER_SEL~SUM]}\n" \
        "Row #0: 266,773\n")
    end
  end

  # Java: NonEmptyTest#testExpandCalcMemberInputNECJ
  it "expand calc member input NECJ" do
    with_properties(ExpandNonNative: true) do
      check_not_native(
        1,
        "With \n" \
        "Member [Product].[All Products].[Food].[CalcSum] as \n" \
        "'Sum({[Product].[All Products].[Food]})', SOLVE_ORDER=-100\n" \
        "Select\n" \
        "{[Measures].[Store Cost]} on columns,\n" \
        "NonEmptyCrossJoin({[Product].[All Products].[Food].[CalcSum]},\n" \
        "                  {[Education Level].DefaultMember}) on rows\n" \
        "From [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Measures].[Store Cost]}\n" \
        "Axis #2:\n" \
        "{[Product].[Food].[CalcSum], [Education Level].[All Education Levels]}\n" \
        "Row #0: 163,270.72\n")
    end
  end

  # Java: NonEmptyTest#testExpandTupleInputs1
  it "expand tuple inputs 1" do
    with_properties(ExpandNonNative: true) do
      check_not_native(
        1,
        "with " \
        "set [Tuple Set] as {([Store Type].[All Store Types].[HeadQuarters], [Product].[All Products].[Drink]), " \
        "([Store Type].[All Store Types].[Supermarket], [Product].[All Products].[Food])} " \
        "set [Filtered Tuple Set] as Filter([Tuple Set], 1=1) " \
        "set [NECJ] as NonEmptyCrossJoin([Store].Children, [Filtered Tuple Set]) " \
        "select [NECJ] on columns from [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Store].[USA], [Store Type].[Supermarket], [Product].[Food]}\n" \
        "Row #0: 108,188\n")
    end
  end

  # Java: NonEmptyTest#testExpandTupleInputs2
  it "expand tuple inputs 2" do
    with_properties(ExpandNonNative: true) do
      check_not_native(
        1,
        "with " \
        "set [Tuple Set] as {([Store Type].[All Store Types].[HeadQuarters], [Product].[All Products].[Drink]), " \
        "([Store Type].[All Store Types].[Supermarket], [Product].[All Products].[Food])} " \
        "set [Filtered Tuple Set] as Filter([Tuple Set], 1=1) " \
        "set [NECJ] as NonEmptyCrossJoin([Filtered Tuple Set], [Store].Children) " \
        "select [NECJ] on columns from [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Store Type].[Supermarket], [Product].[Food], [Store].[USA]}\n" \
        "Row #0: 108,188\n")
    end
  end

  # Java: NonEmptyTest#testExpandWithTwoEmptyInputs
  it "expand with two empty inputs" do
    with_properties(ExpandNonNative: true) do
      Mondrian::OLAP::Connection.flush_schema_cache
      check_not_native(
        0,
        "With " \
        "Set [*NATIVE_CJ_SET] as 'NonEmptyCrossJoin([*BASE_MEMBERS_Gender],[*BASE_MEMBERS_Product])' " \
        "Set [*BASE_MEMBERS_Measures] as '{[Measures].[*FORMATTED_MEASURE_0]}' " \
        "Set [*BASE_MEMBERS_Gender] as '{}' " \
        "Set [*NATIVE_MEMBERS_Gender] as 'Generate([*NATIVE_CJ_SET], {[Gender].CurrentMember})' " \
        "Set [*BASE_MEMBERS_Product] as '{}' " \
        "Set [*NATIVE_MEMBERS_Product] as 'Generate([*NATIVE_CJ_SET], {[Product].CurrentMember})' " \
        "Member [Measures].[*FORMATTED_MEASURE_0] as '[Measures].[Unit Sales]', FORMAT_STRING = '#,##0', " \
        "SOLVE_ORDER=400 " \
        "Select " \
        "[*BASE_MEMBERS_Measures] on columns, " \
        "Non Empty Generate([*NATIVE_CJ_SET], {([Gender].CurrentMember,[Product].CurrentMember)}) on rows " \
        "From [Sales]",
        "Axis #0:\n" \
        "{}\n" \
        "Axis #1:\n" \
        "{[Measures].[*FORMATTED_MEASURE_0]}\n" \
        "Axis #2:\n")
    end
  end

  # Java: NonEmptyTest#testExpandDifferentLevels
  it "expand different levels" do
    with_properties(ExpandNonNative: true) do
      check_not_native(
        278,
        "select NonEmptyCrossJoin(" \
        "    Descendants([Customers].[All Customers].[USA].[WA].[Yakima]), " \
        "    [Product].Children) on columns " \
        "from [Sales]",
        nil)
    end
  end

  # Java: NonEmptyTest#testExpandLowMaxConstraints
  it "expand low max constraints" do
    with_properties(MaxConstraints: 2, ExpandNonNative: true) do
      check_not_native(
        12,
        "select NonEmptyCrossJoin(" \
        "    Filter([Store Type].Children, [Measures].[Unit Sales] > 10000), " \
        "    [Product].Children) on columns " \
        "from [Sales]",
        <<~RESULT)
        Axis #0:
        {}
        Axis #1:
        {[Store Type].[Deluxe Supermarket], [Product].[Drink]}
        {[Store Type].[Deluxe Supermarket], [Product].[Food]}
        {[Store Type].[Deluxe Supermarket], [Product].[Non-Consumable]}
        {[Store Type].[Gourmet Supermarket], [Product].[Drink]}
        {[Store Type].[Gourmet Supermarket], [Product].[Food]}
        {[Store Type].[Gourmet Supermarket], [Product].[Non-Consumable]}
        {[Store Type].[Mid-Size Grocery], [Product].[Drink]}
        {[Store Type].[Mid-Size Grocery], [Product].[Food]}
        {[Store Type].[Mid-Size Grocery], [Product].[Non-Consumable]}
        {[Store Type].[Supermarket], [Product].[Drink]}
        {[Store Type].[Supermarket], [Product].[Food]}
        {[Store Type].[Supermarket], [Product].[Non-Consumable]}
        Row #0: 6,827
        Row #0: 55,358
        Row #0: 14,652
        Row #0: 1,945
        Row #0: 15,438
        Row #0: 3,950
        Row #0: 1,159
        Row #0: 8,192
        Row #0: 2,140
        Row #0: 14,092
        Row #0: 108,188
        Row #0: 28,275
        RESULT
    end
  end

  # Java: NonEmptyTest#testEnumLowMaxConstraints
  it "enum low max constraints" do
    with_properties(MaxConstraints: 2) do
      check_not_native(
        12,
        "with " \
        "set [All Store Types] as {" \
        "[Store Type].[Deluxe Supermarket], " \
        "[Store Type].[Gourmet Supermarket], " \
        "[Store Type].[Mid-Size Grocery], " \
        "[Store Type].[Small Grocery], " \
        "[Store Type].[Supermarket]} " \
        "set [All Products] as {" \
        "[Product].[Drink], " \
        "[Product].[Food], " \
        "[Product].[Non-Consumable]} " \
        "select " \
        "NonEmptyCrossJoin(" \
        "Filter([All Store Types], ([Measures].[Unit Sales] > 10000)), " \
        "[All Products]) on columns " \
        "from [Sales]",
        <<~RESULT)
        Axis #0:
        {}
        Axis #1:
        {[Store Type].[Deluxe Supermarket], [Product].[Drink]}
        {[Store Type].[Deluxe Supermarket], [Product].[Food]}
        {[Store Type].[Deluxe Supermarket], [Product].[Non-Consumable]}
        {[Store Type].[Gourmet Supermarket], [Product].[Drink]}
        {[Store Type].[Gourmet Supermarket], [Product].[Food]}
        {[Store Type].[Gourmet Supermarket], [Product].[Non-Consumable]}
        {[Store Type].[Mid-Size Grocery], [Product].[Drink]}
        {[Store Type].[Mid-Size Grocery], [Product].[Food]}
        {[Store Type].[Mid-Size Grocery], [Product].[Non-Consumable]}
        {[Store Type].[Supermarket], [Product].[Drink]}
        {[Store Type].[Supermarket], [Product].[Food]}
        {[Store Type].[Supermarket], [Product].[Non-Consumable]}
        Row #0: 6,827
        Row #0: 55,358
        Row #0: 14,652
        Row #0: 1,945
        Row #0: 15,438
        Row #0: 3,950
        Row #0: 1,159
        Row #0: 8,192
        Row #0: 2,140
        Row #0: 14,092
        Row #0: 108,188
        Row #0: 28,275
        RESULT
    end
  end

  # Java: NonEmptyTest#testCjDescendantsEnumAll
  it "crossjoin descendants enum all" do
    check_not_native(
      13,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "NON EMPTY Crossjoin(" \
      "  Descendants([Customers].[All Customers].[USA], [Customers].[City]), " \
      "  {[Product].[All Products], [Product].[All Products].[Drink].[Dairy]}) ON ROWS " \
      "from [Sales] " \
      "where ([Promotions].[All Promotions].[Bag Stuffers])")
  end

  # Java: NonEmptyTest#testCjEnumCalcMembers
  it "crossjoin enum calc members" do
    check_not_native(
      30,
      "with " \
      "member [Product].[All Products].[Drink].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Product].[All Products].[Drink]})' " \
      "member [Product].[All Products].[Non-Consumable].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Product].[All Products].[Non-Consumable]})' " \
      "member [Customers].[All Customers].[USA].[CA].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Customers].[All Customers].[USA].[CA]})' " \
      "member [Customers].[All Customers].[USA].[OR].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Customers].[All Customers].[USA].[OR]})' " \
      "member [Customers].[All Customers].[USA].[WA].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Customers].[All Customers].[USA].[WA]})' " \
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "non empty " \
      "    crossjoin(" \
      "        crossjoin(" \
      "            crossjoin(" \
      "                {[Product].[All Products].[Drink].[*SUBTOTAL_MEMBER_SEL~SUM], " \
      "                    [Product].[All Products].[Non-Consumable].[*SUBTOTAL_MEMBER_SEL~SUM]}, " \
      "                #{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members), " \
      "            {[Customers].[All Customers].[USA].[CA].[*SUBTOTAL_MEMBER_SEL~SUM], " \
      "                [Customers].[All Customers].[USA].[OR].[*SUBTOTAL_MEMBER_SEL~SUM], " \
      "                [Customers].[All Customers].[USA].[WA].[*SUBTOTAL_MEMBER_SEL~SUM]}), " \
      "        [Time].[Year].members)" \
      "    on rows " \
      "from [Sales]")
  end

  # Java: NonEmptyTest#testCjUnionEnumCalcMembers
  it "crossjoin union enum calc members" do
    check_not_native(
      46,
      "with " \
      "member [Education Level].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Education Level].[All Education Levels]})' " \
      "member [Education Level].[*SUBTOTAL_MEMBER_SEL~AVG] as " \
      "   'avg([Education Level].[Education Level].Members)' select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "non empty union (Crossjoin(" \
      "    [Product].[Product Department].Members, " \
      "    {[Education Level].[*SUBTOTAL_MEMBER_SEL~AVG]}), " \
      "crossjoin(" \
      "    [Product].[Product Department].Members, " \
      "    {[Education Level].[*SUBTOTAL_MEMBER_SEL~SUM]})) on rows " \
      "from [Sales]")
  end

  # Java: NonEmptyTest#testCjEnumEmptyCalcMembers
  it "crossjoin enum empty calc members" do
    check_not_native(
      5,
      "with " \
      "member [Customers].[All Customers].[USA].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Customers].[All Customers].[USA]})' " \
      "member [Customers].[All Customers].[Mexico].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Customers].[All Customers].[Mexico]})' " \
      "member [Customers].[All Customers].[Canada].[*SUBTOTAL_MEMBER_SEL~SUM] as " \
      "    'sum({[Customers].[All Customers].[Canada]})' " \
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "non empty " \
      "    crossjoin(" \
      "        {[Customers].[All Customers].[Mexico].[*SUBTOTAL_MEMBER_SEL~SUM], " \
      "            [Customers].[All Customers].[Canada].[*SUBTOTAL_MEMBER_SEL~SUM], " \
      "            [Customers].[All Customers].[USA].[*SUBTOTAL_MEMBER_SEL~SUM]}, " \
      "        #{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members) " \
      "    on rows " \
      "from [Sales]")
  end

  # Java: NonEmptyTest#testMon2202AnalyzerTopCount
  it "mondrian 2202 analyzer top count" do
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      result = @olap.execute(
        "WITH\n" \
        "SET [*NATIVE_CJ_SET] AS 'NONEMPTYCROSSJOIN([*BASE_MEMBERS__Marital Status_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Product_],[*BASE_MEMBERS__Time_]))'\n" \
        "SET [*METRIC_CJ_SET] AS 'FILTER(FILTER([*NATIVE_CJ_SET],[Measures].[*TOP_Unit Sales_SEL~SUM] <= 3), NOT " \
        "ISEMPTY ([Measures].[Unit Sales]))'\n" \
        "SET [*BASE_MEMBERS__Marital Status_] AS '[Marital Status].[Marital Status].MEMBERS'\n" \
        "SET [*SORTED_COL_AXIS] AS 'ORDER([*CJ_COL_AXIS],[Marital Status].CURRENTMEMBER.ORDERKEY,BASC)'\n" \
        "SET [*TOP_SET] AS 'ORDER(GENERATE([*NATIVE_CJ_SET],{[Product].CURRENTMEMBER}),([Measures].[Unit Sales]," \
        "[Marital Status].[*CTX_MEMBER_SEL~SUM],[Time].[*CTX_MEMBER_SEL~AGG]),BDESC)'\n" \
        "SET [*NATIVE_MEMBERS__Time_] AS 'GENERATE([*NATIVE_CJ_SET], {[Time].CURRENTMEMBER})'\n" \
        "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*FORMATTED_MEASURE_0]}'\n" \
        "SET [*NATIVE_MEMBERS__Marital Status_] AS 'GENERATE([*NATIVE_CJ_SET], {[Marital Status].CURRENTMEMBER})'\n" \
        "SET [*BASE_MEMBERS__Time_] AS '{[Time].[1997].[Q2].[4],[Time].[1997].[Q1].[2],[Time].[1997].[Q1].[1]," \
        "[Time].[1997].[Q1].[3]}'\n" \
        "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
        "SET [*CJ_ROW_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Product].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Product_] AS '[Product].[Brand Name].MEMBERS'\n" \
        "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Measures].[*SORTED_MEASURE],BDESC)'\n" \
        "SET [*CJ_COL_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Marital Status].CURRENTMEMBER)})'\n" \
        "MEMBER [Marital Status].[*CTX_MEMBER_SEL~SUM] AS 'SUM([*NATIVE_MEMBERS__Marital Status_])', SOLVE_ORDER=99\n" \
        "MEMBER [Measures].[*FORMATTED_MEASURE_0] AS '[Measures].[Unit Sales]', FORMAT_STRING = 'Standard', " \
        "SOLVE_ORDER=500\n" \
        "MEMBER [Measures].[*SORTED_MEASURE] AS '([Measures].[*FORMATTED_MEASURE_0],[Marital Status]" \
        ".[*CTX_MEMBER_SEL~SUM],[Time].[*CTX_MEMBER_SEL~AGG])', SOLVE_ORDER=400\n" \
        "MEMBER [Measures].[*TOP_Unit Sales_SEL~SUM] AS 'RANK([Product].CURRENTMEMBER,[*TOP_SET])', SOLVE_ORDER=400\n" \
        "MEMBER [Time].[*CTX_MEMBER_SEL~AGG] AS 'AGGREGATE([*NATIVE_MEMBERS__Time_])', SOLVE_ORDER=-302\n" \
        "SELECT\n" \
        "CROSSJOIN([*SORTED_COL_AXIS],[*BASE_MEMBERS__Measures_]) ON COLUMNS\n" \
        ",[*SORTED_ROW_AXIS] ON ROWS\n" \
        "FROM [Sales]\n" \
        "WHERE ([*CJ_SLICER_AXIS])")
      refute_nil result
    end
  end

  # Java: NonEmptyTest#testExpandCalcMembers
  it "expand calc members" do
    with_properties(ExpandNonNative: true) do
      check_not_native(9,
        "with " \
        "member [Store Type].[All Store Types].[S] as sum({[Store Type].[All Store Types]}) " \
        "set [Enum Store Types] as {" \
        "    [Store Type].[All Store Types].[Small Grocery], " \
        "    [Store Type].[All Store Types].[Supermarket], " \
        "    [Store Type].[All Store Types].[HeadQuarters], " \
        "    [Store Type].[All Store Types].[S]} " \
        "set [Filtered Enum Store Types] as Filter([Enum Store Types], [Measures].[Unit Sales] > 0)" \
        "select NonEmptyCrossJoin([Product].[All Products].Children, [Filtered Enum Store Types])  on columns from " \
        "[Sales]",
        <<~RESULT)
        Axis #0:
        {}
        Axis #1:
        {[Product].[Drink], [Store Type].[Small Grocery]}
        {[Product].[Drink], [Store Type].[Supermarket]}
        {[Product].[Drink], [Store Type].[All Store Types].[S]}
        {[Product].[Food], [Store Type].[Small Grocery]}
        {[Product].[Food], [Store Type].[Supermarket]}
        {[Product].[Food], [Store Type].[All Store Types].[S]}
        {[Product].[Non-Consumable], [Store Type].[Small Grocery]}
        {[Product].[Non-Consumable], [Store Type].[Supermarket]}
        {[Product].[Non-Consumable], [Store Type].[All Store Types].[S]}
        Row #0: 574
        Row #0: 14,092
        Row #0: 24,597
        Row #0: 4,764
        Row #0: 108,188
        Row #0: 191,940
        Row #0: 1,219
        Row #0: 28,275
        Row #0: 50,236
        RESULT
    end
  end

  # Java: NonEmptyTest#testAllMembersNECJ2
  it "all members NECJ 2" do
    check_native(0, 3,
      "select " \
      "NonEmptyCrossJoin([Product].[All Products].Children, {[Store].[All Stores]}) on columns " \
      "from [Sales]",
      "Axis #0:\n" \
      "{}\n" \
      "Axis #1:\n" \
      "{[Product].[Drink], [Store].[All Stores]}\n" \
      "{[Product].[Food], [Store].[All Stores]}\n" \
      "{[Product].[Non-Consumable], [Store].[All Stores]}\n" \
      "Row #0: 24,597\n" \
      "Row #0: 191,940\n" \
      "Row #0: 50,236\n")
  end

  # Java: NonEmptyTest#testAllLevelMembers
  it "all level members" do
    check_native(14, 14,
      "select {[Measures].[Store Sales]} ON COLUMNS, " \
      "NON EMPTY Crossjoin([Product].[(All)].Members, [Promotion Media].[All Media].Children) ON ROWS " \
      "from [Sales]")
  end

  # Java: NonEmptyTest#testCjDescendantsEnumAllOnly
  it "crossjoin descendants enum all only" do
    check_native(9, 9,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "NON EMPTY Crossjoin(" \
      "  Descendants([Customers].[All Customers].[USA], [Customers].[City]), " \
      "  {[Product].[All Products]}) ON ROWS from [Sales] " \
      "where ([Promotions].[All Promotions].[Bag Stuffers])")
  end

  # Java: NonEmptyTest#testResultIsModifyableCopy
  it "result is modifiable copy" do
    check_native(3, 3,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Order(" \
      "        CrossJoin([Customers].[All Customers].[USA].children, [Promotions].[Promotion Name].Members), " \
      "        [Measures].[Store Sales]) ON ROWS" \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testNativeTopCount
  it "native top count" do
    with_properties(EnableNativeTopCount: true) do
      check_native(3, 3,
        "select {[Measures].[Store Sales]} on columns," \
        "  NON EMPTY TopCount(" \
        "        CrossJoin([Customers].[All Customers].[USA].children, [Promotions].[Promotion Name].Members), " \
        "        3, (3 * [Measures].[Store Sales]) - 100) ON ROWS" \
        " from [Sales] where (" \
        "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
        "  [Time].[1997].[Q1].[1])")
    end
  end

  # Java: NonEmptyTest#testCmNativeTopCount
  it "calc member native top count" do
    with_properties(EnableNativeTopCount: true) do
      check_native(3, 3,
        "with member [Measures].[Store Profit Rate] as '([Measures].[Store Sales]-[Measures].[Store Cost])/[Measures]" \
        ".[Store Cost]', format = '#.00%' " \
        "select {[Measures].[Store Sales]} on columns," \
        "  NON EMPTY TopCount(" \
        "        [Customers].[All Customers].[USA].children, " \
        "        3, [Measures].[Store Profit Rate] / 2) ON ROWS" \
        " from [Sales]")
    end
  end

  # Java: NonEmptyTest#testCjMembersMembersMembers
  it "crossjoin members members members" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        [Product].[Product Name].Members), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjEnumEnum
  it "crossjoin enum enum" do
    check_native(4, 4,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "NonEmptyCrossjoin({[Product].[All Products].[Drink].[Beverages], [Product].[All Products].[Drink].[Dairy]}, " \
      "{[Customers].[All Customers].[USA].[OR].[Portland], [Customers].[All Customers].[USA].[OR].[Salem]}) ON " \
      "ROWS " \
      "from [Sales] ")
  end

  # Java: NonEmptyTest#testCjNullInEnum
  it "crossjoin null in enum" do
    with_properties(IgnoreInvalidMembersDuringQuery: true) do
      check_native(20, 0,
        "select {[Measures].[Unit Sales]} ON COLUMNS, " \
        "NON EMPTY Crossjoin({[Gender].[All Gender].[emale]}, [Customers].[All Customers].[USA].children) ON " \
        "ROWS " \
        "from [Sales] ")
    end
  end

  # Java: NonEmptyTest#testCjDescendantsEnum
  it "crossjoin descendants enum" do
    check_native(11, 11,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "NON EMPTY Crossjoin(" \
      "  Descendants([Customers].[All Customers].[USA], [Customers].[City]), " \
      "  {[Product].[All Products].[Drink].[Beverages], [Product].[All Products].[Drink].[Dairy]}) ON ROWS " \
      "from [Sales] " \
      "where ([Promotions].[All Promotions].[Bag Stuffers])")
  end

  # Java: NonEmptyTest#testCjEnumChildren
  it "crossjoin enum children" do
    check_native(3, 3,
      "select {[Measures].[Unit Sales]} ON COLUMNS, " \
      "NON EMPTY Crossjoin(" \
      "  {[Product].[All Products].[Drink].[Beverages], [Product].[All Products].[Drink].[Dairy]}, " \
      "  [Customers].[All Customers].[USA].[WA].Children) ON ROWS " \
      "from [Sales] " \
      "where ([Promotions].[All Promotions].[Bag Stuffers])")
  end

  # Java: NonEmptyTest#testCjDescendantsMembers
  it "crossjoin descendants members" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      " NON EMPTY Crossjoin(" \
      "   Descendants([Customers].[All Customers].[USA].[CA], [Customers].[Name])," \
      "     [Product].[Product Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjMembersDescendants
  it "crossjoin members descendants" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      " NON EMPTY Crossjoin(" \
      "  [Product].[Product Name].Members," \
      "  Descendants([Customers].[All Customers].[USA].[CA], [Customers].[Name])) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjMembersDescendantsWithNumericArgument
  it "crossjoin members descendants with numeric argument" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      " NON EMPTY Crossjoin(" \
      "  {[Product].[Product Name].Members}," \
      "  {Descendants([Customers].[All Customers].[USA].[CA], 2)}) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjChildrenMembers
  it "crossjoin children members" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin([Customers].[All Customers].[USA].[CA].children," \
      "    [Product].[Product Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjMembersChildren
  it "crossjoin members children" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin([Product].[Product Name].Members," \
      "    [Customers].[All Customers].[USA].[CA].children) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjMembersMembers
  it "crossjoin members members" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin([Customers].[Name].Members," \
      "    [Product].[Product Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testCjChildrenChildren
  it "crossjoin children children" do
    check_native(3, 3,
      "select {[Measures].[Store Sales]} on columns, " \
      "  NON EMPTY Crossjoin(" \
      "    [Product].[All Products].[Drink].[Alcoholic Beverages].[Beer and Wine].[Wine].children, " \
      "    [Customers].[All Customers].[USA].[CA].CHILDREN) ON rows" \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testVirtualCubeCrossJoin
  it "virtual cube cross join" do
    check_native(18, 3,
      "select " \
      "{[Measures].[Units Ordered], [Measures].[Store Sales]} on columns, " \
      "non empty crossjoin([Product].[All Products].children, " \
      "[Store].[All Stores].children) on rows " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testVirtualCubeNonEmptyCrossJoin
  it "virtual cube non empty cross join" do
    check_native(18, 3,
      "select " \
      "{[Measures].[Units Ordered], [Measures].[Store Sales]} on columns, " \
      "NonEmptyCrossJoin([Product].[All Products].children, " \
      "[Store].[All Stores].children) on rows " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testVirtualCubeNonEmptyCrossJoin3Args
  it "virtual cube non empty cross join 3 args" do
    check_native(3, 3,
      "select " \
      "{[Measures].[Store Sales]} on columns, " \
      "nonEmptyCrossJoin([Product].[All Products].children, " \
      "nonEmptyCrossJoin([Customers].[All Customers].children," \
      "[Store].[All Stores].children)) on rows " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testVirtualCubeCrossJoinCalculatedMember1
  it "virtual cube cross join calculated member 1" do
    check_native(18, 3,
      "WITH MEMBER [Measures].[Total Cost] as " \
      "'[Measures].[Store Cost] + [Measures].[Warehouse Cost]' " \
      "select " \
      "{[Measures].[Total Cost]} on columns, " \
      "non empty crossjoin([Product].[All Products].children, " \
      "[Store].[All Stores].children) on rows " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testVirtualCubeCrossJoinCalculatedMember2
  it "virtual cube cross join calculated member 2" do
    check_native(18, 3,
      "select " \
      "{[Measures].[Profit Per Unit Shipped]} on columns, " \
      "non empty crossjoin([Product].[All Products].children, " \
      "[Store].[All Stores].children) on rows " \
      "from [Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testCjEnumCalcMembersBug
  it "crossjoin enum calc members bug" do
    with_properties(EnableNativeCrossJoin: true, ExpandNonNative: true) do
      check_not_native(9,
        "with " \
        "member [Store Type].[All Store Types].[S] as sum({[Store Type].[All Store Types]}) " \
        "set [Enum Store Types] as {" \
        "    [Store Type].[All Store Types].[HeadQuarters], " \
        "    [Store Type].[All Store Types].[Small Grocery], " \
        "    [Store Type].[All Store Types].[Supermarket], " \
        "    [Store Type].[All Store Types].[S]}" \
        "select [Measures] on columns,\n" \
        "    NonEmptyCrossJoin([Product].[All Products].Children, [Enum Store Types]) on rows\n" \
        "from [Sales]",
        <<~RESULT)
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Product].[Drink], [Store Type].[Small Grocery]}
        {[Product].[Drink], [Store Type].[Supermarket]}
        {[Product].[Drink], [Store Type].[All Store Types].[S]}
        {[Product].[Food], [Store Type].[Small Grocery]}
        {[Product].[Food], [Store Type].[Supermarket]}
        {[Product].[Food], [Store Type].[All Store Types].[S]}
        {[Product].[Non-Consumable], [Store Type].[Small Grocery]}
        {[Product].[Non-Consumable], [Store Type].[Supermarket]}
        {[Product].[Non-Consumable], [Store Type].[All Store Types].[S]}
        Row #0: 574
        Row #1: 14,092
        Row #2: 24,597
        Row #3: 4,764
        Row #4: 108,188
        Row #5: 191,940
        Row #6: 1,219
        Row #7: 28,275
        Row #8: 50,236
        RESULT
    end
  end

  # Java: NonEmptyTest#testCrossJoinNamedSets1
  it "cross join named sets 1" do
    check_native(3, 3,
      "with " \
      "SET [ProductChildren] as '[Product].[All Products].children' " \
      "SET [StoreMembers] as '[Store].[Store Country].members' " \
      "select {[Measures].[Store Sales]} on columns, " \
      "non empty crossjoin([ProductChildren], [StoreMembers]) " \
      "on rows from [Sales]")
  end

  # Java: NonEmptyTest#testCrossJoinNamedSets2
  it "cross join named sets 2" do
    check_native(3, 3,
      "with " \
      "SET [ProductChildren] as '{[Product].[All Products].[Drink], " \
      "[Product].[All Products].[Food], " \
      "[Product].[All Products].[Non-Consumable]}' " \
      "SET [StoreChildren] as '[Store].[All Stores].children' " \
      "select {[Measures].[Store Sales]} on columns, " \
      "non empty crossjoin([ProductChildren], [StoreChildren]) on rows from " \
      "[Sales]")
  end

  # Java: NonEmptyTest#testCrossJoinSetWithDifferentParents
  it "cross join set with different parents" do
    check_native(5, 5,
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "NonEmptyCrossJoin(#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members, " \
      "{[Time].[1997].[Q1], [Time].[1998].[Q2]}) on rows from Sales")
  end

  # Java: NonEmptyTest#testCrossJoinSetWithCrossProdMembers
  it "cross join set with cross prod members" do
    check_native(50, 15,
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "NonEmptyCrossJoin(#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members, " \
      "{[Time].[1997].[Q1], [Time].[1997].[Q2], [Time].[1997].[Q3], " \
      "[Time].[1998].[Q1], [Time].[1998].[Q2], [Time].[1998].[Q3]})" \
      "on rows from Sales")
  end

  # Java: NonEmptyTest#testCrossJoinSetWithSameParent
  it "cross join set with same parent" do
    check_native(10, 10,
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "NonEmptyCrossJoin(#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members, " \
      "{[Store].[All Stores].[USA].[CA].[Beverly Hills], " \
      "[Store].[All Stores].[USA].[CA].[San Francisco]}) " \
      "on rows from Sales")
  end

  # Java: NonEmptyTest#testCrossJoinSetWithUniqueLevel
  it "cross join set with unique level" do
    check_native(10, 10,
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "NonEmptyCrossJoin(#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members, " \
      "{[Store].[All Stores].[USA].[CA].[Beverly Hills].[Store 6], " \
      "[Store].[All Stores].[USA].[WA].[Bellingham].[Store 2]}) " \
      "on rows from Sales")
  end

  # Java: NonEmptyTest#testCrossJoinMultiInExprAllMember
  it "cross join multi in expr all member" do
    check_native(10, 10,
      "select " \
      "{[Measures].[Unit Sales]} on columns, " \
      "NonEmptyCrossJoin(#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members, " \
      "{[Product].[All Products].[Drink].[Alcoholic Beverages], " \
      "[Product].[All Products].[Food].[Breakfast Foods]}) " \
      "on rows from Sales")
  end

  # Java: NonEmptyTest#testVCNativeCJWithTopPercent
  it "VC native CJ with top percent" do
    check_native(92, 1,
      "select {topPercent(nonemptycrossjoin([Product].[Product Department].members, " \
      "[Time].[1997].children),10,[Measures].[Store Sales])} on columns, " \
      "{[Measures].[Store Sales]} on rows from " \
      "[Warehouse and Sales]")
  end

  # Java: NonEmptyTest#testVCOrdinalExpression
  it "VC ordinal expression" do
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin([Customers].[Name].Members," \
      "    [Product].[Product Name].Members) ON rows " \
      " from [Warehouse and Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])")
  end

  # Java: NonEmptyTest#testNonEmptyWithCalcMeasure
  it "non empty with calc measure" do
    check_native(15, 6,
      "With " \
      "Set [*NATIVE_CJ_SET] as 'NonEmptyCrossJoin([*BASE_MEMBERS_Store],NonEmptyCrossJoin" \
      "([*BASE_MEMBERS_Education Level],[*BASE_MEMBERS_Product]))' " \
      "Set [*METRIC_CJ_SET] as 'Filter([*NATIVE_CJ_SET],[Measures].[*Store Sales_SEL~SUM] > 50000.0 And " \
      "[Measures].[*Unit Sales_SEL~MAX] > 50000.0)' " \
      "Set [*BASE_MEMBERS_Store] as '[Store].[Store Country].Members' " \
      "Set [*NATIVE_MEMBERS_Store] as 'Generate([*NATIVE_CJ_SET], {[Store].CurrentMember})' " \
      "Set [*METRIC_MEMBERS_Store] as 'Generate([*METRIC_CJ_SET], {[Store].CurrentMember})' " \
      "Set [*BASE_MEMBERS_Measures] as '{[Measures].[Store Sales],[Measures].[Unit Sales]}' " \
      "Set [*BASE_MEMBERS_Education Level] as '#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}" \
      ".Members' " \
      "Set [*NATIVE_MEMBERS_Education Level] as 'Generate([*NATIVE_CJ_SET], {[Education Level].CurrentMember})' " \
      "Set [*METRIC_MEMBERS_Education Level] as 'Generate([*METRIC_CJ_SET], {[Education Level].CurrentMember})' " \
      "Set [*BASE_MEMBERS_Product] as '[Product].[Product Family].Members' " \
      "Set [*NATIVE_MEMBERS_Product] as 'Generate([*NATIVE_CJ_SET], {[Product].CurrentMember})' " \
      "Set [*METRIC_MEMBERS_Product] as 'Generate([*METRIC_CJ_SET], {[Product].CurrentMember})' " \
      "Member [Product].[*CTX_METRIC_MEMBER_SEL~SUM] as 'Sum({[Product].[All Products]})' " \
      "Member [Store].[*CTX_METRIC_MEMBER_SEL~SUM] as 'Sum({[Store].[All Stores]})' " \
      "Member [Measures].[*Store Sales_SEL~SUM] as '([Measures].[Store Sales],[Education Level].CurrentMember," \
      "[Product].[*CTX_METRIC_MEMBER_SEL~SUM],[Store].[*CTX_METRIC_MEMBER_SEL~SUM])' " \
      "Member [Product].[*CTX_METRIC_MEMBER_SEL~MAX] as 'Max([*NATIVE_MEMBERS_Product])' " \
      "Member [Store].[*CTX_METRIC_MEMBER_SEL~MAX] as 'Max([*NATIVE_MEMBERS_Store])' " \
      "Member [Measures].[*Unit Sales_SEL~MAX] as '([Measures].[Unit Sales],[Education Level].CurrentMember," \
      "[Product].[*CTX_METRIC_MEMBER_SEL~MAX],[Store].[*CTX_METRIC_MEMBER_SEL~MAX])' " \
      "Select " \
      "Non Empty CrossJoin(Generate([*METRIC_CJ_SET], {([Store].CurrentMember)}),[*BASE_MEMBERS_Measures]) on " \
      "columns, " \
      "Non Empty Generate([*METRIC_CJ_SET], {([Education Level].CurrentMember,[Product].CurrentMember)}) on rows " \
      "From [Sales]")
  end

  # Java: NonEmptyTest#testCalculatedSlicerMember
  it "calculated slicer member" do
    check_native(0, 1,
      "With " \
      "Set BM_PRODUCT as '{[Product].[All Products].[Drink]}' " \
      "Set BM_EDU as '#{NON_EMPTY_EDUCATION_LEVEL_LEVEL}.Members' " \
      "Set BM_GENDER as '{[Gender].[Gender].[M]}' " \
      "Set NECJ_SET as 'NonEmptyCrossJoin(BM_GENDER, NonEmptyCrossJoin(BM_EDU,BM_PRODUCT))' " \
      "Set GM_PRODUCT as 'Generate(NECJ_SET, {[Product].CurrentMember})' " \
      "Set GM_EDU as 'Generate(NECJ_SET, {[Education Level].CurrentMember})' " \
      "Set GM_GENDER as 'Generate(NECJ_SET, {[Gender].CurrentMember})' " \
      "Set GM_MEASURE as '{[Measures].[Unit Sales]}' " \
      "Member [Education Level].FILTER1 as 'Aggregate(GM_EDU)' " \
      "Member [Gender].FILTER2 as 'Aggregate(GM_GENDER)' " \
      "Select " \
      "GM_PRODUCT on rows, GM_MEASURE on columns " \
      "From [Sales] Where ([Education Level].FILTER1, [Gender].FILTER2)")
  end

  # Java: NonEmptyTest#testLeafMembersOfParentChildDimensionAreNativelyEvaluated
  it "leaf members of parent child dimension are natively evaluated" do
    check_native(50, 5,
      "SELECT" \
      " NON EMPTY " \
      "Crossjoin(" \
      "{" \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Gabriel " \
      "Walton]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Bishop " \
      "Meastas]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Paula " \
      "Duran]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Margaret " \
      "Earley]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Elizabeth" \
      " Horne]" \
      "}," \
      "[Store].[Store Name].members" \
      ") on 0 from hr")
  end

  # Java: NonEmptyTest#testNonLeafMembersOfPCDimensionAreNotNativelyEvaluated
  it "non leaf members of PC dimension are not natively evaluated" do
    check_not_native(9,
      "SELECT" \
      " NON EMPTY " \
      "Crossjoin(" \
      "{" \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Beverly Baker]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Gabriel " \
      "Walton]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Elizabeth" \
      " Horne]" \
      "}," \
      "[Store].[Store Name].members" \
      ") on 0 from hr")
  end

  # Java: NonEmptyTest#testCjMembersWithHideIfBlankLeafAndNoAll
  it "crossjoin members with hide if blank leaf and no all" do
    params = modified_cube_params("Sales",
      dimensions: <<~XML
        <Dimension name="Product Ragged" foreignKey="product_id">
          <Hierarchy hasAll="false" primaryKey="product_id">
            <Table name="product"/>
            <Level name="Brand Name" table="product" column="brand_name" uniqueMembers="false"/>
            <Level name="Product Name" table="product" column="product_name" uniqueMembers="true" hideMemberIf="IfBlankName"/>
          </Hierarchy>
        </Dimension>
      XML
    )
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        [Product Ragged].[Product Name].Members), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])", params: params)
  end

  # Java: NonEmptyTest#testCjMembersWithHideIfBlankLeaf
  it "crossjoin members with hide if blank leaf" do
    params = modified_cube_params("Sales",
      dimensions: <<~XML
        <Dimension name="Product Ragged" foreignKey="product_id">
          <Hierarchy hasAll="true" primaryKey="product_id">
            <Table name="product"/>
            <Level name="Brand Name" table="product" column="brand_name" uniqueMembers="false"/>
            <Level name="Product Name" table="product" column="product_name" uniqueMembers="true" hideMemberIf="IfBlankName"/>
          </Hierarchy>
        </Dimension>
      XML
    )
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        [Product Ragged].[Product Name].Members), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])", params: params)
  end

  # Java: NonEmptyTest#testCjMembersWithHideIfParentsNameLeaf
  it "crossjoin members with hide if parents name leaf" do
    params = modified_cube_params("Sales",
      dimensions: <<~XML
        <Dimension name="Product Ragged" foreignKey="product_id">
          <Hierarchy hasAll="true" primaryKey="product_id">
            <Table name="product"/>
            <Level name="Brand Name" table="product" column="brand_name" uniqueMembers="false"/>
            <Level name="Product Name" table="product" column="product_name" uniqueMembers="true" hideMemberIf="IfParentsName"/>
          </Hierarchy>
        </Dimension>
      XML
    )
    # [Product Name] can be hidden if it matches its parent name, so
    # native evaluation can not handle this query.
    check_not_native(
      67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        [Product Ragged].[Product Name].Members), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])",
      params: params)
  end

  # Java: NonEmptyTest#testCjMembersWithHideIfBlankNameAncestor
  it "crossjoin members with hide if blank name ancestor" do
    params = modified_cube_params("Sales",
      dimensions: <<~XML
        <Dimension name="Product Ragged" foreignKey="product_id">
          <Hierarchy hasAll="true" primaryKey="product_id">
            <Table name="product"/>
            <Level name="Brand Name" table="product" column="brand_name" uniqueMembers="false" hideMemberIf="IfBlankName"/>
            <Level name="Product Name" table="product" column="product_name" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
      XML
    )
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        [Product Ragged].[Product Name].Members), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])", params: params)
  end

  # Java: NonEmptyTest#testCjMembersWithHideIfParentsNameAncestor
  it "crossjoin members with hide if parents name ancestor" do
    params = modified_cube_params("Sales",
      dimensions: <<~XML
        <Dimension name="Product Ragged" foreignKey="product_id">
          <Hierarchy hasAll="true" primaryKey="product_id">
            <Table name="product"/>
            <Level name="Brand Name" table="product" column="brand_name" uniqueMembers="false" hideMemberIf="IfParentsName"/>
            <Level name="Product Name" table="product" column="product_name" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
      XML
    )
    check_native(0, 67,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        [Product Ragged].[Product Name].Members), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])", params: params)
  end

  # Java: NonEmptyTest#testCjEnumWithHideIfBlankLeaf
  it "crossjoin enum with hide if blank leaf" do
    params = modified_cube_params("Sales",
      dimensions: <<~XML
        <Dimension name="Product Ragged" foreignKey="product_id">
          <Hierarchy hasAll="true" primaryKey="product_id">
            <Table name="product"/>
            <Level name="Brand Name" table="product" column="brand_name" uniqueMembers="false"/>
            <Level name="Product Name" table="product" column="product_name" uniqueMembers="true" hideMemberIf="IfBlankName"/>
          </Hierarchy>
        </Dimension>
      XML
    )
    check_native(999, 7,
      "select {[Measures].[Store Sales]} on columns," \
      "  NON EMPTY Crossjoin(" \
      "    Crossjoin(" \
      "        [Customers].[Name].Members," \
      "        { [Product Ragged].[Kiwi].[Kiwi Scallops]," \
      "          [Product Ragged].[Fast].[Fast Avocado Dip]," \
      "          [Product Ragged].[High Top].[High Top Lemons]," \
      "          [Product Ragged].[Moms].[Moms Sliced Turkey]," \
      "          [Product Ragged].[High Top].[High Top Cauliflower]," \
      "          [Product Ragged].[Sphinx].[Sphinx Bagels]" \
      "        }), " \
      "    [Promotions].[Promotion Name].Members) ON rows " \
      " from [Sales] where (" \
      "  [Store].[All Stores].[USA].[CA].[San Francisco].[Store 14]," \
      "  [Time].[1997].[Q1].[1])", params: params)
  end

  # Java: NonEmptyTest#testCrossjoinWithTwoDimensionsJoiningToOppositeBaseCubes
  it "crossjoin with two dimensions joining to opposite base cubes" do
    assert_query_returns @olap,
      "with member [Measures].[vm] as 'ValidMeasure([Measures].[Unit Sales])'\n" \
      "select non empty Crossjoin([Warehouse].[Warehouse Name].members, [Gender].[Gender].members) on 0,\n" \
      "{[Measures].[Units Shipped],[Measures].[vm]} on 1\n" \
      "from [Warehouse and Sales]",
      "Axis #0:\n" \
      "{}\n" \
      "Axis #1:\n" \
      "{[Warehouse].[USA].[CA].[Beverly Hills].[Big  Quality Warehouse], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[CA].[Beverly Hills].[Big  Quality Warehouse], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[CA].[Los Angeles].[Artesia Warehousing, Inc.], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[CA].[Los Angeles].[Artesia Warehousing, Inc.], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[CA].[San Diego].[Jorgensen Service Storage], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[CA].[San Diego].[Jorgensen Service Storage], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[CA].[San Francisco].[Food Service Storage, Inc.], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[CA].[San Francisco].[Food Service Storage, Inc.], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[OR].[Portland].[Quality Distribution, Inc.], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[OR].[Portland].[Quality Distribution, Inc.], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[OR].[Salem].[Treehouse Distribution], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[OR].[Salem].[Treehouse Distribution], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Bellingham].[Foster Products], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Bellingham].[Foster Products], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Bremerton].[Destination, Inc.], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Bremerton].[Destination, Inc.], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Seattle].[Quality Warehousing and Trucking], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Seattle].[Quality Warehousing and Trucking], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Spokane].[Jones International], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Spokane].[Jones International], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Tacoma].[Jorge Garcia, Inc.], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Tacoma].[Jorge Garcia, Inc.], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Walla Walla].[Valdez Warehousing], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Walla Walla].[Valdez Warehousing], [Gender].[M]}\n" \
      "{[Warehouse].[USA].[WA].[Yakima].[Maddock Stored Foods], [Gender].[F]}\n" \
      "{[Warehouse].[USA].[WA].[Yakima].[Maddock Stored Foods], [Gender].[M]}\n" \
      "Axis #2:\n" \
      "{[Measures].[Units Shipped]}\n" \
      "{[Measures].[vm]}\n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #0: \n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n" \
      "Row #1: 131,558\n" \
      "Row #1: 135,215\n"
  end

  # Java: NonEmptyTest#testCrossjoinWithOneDimensionThatDoesNotJoinToBothBaseCubes
  it "crossjoin with one dimension that does not join to both base cubes" do
    assert_query_returns @olap,
      "with member [Measures].[vm] as 'ValidMeasure([Measures].[Units Shipped])'" \
      "select non empty Crossjoin([Store].[Store Name].members, [Gender].[Gender].members) on 0," \
      "{[Measures].[Unit Sales],[Measures].[vm]} on 1" \
      " from [Warehouse and Sales]",
      "Axis #0:\n" \
      "{}\n" \
      "Axis #1:\n" \
      "{[Store].[USA].[CA].[Beverly Hills].[Store 6], [Gender].[F]}\n" \
      "{[Store].[USA].[CA].[Beverly Hills].[Store 6], [Gender].[M]}\n" \
      "{[Store].[USA].[CA].[Los Angeles].[Store 7], [Gender].[F]}\n" \
      "{[Store].[USA].[CA].[Los Angeles].[Store 7], [Gender].[M]}\n" \
      "{[Store].[USA].[CA].[San Diego].[Store 24], [Gender].[F]}\n" \
      "{[Store].[USA].[CA].[San Diego].[Store 24], [Gender].[M]}\n" \
      "{[Store].[USA].[CA].[San Francisco].[Store 14], [Gender].[F]}\n" \
      "{[Store].[USA].[CA].[San Francisco].[Store 14], [Gender].[M]}\n" \
      "{[Store].[USA].[OR].[Portland].[Store 11], [Gender].[F]}\n" \
      "{[Store].[USA].[OR].[Portland].[Store 11], [Gender].[M]}\n" \
      "{[Store].[USA].[OR].[Salem].[Store 13], [Gender].[F]}\n" \
      "{[Store].[USA].[OR].[Salem].[Store 13], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Bellingham].[Store 2], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Bellingham].[Store 2], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Bremerton].[Store 3], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Bremerton].[Store 3], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Seattle].[Store 15], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Seattle].[Store 15], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Spokane].[Store 16], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Spokane].[Store 16], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Tacoma].[Store 17], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Tacoma].[Store 17], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Walla Walla].[Store 22], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Walla Walla].[Store 22], [Gender].[M]}\n" \
      "{[Store].[USA].[WA].[Yakima].[Store 23], [Gender].[F]}\n" \
      "{[Store].[USA].[WA].[Yakima].[Store 23], [Gender].[M]}\n" \
      "Axis #2:\n" \
      "{[Measures].[Unit Sales]}\n" \
      "{[Measures].[vm]}\n" \
      "Row #0: 10,771\n" \
      "Row #0: 10,562\n" \
      "Row #0: 12,089\n" \
      "Row #0: 13,574\n" \
      "Row #0: 12,835\n" \
      "Row #0: 12,800\n" \
      "Row #0: 1,064\n" \
      "Row #0: 1,053\n" \
      "Row #0: 12,488\n" \
      "Row #0: 13,591\n" \
      "Row #0: 20,548\n" \
      "Row #0: 21,032\n" \
      "Row #0: 1,096\n" \
      "Row #0: 1,141\n" \
      "Row #0: 11,640\n" \
      "Row #0: 12,936\n" \
      "Row #0: 13,513\n" \
      "Row #0: 11,498\n" \
      "Row #0: 12,068\n" \
      "Row #0: 11,523\n" \
      "Row #0: 17,420\n" \
      "Row #0: 17,837\n" \
      "Row #0: 1,019\n" \
      "Row #0: 1,184\n" \
      "Row #0: 5,007\n" \
      "Row #0: 6,484\n" \
      "Row #1: 10759.0\n" \
      "Row #1: 10759.0\n" \
      "Row #1: 24587.0\n" \
      "Row #1: 24587.0\n" \
      "Row #1: 23835.0\n" \
      "Row #1: 23835.0\n" \
      "Row #1: 1696.0\n" \
      "Row #1: 1696.0\n" \
      "Row #1: 8515.0\n" \
      "Row #1: 8515.0\n" \
      "Row #1: 32393.0\n" \
      "Row #1: 32393.0\n" \
      "Row #1: 2348.0\n" \
      "Row #1: 2348.0\n" \
      "Row #1: 22734.0\n" \
      "Row #1: 22734.0\n" \
      "Row #1: 24110.0\n" \
      "Row #1: 24110.0\n" \
      "Row #1: 11889.0\n" \
      "Row #1: 11889.0\n" \
      "Row #1: 32411.0\n" \
      "Row #1: 32411.0\n" \
      "Row #1: 1860.0\n" \
      "Row #1: 1860.0\n" \
      "Row #1: 10589.0\n" \
      "Row #1: 10589.0\n"
  end

  # Java: NonEmptyTest#testMon2202RunningSum
  it "mondrian 2202 running sum" do
    assert_query_returns @olap,
      "WITH\n" \
      "SET [*NATIVE_CJ_SET] AS 'NONEMPTYCROSSJOIN([*BASE_MEMBERS__Time_],NONEMPTYCROSSJOIN" \
      "([*BASE_MEMBERS__Education Level_],[*BASE_MEMBERS__Customers_])))'\n" \
      "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*FORMATTED_MEASURE_1],[Measures].[*SUMMARY_MEASURE_0]}'\n" \
      "SET [*BASE_MEMBERS__Time_] AS 'FILTER([Time].[Month].MEMBERS,ANCESTOR([Time].CURRENTMEMBER, [Time].[Year])" \
      " IN {[Time].[1997]})'\n" \
      "SET [*BASE_MEMBERS__Customers_] AS '{[Customers].[USA].[WA].[Ballard]}'\n" \
      "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*NATIVE_CJ_SET], {([Education Level].CURRENTMEMBER,[Customers]" \
      ".CURRENTMEMBER)})'\n" \
      "SET [*BASE_MEMBERS__Education Level_] AS '{[Education Level].[Partial College]}'\n" \
      "SET [*CJ_ROW_AXIS] AS 'GENERATE([*NATIVE_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
      "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Time].CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Time]" \
      ".CURRENTMEMBER,[Time].[Quarter]).ORDERKEY,BASC)'\n" \
      "MEMBER [Measures].[*FORMATTED_MEASURE_1] AS '[Measures].[Unit Sales]', FORMAT_STRING = 'Standard', " \
      "SOLVE_ORDER=500\n" \
      "MEMBER [Measures].[*SUMMARY_MEASURE_0] AS 'SUM(HEAD([*SORTED_ROW_AXIS],RANK(([Time].CURRENTMEMBER)," \
      "[*SORTED_ROW_AXIS])),[Measures].[Unit Sales])', SOLVE_ORDER=200\n" \
      "SELECT\n" \
      "[*BASE_MEMBERS__Measures_] ON COLUMNS\n" \
      ",NON EMPTY [*SORTED_ROW_AXIS] ON ROWS\n" \
      "FROM [Sales]\n" \
      "WHERE ([*CJ_SLICER_AXIS])",
      "Axis #0:\n" \
      "{[Education Level].[Partial College], [Customers].[USA].[WA].[Ballard]}\n" \
      "Axis #1:\n" \
      "{[Measures].[*FORMATTED_MEASURE_1]}\n" \
      "{[Measures].[*SUMMARY_MEASURE_0]}\n" \
      "Axis #2:\n" \
      "{[Time].[1997].[Q1].[2]}\n" \
      "{[Time].[1997].[Q1].[3]}\n" \
      "{[Time].[1997].[Q2].[4]}\n" \
      "{[Time].[1997].[Q2].[5]}\n" \
      "{[Time].[1997].[Q2].[6]}\n" \
      "{[Time].[1997].[Q3].[7]}\n" \
      "{[Time].[1997].[Q3].[8]}\n" \
      "{[Time].[1997].[Q3].[9]}\n" \
      "{[Time].[1997].[Q4].[10]}\n" \
      "{[Time].[1997].[Q4].[11]}\n" \
      "{[Time].[1997].[Q4].[12]}\n" \
      "Row #0: 24\n" \
      "Row #0: 24\n" \
      "Row #1: 11\n" \
      "Row #1: 35\n" \
      "Row #2: \n" \
      "Row #2: 35\n" \
      "Row #3: \n" \
      "Row #3: 35\n" \
      "Row #4: \n" \
      "Row #4: 35\n" \
      "Row #5: 112\n" \
      "Row #5: 147\n" \
      "Row #6: \n" \
      "Row #6: 147\n" \
      "Row #7: 14\n" \
      "Row #7: 161\n" \
      "Row #8: 42\n" \
      "Row #8: 203\n" \
      "Row #9: 56\n" \
      "Row #9: 259\n" \
      "Row #10: \n" \
      "Row #10: 259\n"
  end

  # Java: NonEmptyTest#testMon2202AnalyzerFilter
  it "mondrian 2202 analyzer filter" do
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      assert_query_returns(@olap,
        "WITH\n" \
        "SET [*NATIVE_CJ_SET] AS 'NONEMPTYCROSSJOIN([*BASE_MEMBERS__Education Level_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Product_],[*BASE_MEMBERS__Time_]))'\n" \
        "SET [*METRIC_CJ_SET] AS 'FILTER([*NATIVE_CJ_SET],[Measures].[*Unit Sales_SEL~SUM] > 5.0)'\n" \
        "SET [*NATIVE_MEMBERS__Time_] AS 'GENERATE([*NATIVE_CJ_SET], {[Time].CURRENTMEMBER})'\n" \
        "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*FORMATTED_MEASURE_0]}'\n" \
        "SET [*BASE_MEMBERS__Time_] AS '{[Time].[1997].[Q2].[4],[Time].[1997].[Q1].[2],[Time].[1997].[Q1].[1]," \
        "[Time].[1997].[Q1].[3]}'\n" \
        "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Education Level_] AS '[Education Level].[Education Level].MEMBERS'\n" \
        "SET [*CJ_ROW_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Education Level].CURRENTMEMBER,[Product]" \
        ".CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Product_] AS '{[Product].[Food].[Deli].[Meat].[Deli Meats].[American],[Product]" \
        ".[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best],[Product].[Food].[Frozen Foods].[Breakfast " \
        "Foods].[Pancake Mix].[Big Time]}'\n" \
        "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Education Level].CURRENTMEMBER.ORDERKEY,BASC,[Product]" \
        ".CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Product].CURRENTMEMBER,[Product].[Product Subcategory]).ORDERKEY," \
        "BASC)'\n" \
        "MEMBER [Measures].[*FORMATTED_MEASURE_0] AS '[Measures].[Unit Sales]', FORMAT_STRING = 'Standard', " \
        "SOLVE_ORDER=500\n" \
        "MEMBER [Measures].[*Unit Sales_SEL~SUM] AS '([Measures].[Unit Sales],[Education Level].CURRENTMEMBER," \
        "[Product].CURRENTMEMBER,[Time].[*CTX_MEMBER_SEL~AGG])', SOLVE_ORDER=400\n" \
        "MEMBER [Time].[*CTX_MEMBER_SEL~AGG] AS 'AGGREGATE([*NATIVE_MEMBERS__Time_])', SOLVE_ORDER=-301\n" \
        "SELECT\n" \
        "[*BASE_MEMBERS__Measures_] ON COLUMNS\n" \
        ",NON EMPTY\n" \
        "[*SORTED_ROW_AXIS] ON ROWS\n" \
        "FROM [Sales]\n" \
        "WHERE ([*CJ_SLICER_AXIS])", <<~RESULT)
        Axis #0:
        {[Time].[1997].[Q1].[1]}
        {[Time].[1997].[Q1].[3]}
        {[Time].[1997].[Q2].[4]}
        {[Time].[1997].[Q1].[2]}
        Axis #1:
        {[Measures].[*FORMATTED_MEASURE_0]}
        Axis #2:
        {[Education Level].[Bachelors Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Bachelors Degree], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[Bachelors Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        {[Education Level].[Graduate Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[High School Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[High School Degree], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[High School Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        {[Education Level].[Partial College], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Partial High School], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Partial High School], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[Partial High School], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        Row #0: 38
        Row #1: 13
        Row #2: 28
        Row #3: 13
        Row #4: 62
        Row #5: 13
        Row #6: 22
        Row #7: 30
        Row #8: 68
        Row #9: 12
        Row #10: 27
      RESULT
    end
  end

  # Java: NonEmptyTest#testMon2202AnalyzerPercOfMeasure
  it "mondrian 2202 analyzer perc of measure" do
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      assert_query_returns(@olap,
        "WITH\n" \
        "SET [*NATIVE_CJ_SET] AS 'NONEMPTYCROSSJOIN([*BASE_MEMBERS__Education Level_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Product_],[*BASE_MEMBERS__Time_]))'\n" \
        "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*SUMMARY_MEASURE_0]}'\n" \
        "SET [*BASE_MEMBERS__Time_] AS '{[Time].[1997].[Q2].[4],[Time].[1997].[Q1].[2],[Time].[1997].[Q1].[1]," \
        "[Time].[1997].[Q1].[3]}'\n" \
        "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*NATIVE_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Education Level_] AS '[Education Level].[Education Level].MEMBERS'\n" \
        "SET [*NATIVE_MEMBERS__Education Level_] AS 'GENERATE([*NATIVE_CJ_SET], {[Education Level].CURRENTMEMBER})'\n" \
        "SET [*CJ_ROW_AXIS] AS 'GENERATE([*NATIVE_CJ_SET], {([Education Level].CURRENTMEMBER,[Product]" \
        ".CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Product_] AS '{[Product].[Food].[Deli].[Meat].[Deli Meats].[American],[Product]" \
        ".[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best],[Product].[Food].[Frozen Foods].[Breakfast " \
        "Foods].[Pancake Mix].[Big Time]}'\n" \
        "SET [*NATIVE_MEMBERS__Product_] AS 'GENERATE([*NATIVE_CJ_SET], {[Product].CURRENTMEMBER})'\n" \
        "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Education Level].CURRENTMEMBER.ORDERKEY,BASC,[Product]" \
        ".CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Product].CURRENTMEMBER,[Product].[Product Subcategory]).ORDERKEY," \
        "BASC)'\n" \
        "MEMBER [Education Level].[*TOTAL_MEMBER_SEL~SUM] AS 'SUM([*NATIVE_MEMBERS__Education Level_])', " \
        "SOLVE_ORDER=100\n" \
        "MEMBER [Measures].[*SUMMARY_MEASURE_0] AS '[Measures].[Unit Sales]/([Measures].[Unit Sales],[Education " \
        "Level].[*TOTAL_MEMBER_SEL~SUM],[Product].[*TOTAL_MEMBER_SEL~SUM])', FORMAT_STRING = '###0.00%', " \
        "SOLVE_ORDER=200\n" \
        "MEMBER [Product].[*TOTAL_MEMBER_SEL~SUM] AS 'SUM([*NATIVE_MEMBERS__Product_])', SOLVE_ORDER=99\n" \
        "SELECT\n" \
        "[*BASE_MEMBERS__Measures_] ON COLUMNS\n" \
        ",NON EMPTY\n" \
        "[*SORTED_ROW_AXIS] ON ROWS\n" \
        "FROM [Sales]\n" \
        "WHERE ([*CJ_SLICER_AXIS])", <<~RESULT)
        Axis #0:
        {[Time].[1997].[Q1].[1]}
        {[Time].[1997].[Q1].[3]}
        {[Time].[1997].[Q2].[4]}
        {[Time].[1997].[Q1].[2]}
        Axis #1:
        {[Measures].[*SUMMARY_MEASURE_0]}
        Axis #2:
        {[Education Level].[Bachelors Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Bachelors Degree], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[Bachelors Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        {[Education Level].[Graduate Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Graduate Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        {[Education Level].[High School Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[High School Degree], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[High School Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        {[Education Level].[Partial College], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Partial College], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[Partial College], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        {[Education Level].[Partial High School], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}
        {[Education Level].[Partial High School], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]}
        {[Education Level].[Partial High School], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time]}
        Row #0: 11.34%
        Row #1: 3.88%
        Row #2: 8.36%
        Row #3: 3.88%
        Row #4: 0.90%
        Row #5: 18.51%
        Row #6: 3.88%
        Row #7: 6.57%
        Row #8: 8.96%
        Row #9: 0.90%
        Row #10: 0.90%
        Row #11: 20.30%
        Row #12: 3.58%
        Row #13: 8.06%
      RESULT
    end
  end

  # Java: NonEmptyTest#testMon2202AnalyzerRunningSum
  it "mondrian 2202 analyzer running sum" do
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      assert_query_returns @olap,
        "WITH\n" \
        "SET [*NATIVE_CJ_SET] AS 'FILTER(NONEMPTYCROSSJOIN([*BASE_MEMBERS__Education Level_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Product_],[*BASE_MEMBERS__Time_])), NOT ISEMPTY ([Measures].[Unit Sales]))'\n" \
        "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*FORMATTED_MEASURE_1],[Measures].[*SUMMARY_MEASURE_0]}'\n" \
        "SET [*BASE_MEMBERS__Time_] AS '{[Time].[1997].[Q2].[4],[Time].[1997].[Q1].[2],[Time].[1997].[Q1].[1]," \
        "[Time].[1997].[Q1].[3]}'\n" \
        "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*NATIVE_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Education Level_] AS '[Education Level].[Education Level].MEMBERS'\n" \
        "SET [*CJ_ROW_AXIS] AS 'GENERATE([*NATIVE_CJ_SET], {([Education Level].CURRENTMEMBER,[Product]" \
        ".CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Product_] AS '{[Product].[Food].[Deli].[Meat].[Deli Meats].[American],[Product]" \
        ".[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best],[Product].[Food].[Frozen Foods].[Breakfast " \
        "Foods].[Pancake Mix].[Big Time]}'\n" \
        "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Education Level].CURRENTMEMBER.ORDERKEY,BASC,[Product]" \
        ".CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Product].CURRENTMEMBER,[Product].[Product Subcategory]).ORDERKEY," \
        "BASC)'\n" \
        "MEMBER [Measures].[*FORMATTED_MEASURE_1] AS '[Measures].[Unit Sales]', FORMAT_STRING = 'Standard', " \
        "SOLVE_ORDER=500\n" \
        "MEMBER [Measures].[*SUMMARY_MEASURE_0] AS 'SUM(HEAD([*SORTED_ROW_AXIS],RANK(([Education Level]" \
        ".CURRENTMEMBER,[Product].CURRENTMEMBER),[*SORTED_ROW_AXIS])),[Measures].[Unit Sales])', SOLVE_ORDER=200\n" \
        "SELECT\n" \
        "[*BASE_MEMBERS__Measures_] ON COLUMNS\n" \
        ",[*SORTED_ROW_AXIS] ON ROWS\n" \
        "FROM [Sales]\n" \
        "WHERE ([*CJ_SLICER_AXIS])",
        "Axis #0:\n" \
        "{[Time].[1997].[Q1].[1]}\n" \
        "{[Time].[1997].[Q1].[3]}\n" \
        "{[Time].[1997].[Q2].[4]}\n" \
        "{[Time].[1997].[Q1].[2]}\n" \
        "Axis #1:\n" \
        "{[Measures].[*FORMATTED_MEASURE_1]}\n" \
        "{[Measures].[*SUMMARY_MEASURE_0]}\n" \
        "Axis #2:\n" \
        "{[Education Level].[Bachelors Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}\n" \
        "{[Education Level].[Bachelors Degree], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB " \
        "Best]}\n" \
        "{[Education Level].[Bachelors Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix]" \
        ".[Big Time]}\n" \
        "{[Education Level].[Graduate Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}\n" \
        "{[Education Level].[Graduate Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big" \
        " Time]}\n" \
        "{[Education Level].[High School Degree], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}\n" \
        "{[Education Level].[High School Degree], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB " \
        "Best]}\n" \
        "{[Education Level].[High School Degree], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix]" \
        ".[Big Time]}\n" \
        "{[Education Level].[Partial College], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}\n" \
        "{[Education Level].[Partial College], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB " \
        "Best]}\n" \
        "{[Education Level].[Partial College], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big" \
        " Time]}\n" \
        "{[Education Level].[Partial High School], [Product].[Food].[Deli].[Meat].[Deli Meats].[American]}\n" \
        "{[Education Level].[Partial High School], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB " \
        "Best]}\n" \
        "{[Education Level].[Partial High School], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix]" \
        ".[Big Time]}\n" \
        "Row #0: 38\n" \
        "Row #0: 38\n" \
        "Row #1: 13\n" \
        "Row #1: 51\n" \
        "Row #2: 28\n" \
        "Row #2: 79\n" \
        "Row #3: 13\n" \
        "Row #3: 92\n" \
        "Row #4: 3\n" \
        "Row #4: 95\n" \
        "Row #5: 62\n" \
        "Row #5: 157\n" \
        "Row #6: 13\n" \
        "Row #6: 170\n" \
        "Row #7: 22\n" \
        "Row #7: 192\n" \
        "Row #8: 30\n" \
        "Row #8: 222\n" \
        "Row #9: 3\n" \
        "Row #9: 225\n" \
        "Row #10: 3\n" \
        "Row #10: 228\n" \
        "Row #11: 68\n" \
        "Row #11: 296\n" \
        "Row #12: 12\n" \
        "Row #12: 308\n" \
        "Row #13: 27\n" \
        "Row #13: 335\n"
    end
  end

  # Java: NonEmptyTest#testMon2202SeveralFilteredHierarchiesPlusMeasureFilter
  it "mondrian 2202 several filtered hierarchies plus measure filter" do
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      assert_query_returns @olap,
        "WITH\n" \
        "SET [*NATIVE_CJ_SET] AS 'NONEMPTYCROSSJOIN([*BASE_MEMBERS__Promotion Media_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Store_],NONEMPTYCROSSJOIN([*BASE_MEMBERS__Education Level_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Product_],NONEMPTYCROSSJOIN([*BASE_MEMBERS__Gender_],[*BASE_MEMBERS__Time_])))))'\n" \
        "SET [*METRIC_CJ_SET] AS 'FILTER([*NATIVE_CJ_SET],[Measures].[*Store Cost_SEL~SUM] > 0.0)'\n" \
        "SET [*BASE_MEMBERS__Store_] AS '{[Store].[USA].[OR]}'\n" \
        "SET [*NATIVE_MEMBERS__Time_] AS 'GENERATE([*NATIVE_CJ_SET], {[Time].CURRENTMEMBER})'\n" \
        "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*FORMATTED_MEASURE_0]}'\n" \
        "SET [*BASE_MEMBERS__Time_] AS '{[Time].[1997].[Q2].[4],[Time].[1997].[Q1].[2],[Time].[1997].[Q1].[1]," \
        "[Time].[1997].[Q1].[3]}'\n" \
        "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Education Level_] AS '[Education Level].[Education Level].MEMBERS'\n" \
        "SET [*CJ_ROW_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Promotion Media].CURRENTMEMBER,[Store].CURRENTMEMBER," \
        "[Education Level].CURRENTMEMBER,[Product].CURRENTMEMBER,[Gender].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Promotion Media_] AS '{[Promotion Media].[Daily Paper, Radio],[Promotion Media].[Daily" \
        " Paper, Radio, TV],[Promotion Media].[In-Store Coupon],[Promotion Media].[No Media]}'\n" \
        "SET [*BASE_MEMBERS__Product_] AS '{[Product].[Food].[Deli].[Meat].[Deli Meats].[American],[Product]" \
        ".[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best],[Product].[Food].[Frozen Foods].[Breakfast " \
        "Foods].[Pancake Mix].[Big Time]}'\n" \
        "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Promotion Media].CURRENTMEMBER.ORDERKEY,BASC,[Store]" \
        ".CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Store].CURRENTMEMBER,[Store].[Store Country]).ORDERKEY,BASC," \
        "[Education Level].CURRENTMEMBER.ORDERKEY,BASC,[Product].CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Product]" \
        ".CURRENTMEMBER,[Product].[Product Subcategory]).ORDERKEY,BASC,[Gender].CURRENTMEMBER.ORDERKEY,BASC)'\n" \
        "SET [*BASE_MEMBERS__Gender_] AS '{[Gender].[F]}'\n" \
        "MEMBER [Measures].[*FORMATTED_MEASURE_0] AS '[Measures].[Unit Sales]', FORMAT_STRING = 'Standard', " \
        "SOLVE_ORDER=500\n" \
        "MEMBER [Measures].[*Store Cost_SEL~SUM] AS '([Measures].[Store Cost],[Promotion Media].CURRENTMEMBER," \
        "[Store].CURRENTMEMBER,[Education Level].CURRENTMEMBER,[Product].CURRENTMEMBER,[Gender].CURRENTMEMBER," \
        "[Time].[*CTX_MEMBER_SEL~AGG])', SOLVE_ORDER=400\n" \
        "MEMBER [Time].[*CTX_MEMBER_SEL~AGG] AS 'AGGREGATE([*NATIVE_MEMBERS__Time_])', SOLVE_ORDER=-301\n" \
        "SELECT\n" \
        "[*BASE_MEMBERS__Measures_] ON COLUMNS\n" \
        ",NON EMPTY\n" \
        "[*SORTED_ROW_AXIS] ON ROWS\n" \
        "FROM [Sales]\n" \
        "WHERE ([*CJ_SLICER_AXIS])",
        "Axis #0:\n" \
        "{[Time].[1997].[Q1].[3]}\n" \
        "{[Time].[1997].[Q2].[4]}\n" \
        "{[Time].[1997].[Q1].[2]}\n" \
        "Axis #1:\n" \
        "{[Measures].[*FORMATTED_MEASURE_0]}\n" \
        "Axis #2:\n" \
        "{[Promotion Media].[Daily Paper, Radio], [Store].[USA].[OR], [Education Level].[Bachelors Degree], " \
        "[Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[Daily Paper, Radio], [Store].[USA].[OR], [Education Level].[High School Degree], " \
        "[Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[Daily Paper, Radio], [Store].[USA].[OR], [Education Level].[Partial High School], " \
        "[Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time], [Gender].[F]}\n" \
        "{[Promotion Media].[Daily Paper, Radio, TV], [Store].[USA].[OR], [Education Level].[Partial High School], " \
        "[Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Store].[USA].[OR], [Education Level].[High School Degree], [Product]" \
        ".[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Store].[USA].[OR], [Education Level].[Partial College], [Product].[Food]" \
        ".[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Store].[USA].[OR], [Education Level].[Partial High School], [Product]" \
        ".[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Store].[USA].[OR], [Education Level].[Partial High School], [Product]" \
        ".[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Store].[USA].[OR], [Education Level].[Partial High School], [Product]" \
        ".[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big Time], [Gender].[F]}\n" \
        "Row #0: 2\n" \
        "Row #1: 4\n" \
        "Row #2: 5\n" \
        "Row #3: 4\n" \
        "Row #4: 2\n" \
        "Row #5: 5\n" \
        "Row #6: 3\n" \
        "Row #7: 4\n" \
        "Row #8: 3\n"
    end
  end

  # Java: NonEmptyTest#testMon2202AnalyzerCompoundMeasureFilterPlusTopCount
  it "mondrian 2202 analyzer compound measure filter plus top count" do
    with_properties(AlertNativeEvaluationUnsupported: "ERROR") do
      assert_query_returns @olap,
        "WITH\n" \
        "SET [*NATIVE_CJ_SET] AS 'NONEMPTYCROSSJOIN([*BASE_MEMBERS__Promotion Media_],NONEMPTYCROSSJOIN" \
        "([*BASE_MEMBERS__Product_],NONEMPTYCROSSJOIN([*BASE_MEMBERS__Gender_],[*BASE_MEMBERS__Time_])))'\n" \
        "SET [*METRIC_CJ_SET] AS 'FILTER(FILTER([*NATIVE_CJ_SET],[Measures].[*Store Cost_SEL~SUM] > 0.0 AND " \
        "[Measures].[*Unit Sales_SEL~SUM] > 0.0),[Measures].[*TOP_Customer Count_SEL~SUM] <= 2)'\n" \
        "SET [*NATIVE_MEMBERS__Time_] AS 'GENERATE([*NATIVE_CJ_SET], {[Time].CURRENTMEMBER})'\n" \
        "SET [*NATIVE_MEMBERS__Gender_] AS 'GENERATE([*NATIVE_CJ_SET], {[Gender].CURRENTMEMBER})'\n" \
        "SET [*BASE_MEMBERS__Measures_] AS '{[Measures].[*FORMATTED_MEASURE_0]}'\n" \
        "SET [*BASE_MEMBERS__Time_] AS '{[Time].[1997].[Q2].[4],[Time].[1997].[Q1].[2],[Time].[1997].[Q1].[1]," \
        "[Time].[1997].[Q1].[3]}'\n" \
        "SET [*CJ_SLICER_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Time].CURRENTMEMBER)})'\n" \
        "SET [*CJ_ROW_AXIS] AS 'GENERATE([*METRIC_CJ_SET], {([Promotion Media].CURRENTMEMBER,[Product]" \
        ".CURRENTMEMBER,[Gender].CURRENTMEMBER)})'\n" \
        "SET [*BASE_MEMBERS__Promotion Media_] AS '[Promotion Media].[Media Type].MEMBERS'\n" \
        "SET [*BASE_MEMBERS__Product_] AS '{[Product].[Food].[Deli].[Meat].[Deli Meats].[American],[Product]" \
        ".[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best],[Product].[Food].[Frozen Foods].[Breakfast " \
        "Foods].[Pancake Mix].[Big Time]}'\n" \
        "SET [*SORTED_ROW_AXIS] AS 'ORDER([*CJ_ROW_AXIS],[Promotion Media].CURRENTMEMBER.ORDERKEY,BASC,[Product]" \
        ".CURRENTMEMBER.ORDERKEY,BASC,ANCESTOR([Product].CURRENTMEMBER,[Product].[Product Subcategory]).ORDERKEY," \
        "BASC,[Gender].CURRENTMEMBER.ORDERKEY,BASC)'\n" \
        "SET [*BASE_MEMBERS__Gender_] AS '{[Gender].[F]}'\n" \
        "MEMBER [Gender].[*CTX_MEMBER_SEL~SUM] AS 'SUM([*NATIVE_MEMBERS__Gender_])', SOLVE_ORDER=98\n" \
        "MEMBER [Measures].[*FORMATTED_MEASURE_0] AS '[Measures].[Unit Sales]', FORMAT_STRING = 'Standard', " \
        "SOLVE_ORDER=500\n" \
        "MEMBER [Measures].[*Store Cost_SEL~SUM] AS '([Measures].[Store Cost],[Promotion Media].CURRENTMEMBER," \
        "[Product].CURRENTMEMBER,[Gender].[*CTX_MEMBER_SEL~SUM],[Time].[*CTX_MEMBER_SEL~AGG])', SOLVE_ORDER=400\n" \
        "MEMBER [Measures].[*TOP_Customer Count_SEL~SUM] AS 'RANK([Product].CURRENTMEMBER,ORDER(FILTER(GENERATE" \
        "(EXISTS([*NATIVE_CJ_SET], {([Promotion Media].CURRENTMEMBER)}),{[Product].CURRENTMEMBER}),[Measures]" \
        ".[*Store Cost_SEL~SUM] > 0.0 AND [Measures].[*Unit Sales_SEL~SUM] > 0.0),([Measures].[Customer Count]," \
        "[Promotion Media].CURRENTMEMBER,[Gender].[*CTX_MEMBER_SEL~SUM],[Time].[*CTX_MEMBER_SEL~AGG]),BDESC))', " \
        "SOLVE_ORDER=400\n" \
        "MEMBER [Measures].[*Unit Sales_SEL~SUM] AS '([Measures].[Unit Sales],[Promotion Media].CURRENTMEMBER," \
        "[Product].CURRENTMEMBER,[Gender].[*CTX_MEMBER_SEL~SUM],[Time].[*CTX_MEMBER_SEL~AGG])', SOLVE_ORDER=400\n" \
        "MEMBER [Time].[*CTX_MEMBER_SEL~AGG] AS 'AGGREGATE([*NATIVE_MEMBERS__Time_])', SOLVE_ORDER=-301\n" \
        "SELECT\n" \
        "[*BASE_MEMBERS__Measures_] ON COLUMNS\n" \
        ",NON EMPTY\n" \
        "[*SORTED_ROW_AXIS] ON ROWS\n" \
        "FROM [Sales]\n" \
        "WHERE ([*CJ_SLICER_AXIS])",
        "Axis #0:\n" \
        "{[Time].[1997].[Q1].[2]}\n" \
        "{[Time].[1997].[Q1].[3]}\n" \
        "{[Time].[1997].[Q2].[4]}\n" \
        "{[Time].[1997].[Q1].[1]}\n" \
        "Axis #1:\n" \
        "{[Measures].[*FORMATTED_MEASURE_0]}\n" \
        "Axis #2:\n" \
        "{[Promotion Media].[Daily Paper], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[Daily Paper], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best], " \
        "[Gender].[F]}\n" \
        "{[Promotion Media].[Daily Paper, Radio], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender]" \
        ".[F]}\n" \
        "{[Promotion Media].[Daily Paper, Radio], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix]" \
        ".[Big Time], [Gender].[F]}\n" \
        "{[Promotion Media].[Daily Paper, Radio, TV], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], " \
        "[Gender].[F]}\n" \
        "{[Promotion Media].[In-Store Coupon], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender]" \
        ".[F]}\n" \
        "{[Promotion Media].[In-Store Coupon], [Product].[Food].[Frozen Foods].[Breakfast Foods].[Pancake Mix].[Big" \
        " Time], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[No Media], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best], " \
        "[Gender].[F]}\n" \
        "{[Promotion Media].[Product Attachment], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender]" \
        ".[F]}\n" \
        "{[Promotion Media].[Street Handout], [Product].[Food].[Deli].[Meat].[Deli Meats].[American], [Gender].[F]}\n" \
        "{[Promotion Media].[Street Handout], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB Best]," \
        " [Gender].[F]}\n" \
        "{[Promotion Media].[Sunday Paper, Radio], [Product].[Drink].[Beverages].[Hot Beverages].[Chocolate].[BBB " \
        "Best], [Gender].[F]}\n" \
        "Row #0: 2\n" \
        "Row #1: 3\n" \
        "Row #2: 6\n" \
        "Row #3: 5\n" \
        "Row #4: 4\n" \
        "Row #5: 3\n" \
        "Row #6: 3\n" \
        "Row #7: 69\n" \
        "Row #8: 17\n" \
        "Row #9: 4\n" \
        "Row #10: 5\n" \
        "Row #11: 3\n" \
        "Row #12: 3\n"
    end
  end

  # Java: NonEmptyTest#testNonEmptyCrossJoinCalcMember
  it "non empty cross join calc member" do
    assert_query_returns(@olap,
      "WITH \n" \
      "MEMBER Measures.Calc AS '[Measures].[Profit] * 2', SOLVE_ORDER=1000\n" \
      "MEMBER Product.Conditional as 'Iif(Measures.CurrentMember IS Measures.[Calc], " \
      "+ Measures.CurrentMember, null)', SOLVE_ORDER=2000\n" \
      "SET [S2] AS '{[Store].MEMBERS}' \n" \
      "SET [S1] AS 'CROSSJOIN({[Customers].[All Customers]},{Product.Conditional})' \n" \
      "SELECT \n" \
      "NON EMPTY GENERATE({Measures.[Calc]}, CROSSJOIN(HEAD({([Measures].CURRENTMEMBER)}, 1),{[S1]}), ALL) ON AXIS" \
      "(0), NON EMPTY [S2] ON AXIS(1) \n" \
      "FROM [Sales]", <<~RESULT)
      Axis #0:
      {}
      Axis #1:
      {[Measures].[Calc], [Customers].[All Customers], [Product].[Conditional]}
      Axis #2:
      {[Store].[All Stores]}
      {[Store].[USA]}
      {[Store].[USA].[CA]}
      {[Store].[USA].[CA].[Beverly Hills]}
      {[Store].[USA].[CA].[Beverly Hills].[Store 6]}
      {[Store].[USA].[CA].[Los Angeles]}
      {[Store].[USA].[CA].[Los Angeles].[Store 7]}
      {[Store].[USA].[CA].[San Diego]}
      {[Store].[USA].[CA].[San Diego].[Store 24]}
      {[Store].[USA].[CA].[San Francisco]}
      {[Store].[USA].[CA].[San Francisco].[Store 14]}
      {[Store].[USA].[OR]}
      {[Store].[USA].[OR].[Portland]}
      {[Store].[USA].[OR].[Portland].[Store 11]}
      {[Store].[USA].[OR].[Salem]}
      {[Store].[USA].[OR].[Salem].[Store 13]}
      {[Store].[USA].[WA]}
      {[Store].[USA].[WA].[Bellingham]}
      {[Store].[USA].[WA].[Bellingham].[Store 2]}
      {[Store].[USA].[WA].[Bremerton]}
      {[Store].[USA].[WA].[Bremerton].[Store 3]}
      {[Store].[USA].[WA].[Seattle]}
      {[Store].[USA].[WA].[Seattle].[Store 15]}
      {[Store].[USA].[WA].[Spokane]}
      {[Store].[USA].[WA].[Spokane].[Store 16]}
      {[Store].[USA].[WA].[Tacoma]}
      {[Store].[USA].[WA].[Tacoma].[Store 17]}
      {[Store].[USA].[WA].[Walla Walla]}
      {[Store].[USA].[WA].[Walla Walla].[Store 22]}
      {[Store].[USA].[WA].[Yakima]}
      {[Store].[USA].[WA].[Yakima].[Store 23]}
      Row #0: $679,221.79
      Row #1: $679,221.79
      Row #2: $191,274.83
      Row #3: $54,967.60
      Row #4: $54,967.60
      Row #5: $65,547.49
      Row #6: $65,547.49
      Row #7: $65,435.21
      Row #8: $65,435.21
      Row #9: $5,324.53
      Row #10: $5,324.53
      Row #11: $171,009.14
      Row #12: $66,219.69
      Row #13: $66,219.69
      Row #14: $104,789.45
      Row #15: $104,789.45
      Row #16: $316,937.82
      Row #17: $5,685.23
      Row #18: $5,685.23
      Row #19: $63,548.67
      Row #20: $63,548.67
      Row #21: $63,374.53
      Row #22: $63,374.53
      Row #23: $59,677.94
      Row #24: $59,677.94
      Row #25: $89,769.36
      Row #26: $89,769.36
      Row #27: $5,651.26
      Row #28: $5,651.26
      Row #29: $29,230.83
      Row #30: $29,230.83
    RESULT
  end

  # Java: NonEmptyTest#testCrossJoinCalcMember
  it "cross join calc member" do
    assert_query_returns(@olap,
      "WITH \n" \
      "MEMBER Measures.Calc AS '[Measures].[Profit] * 2', SOLVE_ORDER=1000\n" \
      "MEMBER Product.Conditional as 'Iif(Measures.CurrentMember IS Measures.[Calc], " \
      "+ Measures.CurrentMember, null)', SOLVE_ORDER=2000\n" \
      "SET [S2] AS '{[Store].MEMBERS}' \n" \
      "SET [S1] AS 'CROSSJOIN({[Customers].[All Customers]},{Product.Conditional})' \n" \
      "SELECT \n" \
      "GENERATE({Measures.[Calc]}, CROSSJOIN(HEAD({([Measures].CURRENTMEMBER)}, 1),{[S1]}), ALL) ON AXIS" \
      "(0), NON EMPTY [S2] ON AXIS(1) \n" \
      "FROM [Sales]", <<~RESULT)
      Axis #0:
      {}
      Axis #1:
      {[Measures].[Calc], [Customers].[All Customers], [Product].[Conditional]}
      Axis #2:
      {[Store].[All Stores]}
      {[Store].[USA]}
      {[Store].[USA].[CA]}
      {[Store].[USA].[CA].[Beverly Hills]}
      {[Store].[USA].[CA].[Beverly Hills].[Store 6]}
      {[Store].[USA].[CA].[Los Angeles]}
      {[Store].[USA].[CA].[Los Angeles].[Store 7]}
      {[Store].[USA].[CA].[San Diego]}
      {[Store].[USA].[CA].[San Diego].[Store 24]}
      {[Store].[USA].[CA].[San Francisco]}
      {[Store].[USA].[CA].[San Francisco].[Store 14]}
      {[Store].[USA].[OR]}
      {[Store].[USA].[OR].[Portland]}
      {[Store].[USA].[OR].[Portland].[Store 11]}
      {[Store].[USA].[OR].[Salem]}
      {[Store].[USA].[OR].[Salem].[Store 13]}
      {[Store].[USA].[WA]}
      {[Store].[USA].[WA].[Bellingham]}
      {[Store].[USA].[WA].[Bellingham].[Store 2]}
      {[Store].[USA].[WA].[Bremerton]}
      {[Store].[USA].[WA].[Bremerton].[Store 3]}
      {[Store].[USA].[WA].[Seattle]}
      {[Store].[USA].[WA].[Seattle].[Store 15]}
      {[Store].[USA].[WA].[Spokane]}
      {[Store].[USA].[WA].[Spokane].[Store 16]}
      {[Store].[USA].[WA].[Tacoma]}
      {[Store].[USA].[WA].[Tacoma].[Store 17]}
      {[Store].[USA].[WA].[Walla Walla]}
      {[Store].[USA].[WA].[Walla Walla].[Store 22]}
      {[Store].[USA].[WA].[Yakima]}
      {[Store].[USA].[WA].[Yakima].[Store 23]}
      Row #0: $679,221.79
      Row #1: $679,221.79
      Row #2: $191,274.83
      Row #3: $54,967.60
      Row #4: $54,967.60
      Row #5: $65,547.49
      Row #6: $65,547.49
      Row #7: $65,435.21
      Row #8: $65,435.21
      Row #9: $5,324.53
      Row #10: $5,324.53
      Row #11: $171,009.14
      Row #12: $66,219.69
      Row #13: $66,219.69
      Row #14: $104,789.45
      Row #15: $104,789.45
      Row #16: $316,937.82
      Row #17: $5,685.23
      Row #18: $5,685.23
      Row #19: $63,548.67
      Row #20: $63,548.67
      Row #21: $63,374.53
      Row #22: $63,374.53
      Row #23: $59,677.94
      Row #24: $59,677.94
      Row #25: $89,769.36
      Row #26: $89,769.36
      Row #27: $5,651.26
      Row #28: $5,651.26
      Row #29: $29,230.83
      Row #30: $29,230.83
    RESULT
  end
end
