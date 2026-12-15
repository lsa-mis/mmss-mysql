# frozen_string_literal: true

require "digest"
require "uri"

class NelnetGateway
  ORDER_TYPE = "MMSS Univ of Michigan"
  REQUIRED_FIELDS = %w[transactionStatus transactionId transactionTotalAmount orderNumber orderType].freeze
  DETAILS = %w[transactionDate transactionAcountType transactionResultCode transactionResultMessage].freeze
  RETURN_FIELDS = (REQUIRED_FIELDS + DETAILS).freeze
  # ITS signs values without their names. Bind the names to the positions in the
  # merchant's return layout before using those values to record a payment.
  RECEIPT_ORDER = (REQUIRED_FIELDS + ["timestamp"] + DETAILS).freeze
  # The previous verifier used this sequence for typed receipts on older orders.
  LEGACY_RECEIPT_ORDER = %w[
    transactionType transactionStatus transactionId transactionTotalAmount transactionDate
    transactionAcountType transactionResultCode transactionResultMessage orderNumber orderType timestamp
  ].freeze

  def initialize
    config = Rails.application.credentials.NELNET_SERVICE
    qa = Rails.env.development? || Rails.env.staging? || config[:SERVICE_SELECTOR] == "QA"
    @payment_url = config.fetch(qa ? :DEVELOPMENT_URL : :PRODUCTION_URL)
    @redirect_url = config.fetch(qa ? :DEVELOPMENT_REDIRECT_URL : :PRODUCTION_REDIRECT_URL)
    @key = config.fetch(qa ? :DEVELOPMENT_KEY : :PRODUCTION_KEY)
    raise KeyError, "Nelnet merchant key is missing" if @key.blank?
  end

  def checkout_url(order_number:, amount_cents:, timestamp:)
    fields = {
      "orderNumber" => order_number,
      "orderType" => ORDER_TYPE,
      "orderDescription" => "MMSS Conference Fees",
      "amountDue" => amount_cents,
      "redirectUrl" => @redirect_url,
      "redirectUrlParameters" => RETURN_FIELDS.join(","),
      "timestamp" => timestamp
    }
    fields["hash"] = digest(fields.values)
    "#{@payment_url}?#{URI.encode_www_form(fields)}"
  end

  def verified_receipt(pairs)
    fields = pairs.to_h
    return unless fields.size == pairs.size

    signature = fields.delete("hash")
    return unless signature&.match?(/\A[0-9a-f]{64}\z/i)
    # Some older orders requested an explicit type. Only a card payment ("1")
    # is supported, and the supplied value is part of the signature.
    return unless fields.fetch("transactionType", "1") == "1"
    names = fields.keys
    # Only the exact legacy layout may include transactionType. Ignoring it
    # in a modern receipt would allow signed values to cross field boundaries.
    return unless names == LEGACY_RECEIPT_ORDER || names == RECEIPT_ORDER.intersection(names)
    return unless REQUIRED_FIELDS.all? { |name| fields[name].present? }
    return unless fields["orderType"] == ORDER_TYPE && fields["timestamp"]&.match?(/\A\d{13}\z/)
    return unless fields["transactionTotalAmount"].match?(/\A\d+\z/)
    return unless ActiveSupport::SecurityUtils.secure_compare(digest(fields.values), signature.downcase)

    fields.merge("hash" => signature)
  end

  private

  def digest(values)
    Digest::SHA256.hexdigest(values.join + @key)
  end
end
