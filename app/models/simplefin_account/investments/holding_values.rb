module SimplefinAccount::Investments::HoldingValues
  private
    # Brokers can report a positive value for an unvested award with no
    # shares. Only an explicit zero qualifies. A missing or malformed
    # quantity must not discard an otherwise valid market value.
    def zero_share_lot?(holding)
      quantity = BigDecimal(quantity_from(holding).to_s, exception: false)
      return false unless quantity&.zero?

      value = BigDecimal(market_value_from(holding).to_s, exception: false)
      value&.finite? && value.positive?
    end

    def quantity_from(holding)
      any_of(holding, %w[shares quantity qty units])
    end

    def market_value_from(holding)
      any_of(holding, %w[market_value current_value])
    end

    # Returns the first non-empty value for any of the provided keys in the given hash
    def any_of(hash, keys)
      return nil unless hash.respond_to?(:[])
      Array(keys).each do |k|
        # Support symbol or string keys
        v = hash[k]
        v = hash[k.to_s] if v.nil?
        v = hash[k.to_sym] if v.nil?
        return v if !v.nil? && v.to_s.strip != ""
      end
      nil
    end
end
