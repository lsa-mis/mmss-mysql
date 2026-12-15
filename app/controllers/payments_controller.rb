# frozen_string_literal: true

class PaymentsController < ApplicationController
  include ApplicantState

  ORDER_NUMBER_LENGTH = 32

  protect_from_forgery with: :exception
  prepend_before_action :log_nelnet_callback, only: :payment_receipt
  before_action :authenticate_user!, except: :payment_receipt
  before_action :set_current_enrollment, except: :payment_receipt
  before_action :ensure_payment_portal_ready!, only: :payment_show

  def payment_receipt
    fields = NelnetGateway.new.verified_receipt(receipt_pairs)
    unless fields
      Rails.logger.warn("[PaymentsController] Rejected unverifiable Nelnet receipt")
      return reject_receipt
    end

    order = fields.fetch("orderNumber")
    return reject_receipt unless order.length == ORDER_NUMBER_LENGTH

    user_id = order[/\A[a-zA-Z0-9]+-([0-9]+)\z/, 1]
    payer = User.find_by(id: user_id)
    return reject_receipt unless payer

    result = payer.with_lock { record_receipt(payer, fields) }
    case result
    when :approved
      redirect_to payment_receipt_completion_path, notice: "Your payment was successfully recorded"
    when :declined
      redirect_to payment_receipt_completion_path, alert: "Your payment was not successful"
    when :mismatch
      redirect_to payment_receipt_completion_path, alert: "Payment receipt could not be verified"
    when :invalid
      redirect_to payment_receipt_completion_path, alert: "Unable to record payment."
    else
      reject_receipt
    end
  end

  def make_payment
    amount_cents = Admin::MoneyInput.parse_cents(params[:amount])
    fee_due = @current_enrollment.application_fee_due_cents
    unless amount_cents&.positive? && amount_cents <= balance_due
      return redirect_to all_payments_path, alert: "Enter a positive payment up to your balance due, with at most two decimal places."
    end
    if fee_due.positive? && amount_cents != fee_due
      return redirect_to all_payments_path, alert: "Payment amount must equal the outstanding application fee."
    end

    # Each checkout has its own order, within the gateway's 32-character limit.
    suffix = "-#{current_user.id}"
    order_number = SecureRandom.alphanumeric(ORDER_NUMBER_LENGTH - suffix.size) + suffix
    timestamp = (Time.current.to_r * 1000).to_i
    url = NelnetGateway.new.checkout_url(order_number: order_number, amount_cents: amount_cents, timestamp: timestamp)
    PaymentRequest.create!(user: current_user, order_number: order_number, amount_cents: amount_cents,
      camp_year: @current_enrollment.campyear, request_timestamp: timestamp)
    redirect_to url, allow_other_host: true
  end

  def payment_show
    @registration_activities = registration_activities
    @has_any_session = session_registrations.pluck(:description).include?("Any Session")
    @current_application_status = current_application_status
    @finaids = finaids
    @finaids_ttl = finaids_ttl
    @users_current_payments = users_current_payments
    @ttl_paid = ttl_paid
    @total_cost = total_cost
    @balance_due = balance_due
    @session_registrations = session_registrations
  end

  private

  def set_current_enrollment
    @current_enrollment = current_user.enrollments.current_camp_year_applications.last
    return if @current_enrollment.present?

    redirect_to root_url, alert: "No current enrollment found for this camp year." and return
  end

  def ensure_payment_portal_ready!
    return if @current_enrollment.payment_portal_ready?

    redirect_to root_url,
      alert: "Complete your application details, session selection, course rankings, and recommendation request before viewing payment details."
  end

  # Read one form source so Rails route parameters and merged query/body values
  # cannot change what is verified or what is persisted.
  def receipt_pairs
    return URI.decode_www_form(request.query_string) if request.get?
    return [] unless request.media_type == "application/x-www-form-urlencoded" && request.query_string.empty?

    URI.decode_www_form(request.raw_post).reject { |name, _| name == request_forgery_protection_token.to_s }
  rescue ArgumentError
    []
  end

  def reject_receipt
    redirect_to new_user_session_path,
      alert: "Unable to verify payment. Please sign in; contact support if your account was charged."
  end

  def payment_receipt_completion_path
    user_signed_in? ? all_payments_path : new_user_session_path
  end

  # Called inside the payer's transaction. Locking reads see the winning row
  # even when another delivery has just committed under MySQL repeatable read.
  def record_receipt(payer, fields)
    tid = fields.fetch("transactionId")
    payment = Payment.find_by(transaction_id: tid)
    order = fields.fetch("orderNumber")
    cents = fields.fetch("transactionTotalAmount").to_i
    requests = payer.payment_requests.where(order_number: order, amount_cents: cents)
    if payment
      return :mismatch unless matches_payment?(payment, payer, order, cents)
      return receipt_status(payment) if requests.where(payment_id: payment.id).exists?
      return :mismatch if payment.payment_request
    end

    year = payment&.camp_year || CampConfiguration.active_camp_year
    attempt = requests.unmatched.where(camp_year: year).order(:id).lock.first
    return :unmatched unless attempt

    payment ||= create_receipt_payment(payer, fields, attempt)
    return :invalid unless payment&.persisted?
    return :mismatch unless matches_payment?(payment, payer, order, cents)

    attempt.update!(payment: payment)
    receipt_status(payment)
  end

  def matches_payment?(payment, payer, order, cents)
    payment.user_id == payer.id && payment.user_account == order && payment.total_amount.to_i == cents
  end

  def create_receipt_payment(payer, fields, attempt)
    # Only merchant-initiated card payments use this endpoint. The ITS return
    # omits transactionType; "1" is MMSS's existing card-payment classification.
    payment = Payment.create(
      transaction_type: "1",
      transaction_status: fields["transactionStatus"],
      transaction_id: fields["transactionId"],
      total_amount: fields["transactionTotalAmount"],
      transaction_date: fields["transactionDate"],
      account_type: fields["transactionAcountType"],
      result_code: fields["transactionResultCode"],
      result_message: fields["transactionResultMessage"],
      user_account: attempt.order_number,
      payer_identity: payer.email,
      user_id: payer.id,
      camp_year: attempt.camp_year,
      timestamp: fields["timestamp"],
      transaction_hash: fields["hash"]
    )
    return payment unless payment.errors.of_kind?(:transaction_id, :taken)

    Payment.lock.find_by(transaction_id: fields["transactionId"])
  rescue ActiveRecord::RecordNotUnique
    Payment.lock.find_by(transaction_id: fields["transactionId"])
  end

  def receipt_status(payment)
    (payment.transaction_status == "1") ? :approved : :declined
  end

  def log_nelnet_callback
    NelnetCallbackLog.create!(
      transaction_id: params["transactionId"],
      order_number: params["orderNumber"],
      transaction_status: params["transactionStatus"],
      transaction_total_amount: params["transactionTotalAmount"],
      raw_params: params.to_unsafe_h.slice(
        "transactionType", "transactionStatus", "transactionId", "transactionTotalAmount",
        "transactionDate", "transactionAcountType", "transactionResultCode", "transactionResultMessage",
        "orderNumber", "orderType", "timestamp", "hash"
      ).to_json
    )
  rescue => e
    Rails.logger.error("[NelnetCallbackLog] Failed to log callback: #{e.message}")
  end
end
