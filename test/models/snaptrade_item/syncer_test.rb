require "test_helper"

class SnaptradeItem::SyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @item = snaptrade_items(:configured_item)
    @linked = snaptrade_accounts(:fidelity_401k)
    link @linked
    @provider = mock("snaptrade_provider")
    @provider.stubs(:list_accounts).returns([])
    @provider.stubs(:get_positions).returns([])
    @provider.stubs(:get_account_activities).returns([])
    @provider.stubs(:get_activities).returns([])
    @provider.stubs(:rate_limit_error).returns(nil)
    SnaptradeItem.any_instance.stubs(:snaptrade_provider).returns(@provider)
    SnaptradeItem.any_instance.stubs(:credentials_configured?).returns(true)
    SnaptradeItem::Importer.any_instance.stubs(:prune_removed_accounts)
    @sync = @item.syncs.create!
  end

  test "a finished sync keeps the errors of an account whose holdings and activity could not be read" do
    not_found = Provider::Snaptrade::ApiError.new("HTTP 404")
    @provider.stubs(:get_positions).raises(not_found)
    @provider.stubs(:get_account_activities).raises(not_found)

    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)

    stats = @sync.reload.sync_stats
    assert_equal 2, stats["total_errors"]
    assert_equal [ [ "holdings", @linked.id ], [ "activities", @linked.id ] ], stats["errors"].map { |error| error.values_at("context", "account_id") }
  end

  test "one account that cannot be read does not stop the next" do
    link snaptrade_accounts(:vanguard_ira)
    @provider.stubs(:get_positions).with { |account_id:, **| account_id == @linked.snaptrade_account_id }.raises(Provider::Snaptrade::ApiError.new("HTTP 404"))
    @provider.stubs(:get_positions).with { |account_id:, **| account_id == "acc_456" }.returns([])

    assert_changes -> { snaptrade_accounts(:vanguard_ira).reload.last_holdings_sync } do
      assert_no_changes -> { @linked.reload.last_holdings_sync } do
        SnaptradeItem::Syncer.new(@item).perform_sync(@sync)
      end
    end
    assert_equal 1, @sync.reload.sync_stats["total_errors"]
  end

  test "an account disabled or being deleted in Sure is not read, so it has no errors" do
    @provider.expects(:get_positions).never
    @provider.expects(:get_account_activities).never

    %w[disabled pending_deletion].each do |status|
      @linked.reload.current_account.update_columns(status: status)
      sync = @item.syncs.create!
      SnaptradeItem::Syncer.new(@item).perform_sync(sync)

      assert_equal 0, sync.reload.sync_stats["total_errors"], status
    end
  end

  test "re-enabling a skipped account during another import waits for fresh positions" do
    other = snaptrade_accounts(:vanguard_ira)
    other_account = link(other).account
    account = @linked.reload.current_account
    account.update_columns(status: "disabled", balance: 100)
    @linked.update!(snaptrade_account_id: SecureRandom.uuid, current_balance: 100, cash_balance: 0,
                    raw_holdings_payload: [ { "units" => 1, "price" => 100 } ])

    # The holding was sold. Cash refreshes before the importer checks status.
    @provider.stubs(:list_accounts).returns([ { "id" => @linked.snaptrade_account_id, "name" => @linked.name } ])
    @provider.stubs(:get_balances).returns([ { "currency" => { "code" => "USD" }, "cash" => 100 } ])
    @provider.expects(:get_positions).with do |account_id:|
      account.update_columns(status: "active")
      account_id == other.snaptrade_account_id
    end.returns([])

    SnaptradeAccount.in_order_of(:id, [ @linked.id, other.id ]).scoping do
      SnaptradeItem::Syncer.new(@item).perform_sync(@sync)
    end

    assert_equal 100, @linked.reload.cash_balance
    assert_nil @linked.last_holdings_sync
    assert_equal 100, account.reload.balance
    assert_not account.syncs.exists?(parent: @sync)
    assert other_account.syncs.exists?(parent: @sync)
    assert_equal 0, @sync.reload.sync_stats["holdings_processed"]

    following = @item.syncs.create!
    SnaptradeItem::Syncer.new(@item).perform_sync(following)

    assert_empty @linked.reload.raw_holdings_payload
    assert_equal 100, account.reload.balance
    assert account.syncs.exists?(parent: following)
  end

  test "an account disabled while positions are fetched is not processed or scheduled" do
    account = @linked.reload.current_account
    @provider.expects(:get_positions).with do |account_id:|
      account.update_columns(status: "disabled")
      account_id == @linked.snaptrade_account_id
    end.returns([])

    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)

    assert_not_nil @linked.reload.last_holdings_sync
    assert_equal 0, account.reload.balance
    assert_not account.syncs.exists?(parent: @sync)
  end

  test "positions fetched for one link are not applied to a replacement account" do
    link = @linked.reload.account_provider
    replacement = @item.family.accounts.create!(name: "Replacement", balance: 50, currency: "USD", accountable: Investment.new)
    @provider.expects(:get_positions).with do |account_id:|
      link.update!(account: replacement)
      account_id == @linked.snaptrade_account_id
    end.returns([])

    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)

    assert_equal replacement, @linked.reload.current_account
    assert_equal 50, replacement.reload.balance
    assert_not replacement.syncs.exists?(parent: @sync)
  end

  test "the importer checks linked account statuses in one query" do
    other = snaptrade_accounts(:vanguard_ira)
    link other
    rows = [ @linked, other ].map do |row|
      row.update!(snaptrade_account_id: SecureRandom.uuid)
      { "id" => row.snaptrade_account_id, "name" => row.name }
    end
    @provider.stubs(:list_accounts).returns(rows)
    @provider.stubs(:get_balances).returns([])

    assert_queries_match(/FROM "accounts"/, count: 1) do
      @item.import_latest_snaptrade_data(sync: @sync)
    end
  end

  test "a sync that read everything has no errors, whatever the one before it had" do
    @provider.stubs(:get_positions).raises(Provider::Snaptrade::ApiError.new("HTTP 404"))
    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)
    assert_equal 1, @sync.reload.sync_stats["total_errors"]

    @provider.stubs(:get_positions).returns([])
    after = @item.syncs.create!
    SnaptradeItem::Syncer.new(@item).perform_sync(after)

    assert_equal [ 0, nil ], after.reload.sync_stats.values_at("total_errors", "errors")
  end

  test "every error is counted, though only the last ten are listed" do
    6.times { |i| link @item.snaptrade_accounts.create!(name: "More #{i}", snaptrade_account_id: "more_#{i}", currency: "USD") }
    @provider.stubs(:get_positions).raises(Provider::Snaptrade::ApiError.new("HTTP 404"))
    @provider.stubs(:get_account_activities).raises(Provider::Snaptrade::ApiError.new("HTTP 404"))

    SnaptradeItem::Syncer.new(@item).perform_sync(@sync)

    assert_equal [ 14, 10 ], [ @sync.reload.sync_stats["total_errors"], @sync.sync_stats["errors"].size ]
  end

  test "a rate limit still fails the sync" do
    @provider.stubs(:rate_limit_error).returns(Provider::Snaptrade::RateLimitError.new("Rate limit exceeded"))

    assert_raises(Provider::Snaptrade::RateLimitError) { SnaptradeItem::Syncer.new(@item).perform_sync(@sync) }

    assert_equal [ "Rate limit exceeded" ], @sync.reload.sync_stats["errors"].map { |error| error["message"] }
  end

  private
    def link(snaptrade_account)
      account = families(:dylan_family).accounts.create!(name: snaptrade_account.name, balance: 0, currency: "USD", accountable: Investment.new)
      AccountProvider.create!(account: account, provider: snaptrade_account)
    end
end
