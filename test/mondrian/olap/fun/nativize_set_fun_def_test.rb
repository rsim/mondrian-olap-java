# This software is subject to the terms of the Eclipse Public License v1.0
# Agreement, available at the following URL:
# http://www.eclipse.org/legal/epl-v10.html.
# You must accept the terms of that agreement to use this software.
#
# Copyright (c) 2002-2017 Hitachi Vantara.  All rights reserved.
# Copyright (C) 2026 eazyBI
# All Rights Reserved.

# frozen_string_literal: true

require_relative "../../../test_helper"

# Java: mondrian/olap/fun/NativizeSetFunDefTest.java
describe "NativizeSetFunDef" do
  before(:all) do
    properties = Java::MondrianOlap::MondrianProperties.instance
    @original_properties = {
      EnableNonEmptyOnAllAxis: properties.EnableNonEmptyOnAllAxis.get,
      NativizeMinThreshold: properties.NativizeMinThreshold.get,
      UseAggregates: properties.UseAggregates.get,
      ReadAggregates: properties.ReadAggregates.get,
      EnableNativeCrossJoin: properties.EnableNativeCrossJoin.get,
      SsasCompatibleNaming: properties.SsasCompatibleNaming.get
    }
    # SSAS-compatible naming causes <dimension>.<level>.members to be
    # interpreted as <dimension>.<hierarchy>.members, and that happens a
    # lot in this test.
    properties.EnableNonEmptyOnAllAxis.set(true)
    properties.NativizeMinThreshold.set(0)
    properties.UseAggregates.set(false)
    properties.ReadAggregates.set(false)
    properties.EnableNativeCrossJoin.set(true)
    properties.SsasCompatibleNaming.set(false)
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
    # The schema of @olap was loaded with the properties of this file.
    Mondrian::OLAP::Connection.flush_schema_cache
  end

  # -- Core check methods matching BatchTestCase behavior --

  def remove_nativize(mdx)
    result = mdx.gsub(/NativizeSet/i, '')
    refute_equal mdx, result, "Query should use NativizeSet"
    result
  end

  # Matches Java NativizeSetFunDefTest.checkNotNative: the query without
  # NativizeSet gives the expected result.
  def check_not_nativized(mdx)
    expected = @olap.execute(remove_nativize(mdx))
    check_not_native(row_count_of(expected), mdx, format_result(expected))
  end

  # Matches Java NativizeSetFunDefTest.checkNative: the query without
  # NativizeSet gives the expected result.
  def check_nativized(mdx)
    expected = @olap.execute(remove_nativize(mdx))
    check_native(0, row_count_of(expected), mdx, format_result(expected))
  end

  # Parse MDX query and compare the toString() output to verify query rewriting.
  def assert_query_is_rewritten(query, expected_query, olap: @olap)
    connection = olap.raw_mondrian_connection
    statement = connection.getInternalStatement
    begin
      execution = Java::MondrianServer::Execution.new(statement, 0)
      actual = Java::MondrianServer::Locus.execute(execution, "NativizeSetFunDefTest") do
        connection.parseQuery(query).toString
      end
    ensure
      statement.close
    end
    actual = actual.gsub("\r\n", "\n")
    assert_equal expected_query, actual
  end

  # Java: NativizeSetFunDefTest#testIsNoOpWithAggregatesTablesOn
  it "is no-op with aggregates tables on" do
    with_properties(UseAggregates: true) do
      check_not_nativized(
        "with  member [gender].[agg] as" \
        "  'aggregate({[gender].[gender].members},[measures].[unit sales])'" \
        "select NativizeSet(CrossJoin( " \
        "{gender.gender.members, gender.agg}, " \
        "{[marital status].[marital status].members}" \
        ")) on 0 from sales")
    end
  end

  # Java: NativizeSetFunDefTest#testLevelHierarchyHighCardinality
  it "level hierarchy high cardinality is native" do
    # The cardinality for the hierarchy looks like this:
    #    Year: 2 (level * gender cardinality:2)
    #    Quarter: 16 (level * gender cardinality:2)
    #    Month: 48 (level * gender cardinality:2)
    with_properties(NativizeMinThreshold: 17) do
      check_nativized(
        "select NativizeSet(" \
        "CrossJoin( " \
        "gender.gender.members, " \
        "CrossJoin(" \
        "{ measures.[unit sales] }, " \
        "[Time].[Month].members" \
        "))) on 0" \
        " from sales")
    end
  end

  # Java: NativizeSetFunDefTest#testLevelHierarchyLowCardinality
  it "level hierarchy low cardinality is not native" do
    with_properties(NativizeMinThreshold: 50) do
      check_not_nativized(
        "select NativizeSet(" \
        "CrossJoin( " \
        "gender.gender.members, " \
        "CrossJoin(" \
        "{ measures.[unit sales] }, " \
        "[Time].[Month].members" \
        "))) on 0" \
        " from sales")
    end
  end

  # Java: NativizeSetFunDefTest#testNamedSetLowCardinality
  it "named set low cardinality is not native" do
    with_properties(NativizeMinThreshold: 2147483647) do
      check_not_nativized(
        "with " \
        "set [levelMembers] as 'crossjoin( gender.gender.members, " \
        "[marital status].[marital status].members) '" \
        "select  nativizeSet([levelMembers]) on 0 " \
        "from [warehouse and sales]")
    end
  end

  # Java: NativizeSetFunDefTest#testCrossjoinWithNamedSetLowCardinality
  it "crossjoin with named set low cardinality is not native" do
    with_properties(NativizeMinThreshold: 2147483647) do
      check_not_nativized(
        "with " \
        "set [genderMembers] as 'gender.gender.members'" \
        "set [maritalMembers] as '[marital status].[marital status].members'" \
        "set [levelMembers] as 'crossjoin( [genderMembers],[maritalMembers]) '" \
        "select  nativizeSet([levelMembers]) on 0 " \
        "from [warehouse and sales]")
    end
  end

  # Java: NativizeSetFunDefTest#testMeasureInCrossJoinWithTwoDimensions
  it "measure in crossjoin with two dimensions" do
    check_nativized(
      "select NativizeSet(" \
      "CrossJoin( " \
      "gender.gender.members, " \
      "CrossJoin(" \
      "{ measures.[unit sales] }, " \
      "[marital status].[marital status].members" \
      "))) on 0 " \
      "from sales")
  end

  # Java: NativizeSetFunDefTest#testNativeResultLimitAtZero
  it "native result limit at zero (effectively no limit)" do
    # This query will return exactly 6 rows:
    # {Female,Male,Agg}x{Married,Single}
    mdx =
      "with  member [gender].[agg] as" \
      "  'aggregate({[gender].[gender].members},[measures].[unit sales])'" \
      "select NativizeSet(CrossJoin( " \
      "{gender.gender.members, gender.agg}, " \
      "{[marital status].[marital status].members}" \
      ")) on 0 from sales"
    with_properties(NativizeMaxResults: 0) do
      check_nativized(mdx)
    end
  end

  # Java: NativizeSetFunDefTest#testNativeResultLimitBeforeMerge
  it "native result limit before merge raises exception" do
    mdx =
      "with  member [gender].[agg] as" \
      "  'aggregate({[gender].[gender].members},[measures].[unit sales])'" \
      "select NativizeSet(CrossJoin( " \
      "{gender.gender.members, gender.agg}, " \
      "{[marital status].[marital status].members}" \
      ")) on 0 from sales"

    # Set limit to exact size of result
    with_properties(NativizeMaxResults: 6) do
      check_nativized(mdx)
    end

    # The native list doesn't contain the calculated members,
    # so it will have 4 rows. Setting the limit to 3 means
    # that the exception will be thrown before calculated
    # members are merged into the result.
    with_properties(NativizeMaxResults: 3) do
      error = assert_raises(Mondrian::OLAP::Error) { @olap.execute(mdx) }
      assert_kind_of Java::MondrianOlap::ResourceLimitExceededException, error.root_cause
    end
  end

  # Java: NativizeSetFunDefTest#testNativeResultLimitDuringMerge
  it "native result limit during merge raises exception" do
    mdx =
      "with  member [gender].[agg] as" \
      "  'aggregate({[gender].[gender].members},[measures].[unit sales])'" \
      "select NativizeSet(CrossJoin( " \
      "{gender.gender.members, gender.agg}, " \
      "{[marital status].[marital status].members}" \
      ")) on 0 from sales"

    with_properties(NativizeMaxResults: 6) do
      check_nativized(mdx)
    end

    # The native list doesn't contain the calculated members,
    # so setting the limit to 5 means the exception won't be
    # thrown until calculated members are merged into the result.
    with_properties(NativizeMaxResults: 5) do
      error = assert_raises(Mondrian::OLAP::Error) { @olap.execute(mdx) }
      assert_kind_of Java::MondrianOlap::ResourceLimitExceededException, error.root_cause
    end
  end

  # Java: NativizeSetFunDefTest#testMeasureAndDimensionInCrossJoin
  it "measure and dimension in crossjoin" do
    # There's no crossjoin left after the measure is set aside,
    # so it's not even a candidate for native evaluation.
    check_not_nativized(
      "select NativizeSet(" \
      "CrossJoin(" \
      "{ measures.[unit sales] }, " \
      "[marital status].[marital status].members" \
      ")) on 0" \
      " from sales")
  end

  # Java: NativizeSetFunDefTest#testDimensionAndMeasureInCrossJoin
  it "dimension and measure in crossjoin" do
    check_not_nativized(
      "select NativizeSet(" \
      "CrossJoin(" \
      "[marital status].[marital status].members, " \
      "{ measures.[unit sales] }" \
      ")) on 0" \
      " from sales")
  end

  # Java: NativizeSetFunDefTest#testAllByAll
  it "all by all" do
    check_not_nativized(
      "select NativizeSet(" \
      "CrossJoin(" \
      "{ [gender].[all gender] }, " \
      "{ [marital status].[all marital status] } " \
      ")) on 0" \
      " from sales")
  end

  # Java: NativizeSetFunDefTest#testAllByAllByAll
  it "all by all by all" do
    check_not_nativized(
      "select NativizeSet(" \
      "CrossJoin(" \
      "{ [product].[all products] }, " \
      "CrossJoin(" \
      "{ [gender].[all gender] }, " \
      "{ [marital status].[all marital status] } " \
      "))) on 0" \
      " from sales")
  end

  # Java: NativizeSetFunDefTest#testNativizeTwoAxes
  it "nativize two axes" do
    mdx =
      "select " \
      "NativizeSet(" \
      "CrossJoin(" \
      "{ [gender].[gender].members }, " \
      "{ [marital status].[marital status].members } " \
      ")) on 0," \
      "NativizeSet(" \
      "CrossJoin(" \
      "{ [measures].[unit sales] }, " \
      "{ [Education Level].[Education Level].members } " \
      ")) on 1" \
      " from [warehouse and sales]"

    # setUp sets threshold at zero, so should always be native if possible.
    check_nativized(mdx)

    # Set the threshold high; same mdx should no longer be natively evaluated.
    with_properties(NativizeMinThreshold: 200000) do
      check_not_nativized(mdx)
    end
  end

  # Java: NativizeSetFunDefTest#testCurrentMemberAsFunArg
  it "current member as fun arg" do
    # Having a member of the measures dimension as a function
    # argument will normally disable native evaluation but
    # there is a special case in FunUtil.checkNativeCompatible
    # which allows currentmember
    check_nativized(
      "with " \
      "member [gender].[x] " \
      "   as 'iif (measures.currentmember is measures.[unit sales], " \
      "       Aggregate(gender.gender.members), 101010)' " \
      "select " \
      "NativizeSet(" \
      "crossjoin(" \
      "{time.year.members}, " \
      "crossjoin(" \
      "{gender.x}," \
      "[marital status].[marital status].members" \
      "))) " \
      "on axis(0) " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testOnlyMeasureIsLiteral
  # The Java test expects no native evaluation, because the literal measure
  # has no stored measure, so upstream finds no base cube in the virtual cube.
  # This fork uses the default measure of the cube in that case
  # (SqlContextConstraint#findVirtualCubeBaseCubes), so the set is native.
  it "only measure is literal" do
    check_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] as '1', solve_order = 65535 " \
      "select NativizeSet(CrossJoin(" \
      "   [marital status].[marital status].members, " \
      "   [gender].[gender].members " \
      ")) on 1, " \
      "{ [measures].[cog_oqp_int_t1] } " \
      "on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testTwoLiteralMeasuresAndUnitAndStoreSales
  it "two literal measures and unit and store sales" do
    # Should be natively evaluated because the unit sales
    # measure will bring in a base cube.
    check_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] as '1', solve_order = 65535 " \
      "member [measures].[cog_oqp_int_t2] as '2', solve_order = 65535 " \
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    ))" \
      "on 1, " \
      "{ " \
      "   { [measures].[cog_oqp_int_t1] }, " \
      "   { [measures].[unit sales] }, " \
      "   { [measures].[cog_oqp_int_t2] }, " \
      "   { [measures].[store sales] } " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testLiteralMeasuresWithinParentheses
  it "literal measures within parentheses" do
    # The extra parens around the reference to the calculated member should
    # no longer cause native evaluation to be abandoned.
    check_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] as '1', solve_order = 65535 " \
      "member [measures].[cog_oqp_int_t2] as '2', solve_order = 65535 " \
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    ))" \
      "on 1, " \
      "{ " \
      "   { ((( [measures].[cog_oqp_int_t1] ))) }, " \
      "   { [measures].[unit sales] }, " \
      "   { ( [measures].[cog_oqp_int_t2] ) }, " \
      "   { [measures].[store sales] } " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testIsEmptyOnMeasures
  it "isEmpty on measures" do
    # isEmpty doesn't pose a problem for native evaluation.
    check_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] " \
      "   as 'iif( isEmpty( measures.[unit sales]), 1010,2020)', solve_order = 65535 " \
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    ))" \
      "on 1, " \
      "{ " \
      "   { [measures].[cog_oqp_int_t1] }, " \
      "   { [measures].[unit sales] } " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testLagOnMeasures
  it "lag on measures is not native" do
    # Lag function is NOT compatible with native.
    check_not_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] " \
      "   as 'measures.[store sales].lag(1)', solve_order = 65535 " \
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    ))" \
      "on 1, " \
      "{ " \
      "   { [measures].[cog_oqp_int_t1] }, " \
      "   { [measures].[unit sales] }, " \
      "   { [measures].[store sales] } " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testLagOnMeasuresWithinParentheses
  it "lag on measures within parentheses is not native" do
    # Lag function disables native eval even when buried in layers of parentheses.
    check_not_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] " \
      "   as 'measures.[store sales].lag(1)', solve_order = 65535 " \
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    ))" \
      "on 1, " \
      "{ " \
      "   { ((( [measures].[cog_oqp_int_t1] ))) }, " \
      "   { [measures].[unit sales] }, " \
      "   { [measures].[store sales] } " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testRangeOfMeasures
  it "range of measures is not native" do
    # Range of measures is NOT compatible with native.
    check_not_nativized(
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    ))" \
      "on 1, " \
      "{ " \
      "    measures.[unit sales] : measures.[store sales]  " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testOrderOnMeasures
  it "order on measures is native" do
    # Order function should be compatible with native.
    check_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] " \
      " as 'aggregate(order({measures.[store sales]}, measures.[store sales]), " \
      "measures.[store sales])', solve_order = 65535 " \
      "select " \
      "   NativizeSet(CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "   ))" \
      "on 1, " \
      "{ " \
      "   measures.[cog_oqp_int_t1]," \
      "   measures.[unit sales]" \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testLiteralMeasureAndUnitSalesUsingSet
  it "literal measure and unit sales using set" do
    check_nativized(
      "with " \
      "member [measures].[cog_oqp_int_t1] as '1', solve_order = 65535 " \
      "member [measures].[cog_oqp_int_t2] as '2', solve_order = 65535 " \
      "set [cog_oqp_int_s1] as " \
      "   'CrossJoin(" \
      "      [marital status].[marital status].members, " \
      "      [gender].[gender].members " \
      "    )'" \
      "select " \
      "   NativizeSet([cog_oqp_int_s1])" \
      "on 1, " \
      "{ " \
      "   [measures].[cog_oqp_int_t1], " \
      "   [measures].[unit sales], " \
      "   [measures].[cog_oqp_int_t1], " \
      "   [measures].[store sales] " \
      "} " \
      " on 0 " \
      "from [warehouse and sales]")
  end

  # Java: NativizeSetFunDefTest#testNoSubstitutionsArityOne
  it "no substitutions arity one" do
    # no crossjoin, so not native
    check_not_nativized(
      "SELECT NativizeSet({Gender.F, Gender.M}) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNoSubstitutionsArityTwo
  it "no substitutions arity two" do
    check_not_nativized(
      "SELECT NativizeSet(CrossJoin(" \
      "{Gender.F, Gender.M}, " \
      "{ [Marital Status].M } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testExplicitCurrentMonth
  it "explicit current month" do
    check_nativized(
      "SELECT NativizeSet(CrossJoin( " \
      "   { [Time].[Month].currentmember }, " \
      "   Gender.Gender.members )) " \
      "on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testAcceptsAllDimensionMembersSetAsInput
  it "accepts all dimension members set as input" do
    # no crossjoin, so not native
    check_not_nativized(
      "SELECT NativizeSet({[Marital Status].[Marital Status].members})" \
      " on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testAcceptsCrossJoinAsInput
  it "accepts crossjoin as input" do
    check_nativized(
      "SELECT NativizeSet( CrossJoin({ Gender.F, Gender.M }, " \
      "{[Marital Status].[Marital Status].members})) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testRedundantEnumMembersFirst
  it "redundant enum members first" do
    # In the enumerated marital status values { M, S, S }
    # the second S is clearly redundant, but should be
    # included in the result nonetheless.
    check_nativized(
      "SELECT NativizeSet( CrossJoin(" \
      "{ { [Marital Status].M, [Marital Status].S }, " \
      "  { [Marital Status].S } " \
      "}," \
      "CrossJoin( " \
      "{ gender.gender.members }, " \
      "{ time.quarter.members } " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testRedundantEnumMembersMiddle
  it "redundant enum members middle" do
    check_nativized(
      "SELECT NativizeSet( CrossJoin(" \
      "{  [Marital Status].[Marital Status].members }," \
      "CrossJoin( " \
      "{ { gender.F, gender.M , gender.M}, " \
      "  { gender.M } " \
      "}, " \
      "{ time.quarter.members } " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testRedundantEnumMembersLast
  it "redundant enum members last" do
    check_nativized(
      "SELECT NativizeSet( CrossJoin(" \
      "{  [Marital Status].[Marital Status].members }," \
      "CrossJoin( " \
      "{ gender.gender.members }, " \
      "{ { time.[1997].Q1, time.[1997].Q2 }, " \
      "  { time.[1997].Q2 } " \
      "} " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testRedundantLevelMembersFirst
  it "redundant level members first" do
    check_nativized(
      "SELECT NativizeSet( CrossJoin(" \
      "{  [Marital Status].[Marital Status].members, " \
      "   { [Marital Status].[Marital Status].members } " \
      "}," \
      "CrossJoin( " \
      "{ gender.gender.members }, " \
      "{ time.quarter.members } " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testRedundantLevelMembersMiddle
  it "redundant level members middle" do
    check_nativized(
      "SELECT NativizeSet( CrossJoin(" \
      "{  [Marital Status].[Marital Status].members }," \
      "CrossJoin( " \
      "{ gender.gender.members, " \
      "  { gender.gender.members } " \
      "}, " \
      "{ time.quarter.members } " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testRedundantLevelMembersLast
  it "redundant level members last" do
    check_nativized(
      "SELECT NativizeSet( CrossJoin(" \
      "{  [Marital Status].[Marital Status].members }," \
      "CrossJoin( " \
      "{ gender.gender.members }, " \
      "{ time.quarter.members, " \
      "  { time.quarter.members } " \
      "} " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNonEmptyNestedCrossJoins
  it "non empty nested crossjoins" do
    check_nativized(
      "SELECT " \
      "NativizeSet(CrossJoin(" \
      "{ Gender.F, Gender.M }, " \
      "CrossJoin(" \
      "{ [Marital Status].[Marital Status].members }, " \
      "CrossJoin(" \
      "{ [Store].[All Stores].[USA].[CA], [Store].[All Stores].[USA].[OR] }, " \
      "{ [Education Level].[Education Level].members } " \
      ")))" \
      ") on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testLevelMembersAndAll
  it "level members and all" do
    check_nativized(
      "select NativizeSet (" \
      "crossjoin( " \
      "  { gender.gender.members, gender.[all gender] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testCrossJoinArgInNestedBraces
  it "crossjoin arg in nested braces" do
    check_nativized(
      "select NativizeSet (" \
      "crossjoin( " \
      "  { { gender.gender.members } }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testLevelMembersAndAllWhereOrderMatters
  it "level members and all where order matters" do
    check_nativized(
      "select NativizeSet (" \
      "crossjoin( " \
      "  { gender.gender.members, gender.[all gender] }, " \
      "  { [marital status].S, [marital status].M } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testEnumMembersAndAll
  it "enum members and all" do
    check_nativized(
      "select NativizeSet (" \
      "crossjoin( " \
      "  { gender.F, gender.M, gender.[all gender] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNativizeWithASetAtTopLevel
  it "nativize with a set at top level" do
    check_nativized(
      "WITH" \
      "  MEMBER [Gender].[umg1] AS " \
      "  '([Gender].[gender agg], [Measures].[Unit Sales])', SOLVE_ORDER = 8 " \
      "  MEMBER [Gender].[gender agg] AS" \
      "  'AGGREGATE({[Gender].[Gender].MEMBERS},[Measures].[Unit Sales])', SOLVE_ORDER = 8 " \
      " MEMBER [Marital Status].[umg2] AS " \
      " '([Marital Status].[marital agg], [Measures].[Unit Sales])', SOLVE_ORDER = 4 " \
      " MEMBER [Marital Status].[marital agg] AS " \
      "  'AGGREGATE({[Marital Status].[Marital Status].MEMBERS},[Measures].[Unit Sales])', SOLVE_ORDER = 4 " \
      " SET [s2] AS " \
      "  'CROSSJOIN({[Marital Status].[Marital Status].MEMBERS}, {{[Gender].[Gender].MEMBERS}, {[Gender].[umg1]}})' " \
      " SET [s1] AS " \
      "  'CROSSJOIN({[Marital Status].[umg2]}, {[Gender].DEFAULTMEMBER})' " \
      " SELECT " \
      "  NativizeSet({[Measures].[Unit Sales]}) DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(0), " \
      "  NativizeSet({[s2],[s1]}) " \
      " DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(1)" \
      " FROM [Sales]  CELL PROPERTIES VALUE, FORMAT_STRING")
  end

  # Java: NativizeSetFunDefTest#testNativizeWithASetAtTopLevel3Levels
  it "nativize with a set at top level 3 levels" do
    check_nativized(
      "WITH\n" \
      "MEMBER [Gender].[COG_OQP_INT_umg2] AS 'IIF([Measures].CURRENTMEMBER IS [Measures].[Unit Sales], " \
      "([Gender].[COG_OQP_INT_m5], [Measures].[Unit Sales]), " \
      "AGGREGATE({[Gender].[Gender].MEMBERS}))', SOLVE_ORDER = 8\n" \
      "MEMBER [Gender].[COG_OQP_INT_m5] AS " \
      "'AGGREGATE({[Gender].[Gender].MEMBERS}, [Measures].[Unit Sales])', SOLVE_ORDER = 8\n" \
      "MEMBER [Store Type].[COG_OQP_INT_umg1] AS " \
      "'IIF([Measures].CURRENTMEMBER IS [Measures].[Unit Sales], " \
      "([Store Type].[COG_OQP_INT_m4], [Measures].[Unit Sales]), " \
      "AGGREGATE({[Store Type].[Store Type].MEMBERS}))', SOLVE_ORDER = 12\n" \
      "MEMBER [Store Type].[COG_OQP_INT_m4] AS " \
      "'AGGREGATE({[Store Type].[Store Type].MEMBERS}, [Measures].[Unit Sales])', SOLVE_ORDER = 12\n" \
      "MEMBER [Marital Status].[COG_OQP_INT_umg3] AS " \
      "'IIF([Measures].CURRENTMEMBER IS [Measures].[Unit Sales], " \
      "([Marital Status].[COG_OQP_INT_m6], [Measures].[Unit Sales]), " \
      "AGGREGATE({[Marital Status].[Marital Status].MEMBERS}))', SOLVE_ORDER = 4\n" \
      "MEMBER [Marital Status].[COG_OQP_INT_m6] AS " \
      "'AGGREGATE({[Marital Status].[Marital Status].MEMBERS}, [Measures].[Unit Sales])', SOLVE_ORDER = 4\n" \
      "SET [COG_OQP_INT_s5] AS 'CROSSJOIN({[Marital Status].[Marital Status].MEMBERS}, {[COG_OQP_INT_s4], [COG_OQP_INT_s3]})'\n" \
      "SET [COG_OQP_INT_s4] AS 'CROSSJOIN({[Gender].[Gender].MEMBERS}, {{[Store Type].[Store Type].MEMBERS}, " \
      "{[Store Type].[COG_OQP_INT_umg1]}})'\n" \
      "SET [COG_OQP_INT_s3] AS 'CROSSJOIN({[Gender].[COG_OQP_INT_umg2]}, {[Store Type].DEFAULTMEMBER})'\n" \
      "SET [COG_OQP_INT_s2] AS 'CROSSJOIN({[Marital Status].[COG_OQP_INT_umg3]}, [COG_OQP_INT_s1])'\n" \
      "SET [COG_OQP_INT_s1] AS 'CROSSJOIN({[Gender].DEFAULTMEMBER}, {[Store Type].DEFAULTMEMBER})' \n" \
      "SELECT {[Measures].[Unit Sales]} " \
      "DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(0), \n" \
      "NativizeSet({[COG_OQP_INT_s5], [COG_OQP_INT_s2]}) " \
      "DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(1)\n" \
      "FROM [Sales]  CELL PROPERTIES VALUE, FORMAT_STRING\n")
  end

  # Java: NativizeSetFunDefTest#testNativizeWithASetAtTopLevel2
  it "nativize with a set at top level 2" do
    check_nativized(
      "WITH" \
      "  MEMBER [Gender].[umg1] AS " \
      "  '([Gender].[gender agg], [Measures].[Unit Sales])', SOLVE_ORDER = 8 " \
      "  MEMBER [Gender].[gender agg] AS" \
      "  'AGGREGATE({[Gender].[Gender].MEMBERS},[Measures].[Unit Sales])', SOLVE_ORDER = 8 " \
      " MEMBER [Marital Status].[umg2] AS " \
      " '([Marital Status].[marital agg], [Measures].[Unit Sales])', SOLVE_ORDER = 4 " \
      " MEMBER [Marital Status].[marital agg] AS " \
      "  'AGGREGATE({[Marital Status].[Marital Status].MEMBERS},[Measures].[Unit Sales])', SOLVE_ORDER = 4 " \
      " SET [s2] AS " \
      "  'CROSSJOIN({{[Marital Status].[Marital Status].MEMBERS},{[Marital Status].[umg2]}}, " \
      "{{[Gender].[Gender].MEMBERS}, {[Gender].[umg1]}})' " \
      " SET [s1] AS " \
      "  'CROSSJOIN({[Marital Status].[umg2]}, {[Gender].DEFAULTMEMBER})' " \
      " SELECT " \
      "  NativizeSet({[Measures].[Unit Sales]}) " \
      "DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(0), " \
      "  NativizeSet({[s2]}) " \
      " DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(1)" \
      " FROM [Sales]  CELL PROPERTIES VALUE, FORMAT_STRING")
  end

  # Java: NativizeSetFunDefTest#testGenderMembersAndAggByMaritalStatus
  it "gender members and agg by marital status" do
    check_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.gender.members, gender.[agg] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testGenderAggAndMembersByMaritalStatus
  it "gender agg and members by marital status" do
    check_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[agg], gender.gender.members }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testGenderAggAndMembersAndAllByMaritalStatus
  it "gender agg and members and all by marital status" do
    check_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[agg], gender.gender.members, gender.[all gender] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMaritalStatusByGenderMembersAndAgg
  it "marital status by gender members and agg" do
    check_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  [marital status].[marital status].members, " \
      "  { gender.gender.members, gender.[agg] } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMaritalStatusByGenderAggAndMembers
  it "marital status by gender agg and members" do
    check_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  [marital status].[marital status].members, " \
      "  { gender.[agg], gender.gender.members } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testAggWithEnumMembers
  it "agg with enum members" do
    check_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.gender.members, gender.[agg] }, " \
      "  { [marital status].[marital status].[M], [marital status].[marital status].[S] } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testCrossjoinArgWithMultipleElementTypes
  it "crossjoin arg with multiple element types" do
    # Combination of element types: a members function, an
    # explicit enumerated value, an aggregate, and the all level.
    check_nativized(
      "with member [gender].agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "{ time.quarter.members }, " \
      "CrossJoin( " \
      "{ gender.gender.members, gender.F, gender.[agg], gender.[all gender] }, " \
      "{ [marital status].[marital status].members }" \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testProductFamilyMembers
  it "product family members" do
    check_nativized(
      "select non empty NativizeSet(" \
      "crossjoin( " \
      "  [product].[product family].members, " \
      "  { [gender].F } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNestedCrossJoinWhereAllColsHaveNative
  it "nested crossjoin where all cols have native" do
    check_nativized(
      "with " \
      "member gender.agg as 'Aggregate( gender.gender.members )' " \
      "member [marital status].agg as 'Aggregate( [marital status].[marital status].members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[all gender], gender.gender.members, gender.[agg] }, " \
      "  crossjoin(" \
      "  { [marital status].[marital status].members, [marital status].[agg] }," \
      "  [Education Level].[Education Level].members " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNestedCrossJoinWhereFirstColumnNonNative
  it "nested crossjoin where first column non native" do
    check_nativized(
      "with " \
      "member gender.agg as 'Aggregate( gender.gender.members )' " \
      "member [marital status].agg as 'Aggregate( [marital status].[marital status].members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[all gender], gender.[agg] }, " \
      "  crossjoin(" \
      "  { [marital status].[marital status].members, [marital status].[agg] }," \
      "  [Education Level].[Education Level].members " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNestedCrossJoinWhereMiddleColumnNonNative
  it "nested crossjoin where middle column non native" do
    check_nativized(
      "with " \
      "member gender.agg as 'Aggregate( gender.gender.members )' " \
      "member [marital status].agg as 'Aggregate( [marital status].[marital status].members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { [marital status].[marital status].members, [marital status].[agg] }," \
      "  crossjoin(" \
      "  { gender.[all gender], gender.[agg] }, " \
      "  [Education Level].[Education Level].members " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testNestedCrossJoinWhereLastColumnNonNative
  it "nested crossjoin where last column non native" do
    check_nativized(
      "with " \
      "member gender.agg as 'Aggregate( gender.gender.members )' " \
      "member [marital status].agg as 'Aggregate( [marital status].[marital status].members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { [marital status].[marital status].members, [marital status].[agg] }," \
      "  crossjoin(" \
      "  [Education Level].[Education Level].members, " \
      "  { gender.[all gender], gender.[agg] } " \
      "))) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testGenderAggByMaritalStatus
  it "gender agg by marital status is not native" do
    # NativizeSet removes the crossjoin, so not native
    check_not_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[agg] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testGenderAggTwiceByMaritalStatus
  it "gender agg twice by marital status is not native" do
    # NativizeSet removes the crossjoin, so not native
    check_not_nativized(
      "with " \
      "member gender.agg1 as 'Aggregate( { gender.M } )' " \
      "member gender.agg2 as 'Aggregate( { gender.F } )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[agg1], gender.[agg2] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testSameGenderAggTwiceByMaritalStatus
  it "same gender agg twice by marital status is not native" do
    check_not_nativized(
      "with " \
      "member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  { gender.[agg], gender.[agg] }, " \
      "  [marital status].[marital status].members " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMaritalStatusByGenderAgg
  it "marital status by gender agg is not native" do
    check_not_nativized(
      "with member gender.agg as 'Aggregate( gender.gender.members )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  [marital status].[marital status].members, " \
      "  { gender.[agg] } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMaritalStatusByTwoGenderAggs
  it "marital status by two gender aggs is not native" do
    check_not_nativized(
      "with " \
      "member gender.agg1 as 'Aggregate( { gender.M } )' " \
      "member gender.agg2 as 'Aggregate( { gender.F } )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  [marital status].[marital status].members, " \
      "  { gender.[agg1], gender.[agg2] } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMaritalStatusBySameGenderAggTwice
  it "marital status by same gender agg twice is not native" do
    check_not_nativized(
      "with " \
      "member gender.agg as 'Aggregate( { gender.M } )' " \
      "select NativizeSet(" \
      "crossjoin( " \
      "  [marital status].[marital status].members, " \
      "  { gender.[agg], gender.[agg] } " \
      ")) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMultipleLevelsOfSameDimInConcatenatedJoins
  it "multiple levels of same dim in concatenated joins" do
    check_not_nativized(
      "select NativizeSet( {" \
      "CrossJoin(" \
      "  { [Time].[Year].members }," \
      "  { gender.F, gender. M } )," \
      "CrossJoin(" \
      "  { [Time].[Quarter].members }," \
      "  { gender.F, gender. M } )" \
      "} ) on 0 from sales")
  end

  # Java: NativizeSetFunDefTest#testMultipleLevelsOfSameDimInSingleArg
  it "multiple levels of same dim in single arg" do
    # Although it's legal MDX, the RolapNativeSet.checkCrossJoinArg
    # can't deal with an arg that contains multiple .members functions
    # at different levels.
    check_not_nativized(
      "select NativizeSet( {" \
      "CrossJoin(" \
      "  { [Time].[Year].members," \
      "    [Time].[Quarter].members }," \
      "  { gender.F, gender. M } )" \
      "} ) on 0 from sales")
  end

  describe "query rewriting" do
    # Java: NativizeSetFunDefTest#testDoesNoHarmToPlainEnumeratedMembers
    it "does no harm to plain enumerated members" do
      with_properties(EnableNonEmptyOnAllAxis: false) do
        assert_query_is_rewritten(
          "SELECT NativizeSet({Gender.M,Gender.F}) on 0 from sales",
          "select " \
          "NativizeSet({[Gender].[M], [Gender].[F]}) " \
          "ON COLUMNS\n" \
          "from [Sales]\n")
      end
    end

    # Java: NativizeSetFunDefTest#testDoesNoHarmToPlainDotMembers
    it "does no harm to plain dot members" do
      with_properties(EnableNonEmptyOnAllAxis: false) do
        assert_query_is_rewritten(
          "select NativizeSet({[Marital Status].[Marital Status].members}) " \
          "on 0 from sales",
          "select NativizeSet({[Marital Status].[Marital Status].Members}) " \
          "ON COLUMNS\n" \
          "from [Sales]\n")
      end
    end

    # Java: NativizeSetFunDefTest#testTransformsCallToRemoveDotMembersInCrossJoin
    it "transforms call to remove dot members in crossjoin" do
      with_properties(EnableNonEmptyOnAllAxis: false) do
        assert_query_is_rewritten(
          "select NativizeSet(CrossJoin({Gender.M,Gender.F},{[Marital Status].[Marital Status].members})) " \
          "on 0 from sales",
          "with member [Marital Status].[_Nativized_Member_Marital Status_Marital Status_] as '[Marital Status].DefaultMember'\n" \
          "  set [_Nativized_Set_Marital Status_Marital Status_] as " \
          "'{[Marital Status].[_Nativized_Member_Marital Status_Marital Status_]}'\n" \
          "  member [Gender].[_Nativized_Sentinel_Gender_(All)_] as '101010'\n" \
          "  member [Marital Status].[_Nativized_Sentinel_Marital Status_(All)_] as '101010'\n" \
          "select NativizeSet(Crossjoin({[Gender].[M], [Gender].[F]}, " \
          "{[_Nativized_Set_Marital Status_Marital Status_]})) ON COLUMNS\n" \
          "from [Sales]\n")
      end
    end

    # Java: NativizeSetFunDefTest#testTransformsComplexQueryWithGenerateAndAggregate
    it "transforms complex query with generate and aggregate" do
      with_properties(EnableNonEmptyOnAllAxis: false) do
        assert_query_is_rewritten(
          "WITH MEMBER [Product].[COG_OQP_INT_umg1] AS " \
          "'IIF([Measures].CURRENTMEMBER IS [Measures].[Unit Sales], ([Product].[COG_OQP_INT_m2], [Measures].[Unit Sales])," \
          " AGGREGATE({[Product].[Product Name].MEMBERS}))', SOLVE_ORDER = 4 " \
          "MEMBER [Product].[COG_OQP_INT_m2] AS 'AGGREGATE({[Product].[Product Name].MEMBERS}," \
          " [Measures].[Unit Sales])', SOLVE_ORDER = 4 " \
          "SET [COG_OQP_INT_s5] AS 'CROSSJOIN({[Marital Status].[S]}, [COG_OQP_INT_s4])'" \
          " SET [COG_OQP_INT_s4] AS 'CROSSJOIN({[Gender].[F]}, [COG_OQP_INT_s2])'" \
          " SET [COG_OQP_INT_s3] AS 'CROSSJOIN({[Gender].[F]}, {[COG_OQP_INT_s2], [COG_OQP_INT_s1]})' " \
          "SET [COG_OQP_INT_s2] AS 'CROSSJOIN({[Product].[Product Name].MEMBERS}, {[Customers].[Name].MEMBERS})' " \
          "SET [COG_OQP_INT_s1] AS 'CROSSJOIN({[Product].[COG_OQP_INT_umg1]}, {[Customers].DEFAULTMEMBER})' " \
          "SELECT {[Measures].[Unit Sales]} DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(0)," \
          " NativizeSet(GENERATE({[Education Level].[Graduate Degree]}, \n" \
          "CROSSJOIN(HEAD({([Education Level].CURRENTMEMBER)}, IIF(COUNT([COG_OQP_INT_s5], INCLUDEEMPTY) > 0, 1, 0)), " \
          "GENERATE({[Marital Status].[S]}, CROSSJOIN(HEAD({([Marital Status].CURRENTMEMBER)}, " \
          "IIF(COUNT([COG_OQP_INT_s4], INCLUDEEMPTY) > 0, 1, 0)), [COG_OQP_INT_s3]), ALL)), ALL))" \
          " DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON AXIS(1)" \
          " FROM [Sales]  CELL PROPERTIES VALUE, FORMAT_STRING",
          "with member [Product].[COG_OQP_INT_umg1] as " \
          "'IIf(([Measures].CurrentMember IS [Measures].[Unit Sales]), ([Product].[COG_OQP_INT_m2], [Measures].[Unit Sales]), " \
          "Aggregate({[Product].[Product Name].Members}))', SOLVE_ORDER = 4\n" \
          "  member [Product].[COG_OQP_INT_m2] as " \
          "'Aggregate({[Product].[Product Name].Members}, [Measures].[Unit Sales])', SOLVE_ORDER = 4\n" \
          "  set [COG_OQP_INT_s5] as 'Crossjoin({[Marital Status].[S]}, [COG_OQP_INT_s4])'\n" \
          "  set [COG_OQP_INT_s4] as 'Crossjoin({[Gender].[F]}, [COG_OQP_INT_s2])'\n" \
          "  set [COG_OQP_INT_s3] as 'Crossjoin({[Gender].[F]}, {[COG_OQP_INT_s2], [COG_OQP_INT_s1]})'\n" \
          "  set [COG_OQP_INT_s2] as 'Crossjoin({[Product].[Product Name].Members}, {[Customers].[Name].Members})'\n" \
          "  set [COG_OQP_INT_s1] as 'Crossjoin({[Product].[COG_OQP_INT_umg1]}, {[Customers].DefaultMember})'\n" \
          "select {[Measures].[Unit Sales]} DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON COLUMNS,\n" \
          "  NativizeSet(Generate({[Education Level].[Graduate Degree]}, " \
          "Crossjoin(Head({[Education Level].CurrentMember}, IIf((Count([COG_OQP_INT_s5], INCLUDEEMPTY) > 0), 1, 0)), " \
          "Generate({[Marital Status].[S]}, " \
          "Crossjoin(Head({[Marital Status].CurrentMember}, " \
          "IIf((Count([COG_OQP_INT_s4], INCLUDEEMPTY) > 0), 1, 0)), [COG_OQP_INT_s3]), ALL)), ALL)) " \
          "DIMENSION PROPERTIES PARENT_LEVEL, CHILDREN_CARDINALITY, PARENT_UNIQUE_NAME ON ROWS\n" \
          "from [Sales]\n")
      end
    end

    # Java: NativizeSetFunDefTest#testMultipleHierarchySsasTrue
    it "multiple hierarchy SSAS true" do
      with_properties(SsasCompatibleNaming: true, EnableNonEmptyOnAllAxis: false) do
        # Use fresh connection -- unique names are baked in when schema is
        # loaded, depending the SSAS setting at that time.
        Mondrian::OLAP::Connection.flush_schema_cache
        olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS)
        begin
          assert_query_is_rewritten(
            "select nativizeSet(crossjoin(time.[week].members, { gender.m })) on 0 " \
            "from sales",
            "with member [Time].[Weekly].[_Nativized_Member_Time_Weekly_Week_] as '[Time].[Weekly].DefaultMember'\n" \
            "  set [_Nativized_Set_Time_Weekly_Week_] as '{[Time].[Weekly].[_Nativized_Member_Time_Weekly_Week_]}'\n" \
            "  member [Time].[_Nativized_Sentinel_Time_Year_] as '101010'\n" \
            "  member [Gender].[_Nativized_Sentinel_Gender_(All)_] as '101010'\n" \
            "select NativizeSet(Crossjoin([_Nativized_Set_Time_Weekly_Week_], {[Gender].[M]})) ON COLUMNS\n" \
            "from [Sales]\n",
            olap: olap)
        ensure
          olap.close
          Mondrian::OLAP::Connection.flush_schema_cache
        end
      end
    end

    # Java: NativizeSetFunDefTest#testMultipleHierarchySsasFalse
    it "multiple hierarchy SSAS false" do
      with_properties(SsasCompatibleNaming: false, EnableNonEmptyOnAllAxis: false) do
        assert_query_is_rewritten(
          "select nativizeSet(crossjoin( [time.weekly].week.members, { gender.m })) on 0 " \
          "from sales",
          "with member [Time].[_Nativized_Member_Time_Weekly_Week_] as '[Time].DefaultMember'\n" \
          "  set [_Nativized_Set_Time_Weekly_Week_] as '{[Time].[_Nativized_Member_Time_Weekly_Week_]}'\n" \
          "  member [Time].[_Nativized_Sentinel_Time_Year_] as '101010'\n" \
          "  member [Gender].[_Nativized_Sentinel_Gender_(All)_] as '101010'\n" \
          "select NativizeSet(Crossjoin([_Nativized_Set_Time_Weekly_Week_], {[Gender].[M]})) ON COLUMNS\n" \
          "from [Sales]\n")
      end
    end

    # Java: NativizeSetFunDefTest#testTopCountDoesNotGetTransformed
    it "TopCount does not get transformed" do
      assert_query_is_rewritten(
        "select " \
        "   NativizeSet(Crossjoin([Gender].[Gender].members," \
        "TopCount({[Marital Status].[Marital Status].members},1,[Measures].[Unit Sales]))" \
        " ) on 0," \
        "{[Measures].[Unit Sales]} on 1 FROM [Sales]",
        "with member [Gender].[_Nativized_Member_Gender_Gender_] as '[Gender].DefaultMember'\n" \
        "  set [_Nativized_Set_Gender_Gender_] as '{[Gender].[_Nativized_Member_Gender_Gender_]}'\n" \
        "  member [Gender].[_Nativized_Sentinel_Gender_(All)_] as '101010'\n" \
        "select NON EMPTY NativizeSet(Crossjoin([_Nativized_Set_Gender_Gender_], " \
        "TopCount({[Marital Status].[Marital Status].Members}, 1, [Measures].[Unit Sales]))) ON COLUMNS,\n" \
        "  NON EMPTY {[Measures].[Unit Sales]} ON ROWS\n" \
        "from [Sales]\n")
    end
  end

  # Java: NativizeSetFunDefTest#testComplexCrossjoinAggInMiddle
  it "complex crossjoin agg in middle" do
    check_nativized(
      "WITH\n" \
      "\tMEMBER [Time].[Time].[COG_OQP_USR_Aggregate(Time Values)] AS " \
      "'IIF([Measures].CURRENTMEMBER IS [Measures].[Unit Sales], ([Time].[1997], [Measures].[Unit Sales]), ([Time].[1997]))',\n" \
      "\tSOLVE_ORDER = 4 MEMBER [Store Type].[COG_OQP_INT_umg1] AS " \
      "'IIF([Measures].CURRENTMEMBER IS [Measures].[Unit Sales], ([Store Type].[COG_OQP_INT_m2], [Measures].[Unit Sales]), " \
      "AGGREGATE({[Store Type].[Store Type].MEMBERS}))',\n" \
      "\tSOLVE_ORDER = 8 MEMBER [Store Type].[COG_OQP_INT_m2] AS " \
      "'AGGREGATE({[Store Type].[Store Type].MEMBERS}, [Measures].[Unit Sales])',\n" \
      "\tSOLVE_ORDER = 8 \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s9] AS 'CROSSJOIN({[Marital Status].[Marital Status].MEMBERS}, {[COG_OQP_INT_s8], [COG_OQP_INT_s6]})' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s8] AS 'CROSSJOIN({[Store Type].[Store Type].MEMBERS}, [COG_OQP_INT_s7])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s7] AS 'CROSSJOIN({[Promotions].[Promotions].MEMBERS}, " \
      "{[Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Pearl].[Pearl Imported Beer]})' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s6] AS 'CROSSJOIN({[Store Type].[COG_OQP_INT_umg1]}, [COG_OQP_INT_s1])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s5] AS 'CROSSJOIN({[Time].[COG_OQP_USR_Aggregate(Time Values)]}, [COG_OQP_INT_s4])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s4] AS 'CROSSJOIN({[Gender].DEFAULTMEMBER}, [COG_OQP_INT_s3])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s3] AS 'CROSSJOIN({[Marital Status].DEFAULTMEMBER}, [COG_OQP_INT_s2])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s2] AS 'CROSSJOIN({[Store Type].DEFAULTMEMBER}, [COG_OQP_INT_s1])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s11] AS 'CROSSJOIN({[Gender].[Gender].MEMBERS}, [COG_OQP_INT_s10])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s10] AS 'CROSSJOIN({[Marital Status].[Marital Status].MEMBERS}, [COG_OQP_INT_s8])' \n" \
      "SET\n" \
      "\t[COG_OQP_INT_s1] AS 'CROSSJOIN({[Promotion Name].DEFAULTMEMBER}, " \
      "{[Product].[Drink].[Alcoholic Beverages].[Beer and Wine].[Beer].[Pearl].[Pearl Imported Beer]})' \n" \
      "SELECT\n" \
      "\t{[Measures].[Unit Sales]} DIMENSION PROPERTIES PARENT_LEVEL,\n" \
      "\tCHILDREN_CARDINALITY,\n" \
      "\tPARENT_UNIQUE_NAME ON AXIS(0),\n" \
      "NativizeSet(\n" \
      "\t{\n" \
      "CROSSJOIN({[Time].[1997]}, CROSSJOIN({[Gender].[Gender].MEMBERS}, [COG_OQP_INT_s9])),\n" \
      "\t[COG_OQP_INT_s5]}\n" \
      ")\n" \
      "ON AXIS(1) \n" \
      "FROM\n" \
      "\t[Sales] ")
  end

  # Java: NativizeSetFunDefTest#testCrossjoinWithFilter
  it "crossjoin with filter" do
    assert_query_returns @olap,
      "select\n" \
      "NON EMPTY {[Measures].[Unit Sales]} ON COLUMNS,   \n" \
      "NON EMPTY NativizeSet(Crossjoin({[Time].[1997]}, " \
      "Filter({[Gender].[Gender].Members}, ([Measures].[Unit Sales] < 131559)))) ON ROWS \n" \
      "from [Sales]",
      <<~RESULT
        Axis #0:
        {}
        Axis #1:
        {[Measures].[Unit Sales]}
        Axis #2:
        {[Time].[1997], [Gender].[F]}
        Row #0: 131,558
      RESULT
  end

  # Java: NativizeSetFunDefTest#testEvaluationIsNonNativeWhenBelowHighcardThreshoold
  it "evaluation is non native when below highcard threshold" do
    # The Java test checks the SQL on Access only. This test checks that no
    # native evaluator is used.
    with_properties(NativizeMinThreshold: 10000) do
      check_not_nativized(
        "select non empty NativizeSet(" \
        "Crossjoin([Gender].[Gender].members,{[Time].[1997]})) on 0 " \
        "from [Warehouse and Sales] " \
        "where [Marital Status].[Marital Status].[S]")
    end
  end

  # Java: NativizeSetFunDefTest#testCalculatedLevelsDoNotCauseException
  it "calculated levels do not cause exception" do
    check_not_nativized(
      "SELECT " \
      "  Nativizeset" \
      "  (" \
      "    {" \
      "      [Store].Levels(0).MEMBERS" \
      "    }" \
      "  ) ON COLUMNS" \
      " FROM [Sales]")
  end

  # Java: NativizeSetFunDefTest#testAxisWithArityOneIsNotNativelyEvaluated
  it "axis with arity one is not natively evaluated" do
    # The Java test checks the SQL on Access only. This test checks that no
    # native evaluator is used.
    mdx =
      "select " \
      "  NON EMPTY " \
      "  NativizeSet(" \
      "    Except(" \
      "      {[Promotion Media].[Promotion Media].Members},\n" \
      "      {[Promotion Media].[Bulk Mail],[Promotion Media].[All Media].[Daily Paper]}" \
      "    )" \
      "  ) ON COLUMNS," \
      "  NON EMPTY " \
      "  {[Measures].[Unit Sales]} ON ROWS " \
      "from [Sales] \n" \
      "where [Time].[1997]"
    check_not_nativized(mdx)
  end

  # Java: NativizeSetFunDefTest#testAxisWithNamedSetArityOneIsNotNativelyEvaluated
  it "axis with named set arity one is not natively evaluated" do
    check_not_nativized(
      "with " \
      "set [COG_OQP_INT_s1] as " \
      "'Intersect({[Gender].[Gender].Members}, {[Gender].[Gender].[M]})' " \
      "select NON EMPTY " \
      "NativizeSet([COG_OQP_INT_s1]) ON COLUMNS " \
      "from [Sales]")
  end

  # Java: NativizeSetFunDefTest#testOneAxisHighAndOneLowGetsNativeEvaluation
  it "one axis high and one low gets native evaluation" do
    with_properties(NativizeMinThreshold: 19) do
      check_nativized(
        "select NativizeSet(" \
        "Crossjoin([Gender].[Gender].members," \
        "[Marital Status].[Marital Status].members)) on 0," \
        "NativizeSet(" \
        "Crossjoin([Store].[Store State].members,[Time].[Year].members)) on 1 " \
        "from [Warehouse and Sales]")
    end
  end

  # Java: NativizeSetFunDefTest#testLeafMembersOfParentChildDimensionAreNativelyEvaluated
  it "leaf members of parent child dimension are natively evaluated" do
    check_nativized(
      "SELECT" \
      " NON EMPTY " \
      "NativizeSet(Crossjoin(" \
      "{" \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Gabriel Walton]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Bishop Meastas]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Paula Duran]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Margaret Earley]," \
      "[Employees].[Sheri Nowmer].[Derrick Whelply].[Pedro Castillo].[Lin Conley].[Paul Tays].[Pat Chin].[Elizabeth Horne]" \
      "}," \
      "[Store].[Store Name].members" \
      ")) on 0 from hr")
  end

  # Java: NativizeSetFunDefTest#testAggregatedCrossjoinWithZeroMembersInNativeList
  it "aggregated crossjoin with zero members in native list" do
    check_nativized(
      "with" \
      " member [gender].[agg] as" \
      "  'aggregate({[gender].[gender].members},[measures].[unit sales])'" \
      " member [Marital Status].[agg] as" \
      "  'aggregate({[Marital Status].[Marital Status].members},[measures].[unit sales])'" \
      "select" \
      " non empty " \
      " NativizeSet(" \
      "Crossjoin(" \
      "{[Marital Status].[Marital Status].members,[Marital Status].[agg]}," \
      "{[Gender].[Gender].members,[gender].[agg]}" \
      ")) on 0 " \
      " from sales " \
      " where [Store].[Canada].[BC].[Vancouver].[Store 19]")
  end

  # Java: NativizeSetFunDefTest#testCardinalityQueriesOnlyExecuteOnce
  it "cardinality queries only execute once" do
    mdx =
      "select" \
      " non empty" \
      " NativizeSet(Crossjoin(" \
      "[Gender].[Gender].members,[Marital Status].[Marital Status].members" \
      ")) on 0 from Sales"
    cardinality_query = "select count(*) as c0 from (select distinct customer.gender as c0 from customer"
    with_fresh_connection do |olap|
      first_run = capture_sql { olap.execute(mdx) }.map { |sql| normalize_sql_fragment(sql) }
      second_run = capture_sql { olap.execute(mdx) }.map { |sql| normalize_sql_fragment(sql) }
      assert first_run.any? { |sql| sql.include?(cardinality_query) },
        "Expected the cardinality query on the first run. Executed SQL:\n#{first_run.join("\n")}"
      assert_empty second_run.select { |sql| sql.include?(cardinality_query) }
    end
  end

  # Java: NativizeSetFunDefTest#testSingleLevelDotMembersIsNativelyEvaluated
  it "single level dot members is natively evaluated" do
    mdx1 =
      "with member [Customers].[agg] as '" \
      "AGGREGATE({[Customers].[name].MEMBERS}, [Measures].[Unit Sales])'" \
      "select non empty NativizeSet({{[Customers].[name].members}, {[Customers].[agg]}}) on 0," \
      "non empty NativizeSet(" \
      "Crossjoin({[Gender].[Gender].[M]}," \
      "[Measures].[Unit Sales])) on 1 " \
      "from Sales"
    mdx2 =
      "select non empty NativizeSet({[Customers].[name].members}) on 0," \
      "non empty NativizeSet(" \
      "Crossjoin({[Gender].[Gender].[M]}," \
      "[Measures].[Unit Sales])) on 1 " \
      "from Sales"
    fragments = [
      "select customer.country as c0, customer.state_province as c1, customer.city as c2, customer.customer_id as c3",
      "where sales_fact_1997.customer_id = customer.customer_id and (customer.gender = 'm') group by customer.country"
    ]
    # The Java pattern has the upstream order of the FROM tables. This fork adds
    # the fact table first (docs/topics/fork-changes.md, section 1.4).
    oracle =
      "select \"customer\".\"country\" as \"c0\", \"customer\".\"state_province\" as \"c1\", " \
      "\"customer\".\"city\" as \"c2\", \"customer\".\"customer_id\" as \"c3\", \"fname\" || ' ' || \"lname\" as \"c4\", " \
      "\"fname\" || ' ' || \"lname\" as \"c5\", \"customer\".\"gender\" as \"c6\", " \
      "\"customer\".\"marital_status\" as \"c7\", \"customer\".\"education\" as \"c8\", " \
      "\"customer\".\"yearly_income\" as \"c9\" " \
      "from \"sales_fact_1997\" \"sales_fact_1997\", \"customer\" \"customer\" " \
      "where \"sales_fact_1997\".\"customer_id\" = \"customer\".\"customer_id\" " \
      "and (\"customer\".\"gender\" = 'M') " \
      "group by \"customer\".\"country\", \"customer\".\"state_province\", " \
      "\"customer\".\"city\", \"customer\".\"customer_id\", \"fname\" || ' ' || \"lname\", " \
      "\"customer\".\"gender\", \"customer\".\"marital_status\", \"customer\".\"education\", " \
      "\"customer\".\"yearly_income\" " \
      "order by \"customer\".\"country\" ASC NULLS LAST, " \
      "\"customer\".\"state_province\" ASC NULLS LAST, \"customer\".\"city\" ASC NULLS LAST, " \
      "\"fname\" || ' ' || \"lname\" ASC NULLS LAST"
    assert_query_sql(mdx1, fragments: fragments, oracle: oracle)
    assert_query_sql(mdx2, fragments: fragments, oracle: oracle)
  end
end
