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

  # Hierarchize sorts the list of its set argument. The other formula reads the same Descendants list from the cache.
  it "should not change the cached descendants when a function sorts them" do
    descendants = "Descendants([Customers].[USA].[OR], [Customers].[City], SELF_AND_BEFORE)"
    sorted_first = "Hierarchize(#{descendants}, POST).Item(0).Name"
    first = "#{descendants}.Item(0).Name"
    assert_equal %w(Albany OR), member_names(sorted_first, first)
    assert_equal %w(OR Albany), member_names(first, sorted_first)
  end
end
