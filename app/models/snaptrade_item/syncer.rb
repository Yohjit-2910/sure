class SnaptradeItem::Syncer
  include SyncStats::Collector

  attr_reader :snaptrade_item

  def initialize(snaptrade_item)
    @snaptrade_item = snaptrade_item
  end

  def perform_sync(sync)
    Rails.logger.info "SnaptradeItem::Syncer - Starting sync for item #{snaptrade_item.id}"

    # Verify the item is authorized
    unless snaptrade_item.credentials_configured?
      raise StandardError, "SnapTrade is not authorized"
    end

    # Phase 1: Import data from SnapTrade API
    sync.update!(status_text: "Importing accounts from SnapTrade...") if sync.respond_to?(:status_text)
    imported_links = snaptrade_item.import_latest_snaptrade_data(sync: sync)

    # Phase 2: Collect setup statistics
    provider_accounts = snaptrade_item.snaptrade_accounts.preload(:linked_account)
    finalize_setup_counts(sync, provider_accounts)

    # Phase 3: Process holdings and activities for linked accounts
    # Recheck the link and status after the provider calls. A new or
    # reassigned link needs its own import before we can use its cash.
    accounts = provider_accounts.select do |row|
      account = row.current_account
      account && account.id == imported_links[row.id] && !account.disabled? && !account.pending_deletion?
    end
    if accounts.any?
      sync.update!(status_text: "Processing holdings and activities...") if sync.respond_to?(:status_text)
      snaptrade_item.process_accounts(accounts)

      # Phase 4: Schedule balance calculations
      sync.update!(status_text: "Calculating balances...") if sync.respond_to?(:status_text)
      account_ids = accounts.map { |row| row.current_account.id }
      snaptrade_item.schedule_account_syncs(
        account_ids: account_ids,
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )

      # Phase 5: Collect transaction, trades, and holdings statistics
      collect_transaction_stats(sync, account_ids: account_ids, source: "snaptrade")
      collect_trades_stats(sync, account_ids: account_ids, source: "snaptrade")
      holdings_count = accounts.sum { |row| Array(row.raw_holdings_payload).size }
      collect_holdings_stats(sync, holdings_count: holdings_count, label: "processed")
    end

    # Mark sync health
    snaptrade_item.update!(status: :good) if snaptrade_item.requires_update?
    collect_health_with_import_errors(sync)
  rescue Provider::Snaptrade::AuthenticationError => e
    snaptrade_item.update!(status: :requires_update)
    collect_health_with_import_errors(sync, failure: { message: e.message, category: "auth_error" })
    raise
  rescue => e
    collect_health_with_import_errors(sync, failure: { message: e.message, category: "sync_error" })
    raise
  end

  # Public: called by Sync after finalization
  def perform_post_sync
    # no-op
  end

  private

    # The importer skips an account row it cannot import and records why; keep
    # those errors whether the sync finishes or fails later. It lists only the
    # last few but counts them all.
    def collect_health_with_import_errors(sync, failure: nil)
      import_stats = sync.sync_stats.to_h
      failures = [ failure ].compact

      collect_health_stats(sync, errors: Array(import_stats["errors"]) + failures)
      merge_sync_stats(sync, "total_errors" => import_stats["total_errors"].to_i + failures.size)
    end

    def finalize_setup_counts(sync, provider_accounts)
      sync.update!(status_text: "Checking account configuration...") if sync.respond_to?(:status_text)

      total_accounts = snaptrade_item.total_accounts_count
      linked_count = snaptrade_item.linked_accounts_count
      unlinked_count = snaptrade_item.unlinked_accounts_count

      if unlinked_count > 0
        snaptrade_item.update!(pending_account_setup: true)
        sync.update!(status_text: "#{unlinked_count} accounts need setup...") if sync.respond_to?(:status_text)
      else
        snaptrade_item.update!(pending_account_setup: false)
      end

      # Collect setup stats
      collect_setup_stats(sync, provider_accounts: provider_accounts)
    end
end
