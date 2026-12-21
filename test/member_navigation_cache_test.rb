# frozen_string_literal: true

require_relative "test_helper"

# Mondrian caches the result of Descendants within a query and finds the previous and next member from the
# siblings of the member. These tests check the results at the boundaries of the parent members.
describe "Member navigation" do
  before(:all) do
    create_olap_connection
  end

  after(:all) do
    @olap.close
  end

  def member_names(*formulas)
    members = formulas.each_with_index.map { |formula, index| "MEMBER [Measures].[m#{index}] AS '#{formula}'" }
    @olap.execute(<<~MDX).values
      WITH #{members.join("\n")}
      SELECT {#{formulas.each_index.map { |index| "[Measures].[m#{index}]" }.join(', ')}} ON COLUMNS
      FROM [Sales]
    MDX
  end

  it "should return the previous and next members across the parent members" do
    assert_equal %w(12 1 #null #null 2 6), member_names(
      "[Time].[1998].[Q1].[1].PrevMember.Name",
      "[Time].[1997].[Q4].[12].NextMember.Name",
      "[Time].[1997].[Q1].[1].PrevMember.Name",
      "[Time].[1998].[Q4].[12].NextMember.Name",
      "[Time].[1997].[Q1].[1].Lead(13).Name",
      "[Time].[1998].[Q1].[3].Lag(9).Name"
    )
  end

  it "should return the previous and next members of the first and last parent members" do
    assert_equal ["Q4", "Q1", "1998"], member_names(
      "[Time].[1998].[Q1].PrevMember.Name",
      "[Time].[1997].[Q4].NextMember.Name",
      "[Time].[1997].NextMember.Name"
    )
  end

  # The two Filter conditions differ, so only the Descendants cache shares the result of the identical Descendants.
  # The profiling timing counts the evaluations of the calculated member in the member argument of Descendants.
  it "should evaluate identical Descendants of a formula once" do
    descendants = "Descendants(StrToMember([Measures].[Country Name]), [Customers].[State Province])"
    result = @olap.execute(<<~MDX, profiling: true)
      WITH MEMBER [Measures].[Country Name] AS '[Customers].[USA].UniqueName'
      MEMBER [Measures].[m] AS 'Count(Filter(#{descendants}, [Customers].CurrentMember.Name < "M")) +
        10 * Count(Filter(#{descendants}, [Customers].CurrentMember.Name > "M"))'
      SELECT {[Measures].[m]} ON COLUMNS
      FROM [Sales]
    MDX
    evaluations = result.profiling_timing_string[/\[Measures\]\.\[Country Name\] invoked (\d+) times/, 1].to_i
    assert_equal [21, 1], [result.values.first, evaluations]
  end

  # Only the Generate separator reads the Marital Status member, so Generate also depends on the separator.
  it "should evaluate Descendants of a member which a Generate separator selects for each member" do
    member = 'StrToMember(Generate({[Gender].[F], [Gender].[M]}, "", [Marital Status].CurrentMember.UniqueName))'
    result = @olap.execute <<~MDX
      WITH MEMBER [Measures].[First] AS 'Descendants(#{member}).Item(0).Name'
      SELECT {[Measures].[First]} ON COLUMNS, [Marital Status].[Marital Status].Members ON ROWS
      FROM [Sales]
    MDX
    assert_equal [%w(M), %w(S)], result.values
  end

  # The count and the sum are evaluated in the context of the row before the iteration of the set, so they depend on
  # Gender, although the set sets Gender.
  it "should evaluate Descendants of a TopCount or TopSum item with a count or sum which depends on the set hierarchy" do
    genders = "{[Gender].[F], [Gender].[M]}"
    iif_female = "IIf([Gender].CurrentMember IS [Gender].[F]"
    result = @olap.execute <<~MDX
      WITH MEMBER [Measures].[Count] AS 'Descendants(BottomCount(#{genders},
        #{iif_female}, 2, 1)).Item(0), [Gender].[Gender]).Item(0).Name'
      MEMBER [Measures].[Sum] AS 'Descendants(Tail(TopSum(#{genders},
        #{iif_female}, 1000000, 1), [Measures].[Unit Sales])).Item(0), [Gender].[Gender]).Item(0).Name'
      SELECT {[Measures].[Count], [Measures].[Sum]} ON COLUMNS, [Gender].[Gender].Members ON ROWS
      FROM [Sales]
    MDX
    assert_equal [%w(F F), %w(M M)], result.values
  end

  # The percentage and the count are evaluated in the context of the row before the iteration of the set, so they
  # depend on Gender, although the set sets Gender.
  it "should evaluate Descendants of a member which a Percentile or DrilldownLevelTop with a row dependency selects" do
    iif_female = "IIf([Gender].CurrentMember IS [Gender].[F]"
    percentile = "Percentile({[Gender].[F], [Gender].[M]}, [Measures].[Unit Sales], #{iif_female}, 0, 100))"
    drilldown = "Tail(DrilldownLevelTop({[Gender].[All Gender]}, #{iif_female}, 1, 2), , [Measures].[Unit Sales])).Item(0)"
    result = @olap.execute <<~MDX
      WITH MEMBER [Measures].[Percentile] AS 'Descendants(StrToMember(IIf(#{percentile} > 133000,
        "[Gender].[M]", "[Gender].[F]")), [Gender].[Gender]).Item(0).Name'
      MEMBER [Measures].[Drilldown] AS 'Descendants(#{drilldown}, [Gender].[Gender]).Item(0).Name'
      SELECT {[Measures].[Percentile], [Measures].[Drilldown]} ON COLUMNS, [Gender].[Gender].Members ON ROWS
      FROM [Sales]
    MDX
    assert_equal [%w(F M), %w(M F)], result.values
  end

  # Hierarchize sorts the list of its set argument in place. Tail returns its input list unchanged, so Hierarchize gets
  # the list which Descendants returns. The other formula reads the same Descendants list from the cache.
  it "should not change the cached descendants when a function sorts them" do
    descendants = "Descendants([Customers].[USA].[OR], [Customers].[City], SELF_AND_BEFORE)"
    sorted_first = "Hierarchize(Tail(#{descendants}, 100), POST).Item(0).Name"
    first = "#{descendants}.Item(0).Name"
    assert_equal %w(Albany OR), member_names(sorted_first, first)
    assert_equal %w(OR Albany), member_names(first, sorted_first)
  end

  # Filter sets the Gender member of its set, so only the position distinguishes the evaluations of the member argument.
  it "should evaluate Descendants of a member which depends on a named set position in each iteration position" do
    result = @olap.execute <<~MDX
      WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Genders] AS
        'Sum([S], Count(Descendants(Filter({[Gender].[All Gender]}, [S].CurrentOrdinal = 1).Item(0), [Gender].[Gender])))'
      SELECT {[Measures].[Genders]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal 2, result.values.first
  end

  # The tuple sets the Gender member, so the member argument does not depend on Gender. The check of the formula does
  # not follow StrToMember, so the query check turns off the Descendants cache.
  it "should evaluate Descendants of a member which reads a named set position through StrToMember in each position" do
    result = @olap.execute <<~MDX
      WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[Ordinal] AS '[S].CurrentOrdinal'
      MEMBER [Measures].[First City] AS 'Descendants(StrToMember(IIf((StrToMember("[Measures].[Ordinal]"),
        [Gender].[All Gender]) = 0, "[Customers].[USA].[CA]", "[Customers].[USA].[OR]")), [Customers].[City]).Item(0).Name'
      MEMBER [Measures].[First Cities] AS 'Generate([S], [Measures].[First City], ",")'
      SELECT {[Measures].[First Cities]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal "Altadena,Albany", result.values.first
  end

  # Item of the named set sets its position, which the Filter condition then reads. The axis reads the position, so the
  # query check turns off the Descendants cache, which would skip the Item call.
  it "should evaluate Descendants of a named set item on an axis in each position" do
    result = @olap.execute <<~MDX
      WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
      SELECT {[Measures].[Unit Sales]} ON COLUMNS,
        Generate([S], Filter(Descendants([S].Item(0), [Gender].[Gender]), [S].CurrentOrdinal = 0), ALL) ON ROWS
      FROM [Sales]
    MDX
    assert_equal [131558, 131558], result.values.flatten
  end

  # Only the format expression reads the position of the named set, so the query check also reads format expressions.
  it "should evaluate Descendants of a named set item in a format expression in each position" do
    result = @olap.execute <<~MDX
      WITH SET [S] AS '{[Gender].[F], [Gender].[M]}'
      MEMBER [Measures].[One] AS '1', FORMAT_STRING =
        IIf(Generate([S], Filter(Descendants([S].Item(0), [Gender].[Gender]), [S].CurrentOrdinal = 0), ALL).Count = 2,
          "0.00", "0.0")
      SELECT {[Measures].[One]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal ["1.00"], result.formatted_values
  end

  # The result of an expression which names a named set is not copied, so two such Cache() expressions do not share it.
  it "should not change the Cache() list of another formula with a named set when a function sorts it" do
    result = @olap.execute(<<~MDX).values
      WITH SET [S] AS 'Descendants([Customers].[USA].[OR], [Customers].[City], SELF_AND_BEFORE)'
      MEMBER [Measures].[m0] AS 'Hierarchize(Tail(Cache(Filter([S], 1 = 1)), 100), POST).Item(0).Name'
      MEMBER [Measures].[m1] AS 'Cache(Filter([S], 1 = 1)).Item(0).Name'
      SELECT {[Measures].[m0], [Measures].[m1]} ON COLUMNS
      FROM [Sales]
    MDX
    assert_equal %w(Albany OR), result
  end

  # Identical Cache() expressions share the cached list.
  it "should not change a shared Cache() list when a function sorts it" do
    cached = "Cache(Descendants([Customers].[USA].[OR], [Customers].[City], SELF_AND_BEFORE))"
    sorted_first = "Hierarchize(Tail(#{cached}, 100), POST).Item(0).Name"
    first = "#{cached}.Item(0).Name"
    assert_equal %w(Albany OR), member_names(sorted_first, first)
  end

  # IIf reads the set of its branch with evaluate, not as a list.
  it "should not change a shared Cache() list when IIf passes it to a function which sorts it" do
    cached = "Cache(Descendants([Customers].[USA].[OR], [Customers].[City], SELF_AND_BEFORE))"
    sorted_first = "Hierarchize(Tail(IIf(1 = 1, #{cached}, {}), 100), POST).Item(0).Name"
    first = "#{cached}.Item(0).Name"
    assert_equal %w(Albany OR), member_names(sorted_first, first)
  end
end
