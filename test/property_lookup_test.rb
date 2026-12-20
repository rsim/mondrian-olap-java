# frozen_string_literal: true

require_relative "test_helper"

# Property.lookup with a case-sensitive match looks up the property names and
# the synonyms in one map.
describe "Property lookup" do
  Property = Java::mondrian.olap.Property

  it "should find a property by its name" do
    assert_equal Property::CAPTION, Property.lookup("$caption", true)
  end

  it "should find a property by its synonym" do
    assert_equal Property::MEMBER_CAPTION, Property.lookup("CAPTION", true)
  end

  it "should not find a synonym in another case" do
    assert_nil Property.lookup("Caption", true)
  end

  it "should not find a member property which is not a standard property" do
    assert_nil Property.lookup("Priority ID", true)
  end
end
