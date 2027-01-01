require "test_helper"
require_relative "../../support/financekit_test_helper"

class Financekit::RetainedBalanceTest < ActiveSupport::TestCase
  include FinancekitTestHelper

  setup { financekit_setup }

  test "an idle wallet keeps its booked balance through unlink and a full sync" do
    accept_and_apply(financekit_payload(events: financekit_events.first(2)))
    account = @source.account.reload
    assert_empty account.entries
    assert_equal 112.66.to_d, account.balance

    @source.financekit_account_lineage.disconnect!

    assert_retained_balance account, 112.66.to_d
  end

  test "a full sync counts booked purchases once and leaves future and pending purchases out" do
    events = financekit_events
    pending = events.last.deep_dup
    pending["transaction"].merge!("source_id" => SecureRandom.uuid, "status" => "pending")
    pending["transaction"].delete("posted_at")
    accept_and_apply(financekit_payload(events: events + [ pending ]))
    account = @source.account.reload
    account.entries.create!(date: Date.tomorrow, amount: 42, currency: "USD", name: "Scheduled", entryable: Transaction.new)
    assert_empty account.valuations

    @item.disconnect!

    assert_retained_balance account, 112.66.to_d
    assert_equal 125, account.opening_anchor_balance
  end

  test "a credit card purchase increases the debt from the retained opening balance" do
    card_id = SecureRandom.uuid
    enrollment = @enrollment.deep_dup
    enrollment["enrollment_id"] = SecureRandom.uuid
    enrollment["consent"]["selected_source_account_ids"] = [ card_id ]
    item = Financekit::Enrollment.create!(@user, enrollment).item
    source = FinancekitAccount.map!(item, card_id, @mapping_input.merge(
      "accountable_type" => "CreditCard", "subtype" => "credit_card", "booked_balance" => money("120", "debit")))
    item.activate!
    account = source.account
    account.entries.create!(date: Date.yesterday, amount: 20, currency: "USD", name: "Purchase", entryable: Transaction.new)

    item.disconnect!

    assert_retained_balance account, 120
    assert_equal 100, account.opening_anchor_balance
  end

  test "a manual foreign purchase uses the same conversion as the next sync" do
    account = @source.account
    account.entries.create!(date: Date.yesterday, amount: 10, currency: "EUR", name: "Purchase",
      entryable: Transaction.new(exchange_rate: 1.5))

    @item.disconnect!

    assert_retained_balance account, 125
    assert_equal 140, account.opening_anchor_balance
  end

  test "reconnecting keeps an opening balance edited while disconnected" do
    account = @source.account
    @item.disconnect!
    Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 75)

    fresh = Financekit::Enrollment.create!(@user, @enrollment.merge("enrollment_id" => SecureRandom.uuid)).item
    FinancekitAccount.map!(fresh, @source_id, @mapping_input)
    fresh.activate!

    assert_equal 75, account.reload.opening_anchor_balance
  end

  test "a previously manual account does not acquire an opening balance on disconnect" do
    @source.financekit_account_lineage.update!(account_origin: "linked")

    @item.disconnect!

    assert_empty @source.account.valuations
  end

  test "disconnect leaves an existing opening balance alone" do
    account = @source.account
    Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 50)

    @item.disconnect!

    assert_equal 50, account.reload.opening_anchor_balance
  end

  test "discard does not create a retained opening balance" do
    @item.disconnect!(disposition: "discard")

    assert_empty @source.account.valuations
  end

  private
    def assert_retained_balance(account, expected)
      assert_not account.reload.linked?
      Account::Syncer.new(account).perform_sync(account.syncs.create!)
      assert_equal expected, account.reload.balance
      assert_equal expected, account.cash_balance
    end
end
