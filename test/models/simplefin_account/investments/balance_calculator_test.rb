require "test_helper"

class SimplefinAccount::Investments::BalanceCalculatorTest < ActiveSupport::TestCase
  test "cash ignores explicit zero quantities under each alias in a legacy snapshot" do
    lots = %w[shares quantity qty units].map { |key| { key => "0.00", "market_value" => "500" } }
    source = SimplefinAccount.new(current_balance: 200, raw_payload: { holdings: lots })

    assert_equal 200, SimplefinAccount::Investments::BalanceCalculator.new(source).cash_balance
  end

  test "missing, blank and invalid quantities do not turn a reported value into cash" do
    lots = [ nil, " ", "unknown" ].map { |qty| { "shares" => qty, "market_value" => "100" } }
    lots << { "shares" => "", "units" => "0.25", "market_value" => "50" }
    lots << { "shares" => " ", "qty" => "0", "market_value" => "500" }
    source = SimplefinAccount.new(current_balance: 300, raw_holdings_payload: lots)

    assert_equal(-50, SimplefinAccount::Investments::BalanceCalculator.new(source).cash_balance)
  end

  [ nil, [] ].each do |holdings|
    test "cash respects #{holdings.inspect} saved holdings alongside a legacy raw snapshot" do
      source = SimplefinAccount.new(current_balance: 200, raw_holdings_payload: holdings,
        raw_payload: { holdings: [ { symbol: "AAPL", market_value: "100" } ] })

      cash = SimplefinAccount::Investments::BalanceCalculator.new(source).cash_balance

      assert_equal holdings.nil? ? 100 : 200, cash
    end
  end
end
