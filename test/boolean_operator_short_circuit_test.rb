# frozen_string_literal: true

require_relative "test_helper"

# RolapResult evaluates the cells with evalAxes set. The AND and OR operators
# do not short-circuit while evalAxes is set, so that the second operand adds
# its cell requests to the same batch. BuiltinFunTable evaluates the second
# operand only while the cell reader has pending cell requests. When all
# cells are loaded, AND and OR short-circuit.
describe "AND and OR operator short-circuit" do
  # Counts the calls of the CountedValue function.
  module ShortCircuitTestCountedValueCalls
    @count = 0

    class << self
      attr_accessor :count
    end
  end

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
        measure 'Store Sales', column: 'store_sales', aggregator: 'sum'
      end
      user_defined_function 'CountedValue' do
        ruby do
          parameters :numeric
          returns :numeric
          def call(value)
            ShortCircuitTestCountedValueCalls.count += 1
            value
          end
        end
      end
    end
    @olap = Mondrian::OLAP::Connection.create(CONNECTION_PARAMS.except(:catalog).merge(schema: schema))
  end

  after(:all) do
    @olap.close
  end

  def gender_values(formula)
    @olap.from('Sales').
      with_member('[Measures].[m]').as(formula).
      columns('[Measures].[m]').
      rows('[Gender].[Gender].Members').
      execute.values.flatten
  end

  def counted_gender_values(formula)
    # The first execution loads the cells, the second execution reads them from the cache.
    gender_values(formula)
    ShortCircuitTestCountedValueCalls.count = 0
    [gender_values(formula), ShortCircuitTestCountedValueCalls.count]
  end

  it "should not evaluate the second AND operand when the first is false and the cells are cached" do
    formula = "IIf([Measures].[Unit Sales] < 0 AND CountedValue([Measures].[Unit Sales]) > 0, 1, 0)"
    assert_equal [[0, 0], 0], counted_gender_values(formula)
  end

  it "should evaluate the second AND operand when the first is true" do
    formula = "IIf([Measures].[Unit Sales] > 0 AND CountedValue([Measures].[Unit Sales]) > 0, 1, 0)"
    assert_equal [[1, 1], 2], counted_gender_values(formula)
  end

  it "should not evaluate the second OR operand when the first is true and the cells are cached" do
    formula = "IIf([Measures].[Unit Sales] > 0 OR CountedValue([Measures].[Unit Sales]) > 0, 1, 0)"
    assert_equal [[1, 1], 0], counted_gender_values(formula)
  end

  it "should evaluate the second OR operand when the first is false" do
    formula = "IIf([Measures].[Unit Sales] < 0 OR CountedValue([Measures].[Unit Sales]) > 0, 1, 0)"
    assert_equal [[1, 1], 2], counted_gender_values(formula)
  end

  it "should load the cells of both AND operands in the first evaluation pass" do
    @olap.flush_schema_cache
    formula = "IIf([Measures].[Unit Sales] < 0 AND CountedValue([Measures].[Store Sales]) > 0, 1, 0)"
    ShortCircuitTestCountedValueCalls.count = 0
    assert_equal [0, 0], gender_values(formula)
    assert_equal 2, ShortCircuitTestCountedValueCalls.count
  end
end
