# frozen_string_literal: true

require_relative "test_helper"

# A level of a virtual cube keeps the key columns of its base cubes, also when a base cube does not have the level.
describe "Base cube key column" do
  before(:all) do
    schema = <<~XML
      <Schema name="Create Dimension">
        <Dimension name="Gender">
          <Hierarchy hasAll="true" allMemberName="All Genders" primaryKey="customer_id">
            <Table name="customer"/>
            <Level name="Gender" column="gender" uniqueMembers="true"/>
          </Hierarchy>
        </Dimension>
        <Cube name="Sales">
          <Table name="sales_fact_1997"/>
          <DimensionUsage name="Gender" source="Gender" foreignKey="customer_id"/>
          <Measure name="Unit Sales" column="unit_sales" aggregator="sum"/>
        </Cube>
        <Cube name="Store Sales">
          <Table name="sales_fact_1997"/>
          <Dimension name="Promotion" foreignKey="promotion_id">
            <Hierarchy hasAll="true" allMemberName="All Promotions" primaryKey="promotion_id">
              <Table name="promotion"/>
              <Level name="Media Type" column="media_type" uniqueMembers="true"/>
            </Hierarchy>
          </Dimension>
          <Measure name="Store Sales" column="store_sales" aggregator="sum"/>
        </Cube>
        <VirtualCube name="Sales and Store Sales">
          <VirtualCubeDimension name="Gender"/>
          <VirtualCubeDimension cubeName="Store Sales" name="Promotion"/>
          <VirtualCubeMeasure cubeName="Sales" name="[Measures].[Unit Sales]"/>
          <VirtualCubeMeasure cubeName="Store Sales" name="[Measures].[Store Sales]"/>
        </VirtualCube>
      </Schema>
    XML
    @olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(catalog_content: schema))
  end

  # The test adds a dimension to the pooled schema.
  after(:all) do
    @olap.flush_schema
    @olap.close
  end

  let(:mdx) { "SELECT {[Measures].[Store Sales]} ON COLUMNS, [Gender].[Gender].Members ON ROWS FROM [Sales and Store Sales]" }

  it "should look up the key column again after a dimension is added to the base cube" do
    assert_equal [[nil], [nil]], @olap.execute(mdx).values
    rolap_schema = @olap.raw_mondrian_connection.getSchema
    store_sales = rolap_schema.lookupCube('Store Sales', true)
    rolap_schema.createDimension(store_sales, '<DimensionUsage name="Gender" source="Gender" foreignKey="customer_id"/>')
    assert_equal [[280226.21], [285011.92]], @olap.execute(mdx).values
  end
end
