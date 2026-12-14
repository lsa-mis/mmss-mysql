# frozen_string_literal: true

require "cgi"
require "digest"
require "ostruct"
require "rails_helper"

# These tests do NOT touch the production Nelnet gateway:
# - Rails.application.credentials is stubbed with SERVICE_SELECTOR: 'QA', so the app
#   always uses DEVELOPMENT_KEY/DEVELOPMENT_URL when make_payment runs.
# - Tests never follow the redirect to the gateway; they only assert the Location header.
# - payment_receipt tests simulate Nelnet callbacks with inline params; no outbound HTTP.
RSpec.describe PaymentsController, type: :request do
  let!(:camp_config) { create(:camp_configuration, :active, camp_year: Date.current.year) }
  let(:user) { create(:user, :with_applicant_detail) }
  let!(:enrollment) { create(:enrollment, user: user, campyear: camp_config.camp_year) }

  # Outstanding orders from before the per-checkout order numbers used this format.
  let(:order_number) { "#{user.email.partition("@").first}-#{user.id}" }

  # Stub Nelnet credentials so production is never used (QA selector + fake prod URL).
  let(:nelnet_payment_url) { "https://auth-interstitial-qa-authorize.auth.it.umich.edu/nelnetApi/payment/" }
  let(:nelnet_redirect_url) { "https://auth-interstitial-qa-authorize.auth.it.umich.edu/nelnetApi/redirect/" }
  let(:nelnet_credentials) do
    OpenStruct.new(
      NELNET_SERVICE: {
        SERVICE_SELECTOR: "QA",
        DEVELOPMENT_KEY: "dev-key",
        DEVELOPMENT_URL: nelnet_payment_url,
        DEVELOPMENT_REDIRECT_URL: nelnet_redirect_url,
        PRODUCTION_KEY: "prod-key",
        PRODUCTION_URL: "https://prod.example.com/nelnetApi/payment/",  # fake; never used in tests
        PRODUCTION_REDIRECT_URL: "https://prod.example.com/nelnetApi/redirect/"
      }
    )
  end

  def nelnet_redirect_query(location)
    Rack::Utils.parse_query(URI.parse(location).query)
  end

  # Params as returned by Nelnet on GET /payment_receipt. Default hash is computed from params + dev key.
  def nelnet_receipt_params(overrides = {})
    ov = overrides.stringify_keys
    base = {
      "transactionStatus" => "1",
      "transactionId" => "TXN-#{SecureRandom.hex(4)}",
      "transactionTotalAmount" => "10000",
      "orderNumber" => order_number,
      "orderType" => "MMSS Univ of Michigan",
      "timestamp" => "1771827677567",
      "transactionDate" => "202602230121",
      "transactionAcountType" => "MASTERCARD",
      "transactionResultCode" => "",
      "transactionResultMessage" => "Approved"
    }.merge(ov.except("hash"))
    base["hash"] = ov.fetch("hash") { Digest::SHA256.hexdigest(base.values.join + "dev-key") }
    base
  end

  def nelnet_receipt_params_for_payment_request(payment_request, overrides = {})
    nelnet_receipt_params({
      "transactionTotalAmount" => payment_request.amount_cents.to_s,
      "timestamp" => payment_request.request_timestamp.to_s,
      "orderNumber" => payment_request.order_number
    }.merge(overrides.stringify_keys))
  end

  before do
    CampConfiguration.update_all(active: false)
    camp_config.update(active: true)
    allow(CampConfiguration).to receive(:active_camp_year).and_return(camp_config.camp_year)
    allow(CampConfiguration).to receive(:active).and_return(CampConfiguration.where(id: camp_config.id))
    allow_any_instance_of(ApplicationHelper).to receive(:current_camp_fee).and_return(camp_config.application_fee_cents)
    allow_any_instance_of(ApplicationHelper).to receive(:registration_open?).and_return(false)
    allow_any_instance_of(ApplicationHelper).to receive(:new_registration_closed?).and_return(false)
  end

  # ---------------------------------------------------------------------------
  # Payment cycle: make_payment (outbound TO Nelnet)
  # ---------------------------------------------------------------------------
  describe "make_payment (outbound to Nelnet)" do
    before do
      sign_in user
      allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials)
    end

    context "POST /make_payment" do
      it "creates a PaymentRequest and redirects to an encoded Nelnet URL signed from raw values" do
        expect {
          post make_payment_path, params: {amount: "100"}
        }.to change(PaymentRequest, :count).by(1)

        expect(response).to have_http_status(:found)
        location = response.headers["Location"]
        expect(location).to start_with("#{nelnet_payment_url}?")
        raw_query = URI.parse(location).query
        expect(raw_query).not_to include(" ")
        expect(raw_query).to include("orderType=#{CGI.escape("MMSS Univ of Michigan")}")
        expect(raw_query).to include("redirectUrl=#{CGI.escape(nelnet_redirect_url)}")

        query = nelnet_redirect_query(location)
        expect(query["orderNumber"]).to eq(PaymentRequest.last.order_number)
        expect(query["orderType"]).to eq("MMSS Univ of Michigan")
        expect(query["orderDescription"]).to eq("MMSS Conference Fees")
        expect(query["amountDue"]).to eq("10000") # 100 dollars -> 10000 cents
        expect(query["redirectUrl"]).to eq(nelnet_redirect_url)
        expect(query["redirectUrlParameters"]).to eq(%w[transactionStatus transactionId transactionTotalAmount orderNumber orderType
          transactionDate transactionAcountType transactionResultCode transactionResultMessage].join(","))
        expect(query["timestamp"]).to be_present
        expect(query["hash"]).to be_present
        expect(query).not_to have_key("key")
        expect(raw_query).not_to include("dev-key")

        raw_payload = [
          query["orderNumber"],
          query["orderType"],
          query["orderDescription"],
          query["amountDue"],
          query["redirectUrl"],
          query["redirectUrlParameters"],
          query["timestamp"],
          nelnet_credentials.NELNET_SERVICE[:DEVELOPMENT_KEY]
        ].join
        expect(query["hash"]).to eq(Digest::SHA256.hexdigest(raw_payload))
      end

      it "stores PaymentRequest with user_id, order_number, amount_cents, camp_year, request_timestamp" do
        post make_payment_path, params: {amount: "100"}

        pr = PaymentRequest.last
        expect(pr.user_id).to eq(user.id)
        expect(pr.order_number.length).to eq(32)
        expect(pr.order_number).to end_with("-#{user.id}")
        expect(pr.amount_cents).to eq(10_000)
        expect(pr.camp_year).to eq(camp_config.camp_year)
        expect(pr.request_timestamp).to be_a(Integer)
        expect(pr.payment_id).to be_nil
      end

      it "uses amount in dollars and sends amountDue in cents (e.g. 50 -> 5000)" do
        enrollment.update!(application_fee_required: false)
        allow_any_instance_of(PaymentsController).to receive(:balance_due).and_return(50_000)

        post make_payment_path, params: {amount: "50"}
        query = nelnet_redirect_query(response.headers["Location"])
        expect(query["amountDue"]).to eq("5000")
        expect(PaymentRequest.last.amount_cents).to eq(5000)
      end
    end

    context "GET /make_payment" do
      it "creates a PaymentRequest and redirects to Nelnet URL with hash and required params" do
        enrollment.update!(application_fee_required: false)
        allow_any_instance_of(PaymentsController).to receive(:balance_due).and_return(50_000)

        expect {
          get make_payment_path, params: {amount: 123}
        }.to change(PaymentRequest, :count).by(1)

        expect(response).to have_http_status(:found)
        location = response.headers["Location"]
        expect(location).to start_with("#{nelnet_payment_url}?")
        query = nelnet_redirect_query(location)
        expect(query["redirectUrl"]).to eq(nelnet_redirect_url)
        expect(query["orderNumber"]).to eq(PaymentRequest.last.order_number)
        expect(query["amountDue"]).to eq("12300")
        expect(query["hash"]).to be_present
        expect(URI.parse(location).query).to include("redirectUrl=#{CGI.escape(nelnet_redirect_url)}")
      end
    end

    context "when the posted amount is not permitted" do
      it "rejects 0 and does not create a PaymentRequest" do
        expect {
          post make_payment_path, params: {amount: "0"}
        }.not_to change(PaymentRequest, :count)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to include("positive payment")
      end

      it "rejects a negative amount without raising" do
        expect {
          post make_payment_path, params: {amount: "-10"}
        }.not_to raise_error

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to include("positive payment")
        expect(PaymentRequest.count).to eq(0)
      end

      it "rejects an amount over the balance due" do
        expect {
          post make_payment_path, params: {amount: "101"}
        }.not_to change(PaymentRequest, :count)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to include("balance due")
      end

      it "rejects a non-numeric amount" do
        expect {
          post make_payment_path, params: {amount: "abc"}
        }.not_to change(PaymentRequest, :count)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to include("positive payment")
      end

      it "rejects an in-range amount that is not the application fee on the unpaid-fee path" do
        expect {
          post make_payment_path, params: {amount: "50"}
        }.not_to change(PaymentRequest, :count)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to include("application fee")
      end
    end

    it "charges the exact application fee even when awarded aid exceeds current camp charges" do
      camp_config.update!(application_fee_cents: 10_050)
      create(:financial_aid, enrollment: enrollment, amount_cents: 2500, status: "awarded")
      expect { post make_payment_path, params: {amount: "100"} }.not_to change(PaymentRequest, :count)
      expect { post make_payment_path, params: {amount: "100.50"} }.to change(PaymentRequest, :count).by(1)
      expect(PaymentRequest.last.amount_cents).to eq(10_050)
      expect(nelnet_redirect_query(response.location)["amountDue"]).to eq("10050")
    end

    it "collects only the outstanding application fee after a partial manual payment" do
      camp_config.update!(application_fee_cents: 10_050)
      create(:payment, user: user, camp_year: camp_config.camp_year, total_amount: "2500")
      expect(enrollment.reload.application_fee_paid?).to be(false)
      expect(enrollment.application_status).to be_blank
      post make_payment_path, params: {amount: "75.50"}
      attempt = PaymentRequest.last
      expect(attempt.amount_cents).to eq(7550)

      get payment_receipt_path, params: nelnet_receipt_params_for_payment_request(attempt)
      expect(enrollment.reload.application_fee_paid?).to be(true)
      expect(enrollment.application_status).to eq("submitted")
    end

    it "accepts a final one-cent balance and rejects excessive precision" do
      enrollment.update!(application_fee_required: false)
      session = create(:camp_occurrence, camp_configuration: camp_config, cost_cents: 101)
      create(:session_assignment, :accepted, enrollment: enrollment, camp_occurrence: session)
      create(:payment, user: user, camp_year: camp_config.camp_year, total_amount: "100")
      expect { post make_payment_path, params: {amount: "0.011"} }.not_to change(PaymentRequest, :count)
      expect { post make_payment_path, params: {amount: "0.02"} }.not_to change(PaymentRequest, :count)
      expect { post make_payment_path, params: {amount: "0.01"} }.to change(PaymentRequest, :count).by(1)
      expect(PaymentRequest.last.amount_cents).to eq(1)
    end
  end

  describe "make_payment when not authenticated" do
    before { allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials) }

    it "redirects to sign-in and does not create PaymentRequest" do
      get make_payment_path, params: {amount: "100"}
      expect(response).to have_http_status(:found)
      expect(response.location).to include("sign_in")
      expect(PaymentRequest.count).to eq(0)
    end
  end

  # ---------------------------------------------------------------------------
  # Payment cycle: payment_receipt (inbound FROM Nelnet)
  # ---------------------------------------------------------------------------
  describe "payment_receipt (inbound from Nelnet)" do
    before do
      sign_in user
      allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials)
      create(:payment_request, user: user, order_number: order_number, amount_cents: 10_000,
        request_timestamp: 1_771_827_677_567, camp_year: camp_config.camp_year)
    end

    context "when transaction is successful (transactionStatus=1)" do
      it "creates a Payment and redirects with success notice (POST)" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "432051518")

        expect {
          post payment_receipt_path, params: params
        }.to change(Payment, :count).by(1)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:notice]).to include("successfully recorded")
        follow_redirect!
        expect(response).to redirect_to(root_url)
        expect(flash[:alert]).to include("Complete your application details")

        payment = Payment.find_by(transaction_id: "432051518")
        expect(payment).to be_present
        expect(payment.transaction_type).to eq("1")
        expect(payment.transaction_status).to eq("1")
        expect(payment.total_amount).to eq("10000")
        expect(payment.user_account).to eq(order_number)
        expect(payment.user_id).to eq(user.id)
        expect(payment.camp_year).to eq(camp_config.camp_year)
      end

      it "creates a Payment and redirects with success notice (GET, as Nelnet redirects)" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "432051519")

        expect {
          get payment_receipt_path, params: params
        }.to change(Payment, :count).by(1)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:notice]).to include("successfully recorded")
        follow_redirect!
        expect(response).to redirect_to(root_url)
        expect(flash[:alert]).to include("Complete your application details")
      end
    end

    context "when transaction failed (transactionStatus != 1)" do
      it "creates a Payment with failed status and redirects with alert" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params(
          "transactionStatus" => "0",
          "transactionResultMessage" => "Declined"
        )

        expect {
          post payment_receipt_path, params: params
        }.to change(Payment, :count).by(1)

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to include("not successful")
        follow_redirect!
        expect(response).to redirect_to(root_url)
        expect(flash[:alert]).to include("Complete your application details")

        payment = Payment.last
        expect(payment.transaction_status).to eq("0")
      end
    end

    context "duplicate transactionId" do
      it "does not create a second Payment and redirects to all_payments" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "dup-123")

        post payment_receipt_path, params: params
        expect(response).to redirect_to(all_payments_path)
        expect(Payment.count).to eq(1)

        expect(Payment).not_to receive(:create)
        get payment_receipt_path, params: params
        expect(response).to redirect_to(all_payments_path)
        expect(Payment.count).to eq(1)
      end

      it "reuses the winning row when a concurrent receipt commits between find_by and create" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "race-123")

        # The other request inserts the row after this one's find_by returned nil, so this one's
        # create hits the unique index instead of the uniqueness validation.
        allow(Payment).to receive(:create).and_wrap_original do |original, attrs|
          original.call(attrs)
          raise ActiveRecord::RecordNotUnique, "Duplicate entry 'race-123' for key 'index_payments_on_transaction_id'"
        end

        post payment_receipt_path, params: params

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:notice]).to include("successfully recorded")
        expect(Payment.where(transaction_id: "race-123").count).to eq(1)
        expect(PaymentRequest.find_by(order_number: order_number).payment).to eq(Payment.find_by(transaction_id: "race-123"))
      end

      it "recovers when the competing receipt commits mid-request and the real unique index rejects the insert" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "race-456")

        # The competing request commits after this request's before_action (Payment.exists?) and
        # find_by both returned nothing. Writing with dirties: false mimics a commit on another
        # connection: this request's query cache is not cleared, so the uniqueness validator's
        # SELECT (identical to the before_action's exists?) is replayed from the cache and passes,
        # the INSERT reaches MySQL and index_payments_on_transaction_id rejects it.
        allow(Payment).to receive(:create).and_wrap_original do |original, attrs|
          Payment.uncached(dirties: false) do
            Payment.insert!(attrs.merge(created_at: Time.current, updated_at: Time.current))
          end
          original.call(attrs)
        end

        post payment_receipt_path, params: params

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:notice]).to include("successfully recorded")
        expect(Payment.where(transaction_id: "race-456").count).to eq(1)
        expect(PaymentRequest.find_by(order_number: order_number).payment).to eq(Payment.find_by(transaction_id: "race-456"))
      end

      it "does not link another user's PaymentRequest when orderNumber identifies a different user" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)

        post payment_receipt_path, params: nelnet_receipt_params("transactionId" => "mismatch-txn")
        expect(Payment.find_by(transaction_id: "mismatch-txn").user_id).to eq(user.id)

        other_user = create(:user, :with_applicant_detail)
        other_order = "#{other_user.email.partition("@").first}-#{other_user.id}"
        other_pr = create(:payment_request, user: other_user, order_number: other_order, amount_cents: 10_000,
          request_timestamp: 1_771_827_677_567, camp_year: camp_config.camp_year)

        get payment_receipt_path, params: nelnet_receipt_params(
          "transactionId" => "mismatch-txn",
          "orderNumber" => other_order
        )

        expect(response).to redirect_to(all_payments_path)
        expect(flash[:alert]).to eq("Payment receipt could not be verified")
        expect(other_pr.reload.payment_id).to be_nil
      end
    end

    context "Nelnet callback log" do
      it "creates a NelnetCallbackLog for every request to payment_receipt" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "log-test-1")

        expect {
          post payment_receipt_path, params: params
        }.to change(NelnetCallbackLog, :count).by(1)

        log = NelnetCallbackLog.last
        expect(log.transaction_id).to eq("log-test-1")
        expect(log.order_number).to eq(order_number)
        expect(log.transaction_status).to eq("1")
        expect(log.transaction_total_amount).to eq("10000")
        expect(log.raw_params).to be_present
        parsed = JSON.parse(log.raw_params)
        expect(parsed["transactionId"]).to eq("log-test-1")
        expect(parsed["orderNumber"]).to eq(order_number)
      end

      it "creates a callback log even on duplicate transactionId (second request)" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "dup-callback")

        post payment_receipt_path, params: params
        expect(NelnetCallbackLog.count).to eq(1)

        get payment_receipt_path, params: params
        expect(NelnetCallbackLog.count).to eq(2)
        expect(NelnetCallbackLog.pluck(:transaction_id)).to all(eq("dup-callback"))
      end
    end

    context "when Nelnet hash does not match payload" do
      it "does not create a Payment and redirects to sign-in" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "bad-hash-1", "hash" => "a" * 64)

        expect {
          get payment_receipt_path, params: params
        }.not_to change(Payment, :count)

        expect(response).to redirect_to(new_user_session_path)
      end

      it "does not credit a signed, explicitly non-payment transaction" do
        params = nelnet_receipt_params("transactionType" => "2")
        expect { get payment_receipt_path, params: params }.not_to change(Payment, :count)
        expect(flash[:alert]).to include("Unable to verify")
      end

      it "rejects a hash computed with a different field order" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "wrong-order-1")
        shuffled = params.except("hash").values.rotate
        params["hash"] = Digest::SHA256.hexdigest(shuffled.join + "dev-key")

        expect {
          get payment_receipt_path, params: params
        }.not_to change(Payment, :count)

        expect(response).to redirect_to(new_user_session_path)
      end
    end

    context "when no unmatched PaymentRequest matches order number and amount" do
      before { PaymentRequest.delete_all }

      it "does not create a Payment" do
        allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
        params = nelnet_receipt_params("transactionId" => "no-pr-match")

        expect {
          get payment_receipt_path, params: params
        }.not_to change(Payment, :count)

        expect(response).to redirect_to(new_user_session_path)
      end
    end
  end

  describe "signed ITS return layouts" do
    let(:user) { create(:user, :with_applicant_detail, id: 90_741) }
    let!(:attempt) do
      create(:payment_request, user: user, order_number: "example-90741", amount_cents: 10_050, camp_year: camp_config.camp_year)
    end
    # Fixed digest computed independently using the test key. The December QA
    # captures put hash in the middle of the wire query and omit transactionType.
    let(:query) do
      "transactionStatus=1&transactionId=71000241&transactionTotalAmount=10050&orderNumber=example-90741" \
        "&orderType=MMSS+Univ+of+Michigan&timestamp=1796923167844" \
        "&hash=4073a58c6cf13b4ab6d47e8d13e82bb5dac9a3c95057253ffc57be827f6b9f02" \
        "&transactionDate=202612101219&transactionAcountType=VISA&transactionResultCode=1" \
        "&transactionResultMessage=This+transaction+has+been+approved."
    end

    # Independent test-key vector for the pre-refactor signature order.
    let(:legacy_query) do
      "transactionType=1&transactionStatus=1&transactionId=71000242&transactionTotalAmount=10050" \
        "&transactionDate=202612101219&transactionAcountType=VISA&transactionResultCode=1" \
        "&transactionResultMessage=This+transaction+has+been+approved.&orderNumber=example-90741" \
        "&orderType=MMSS+Univ+of+Michigan&timestamp=1796923167844" \
        "&hash=7050cdf37d9bee888659de977fde49263a533be90ca7f599fdc700d550dff5dd"
    end

    before { allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials) }

    it "records and links a verified payment once, including when its browser return is refreshed" do
      get "#{payment_receipt_path}?#{query}"
      expect(attempt.reload.payment).to have_attributes(transaction_type: "1", total_amount: "10050",
        transaction_id: "71000241", result_message: "This transaction has been approved.")
      expect { get "#{payment_receipt_path}?#{query}" }.not_to change(Payment, :count)
    end

    it "links an outstanding legacy checkout when its signed receipt uses the previous field order" do
      attempt.update!(amount_cents: 5000)
      old_year = create(:payment_request, user: user, order_number: attempt.order_number, amount_cents: 10_050,
        camp_year: camp_config.camp_year - 1)
      expected = create(:payment_request, user: user, order_number: attempt.order_number, amount_cents: 10_050,
        camp_year: camp_config.camp_year)

      expect { get "#{payment_receipt_path}?#{legacy_query}" }.to change(Payment, :count).by(1)
      expect(expected.reload.payment).to have_attributes(transaction_id: "71000242", transaction_type: "1")
      expect(attempt.reload.payment_id).to be_nil
      expect(old_year.reload.payment_id).to be_nil
    end

    it "rejects a signed legacy receipt with its detail fields out of sequence" do
      fields = URI.decode_www_form(legacy_query).to_h.except("hash")
      fields["transactionDate"] = fields.delete("transactionDate")
      fields["hash"] = Digest::SHA256.hexdigest(fields.values.join + "dev-key")

      expect { get "#{payment_receipt_path}?#{URI.encode_www_form(fields)}" }.not_to change(Payment, :count)
      expect(flash[:alert]).to include("Unable to verify")
      expect(attempt.reload.payment_id).to be_nil
    end

    it "rejects an altered status or ambiguous duplicate fields" do
      [query.sub("transactionStatus=1", "transactionStatus=2"), query + "&transactionStatus=1"].each do |invalid|
        expect { get "#{payment_receipt_path}?#{invalid}" }.not_to change(Payment, :count)
        expect(flash[:alert]).to include("Unable to verify")
      end
      expect(attempt.reload.payment_id).to be_nil
    end
  end

  describe "payment_receipt when only an admin is signed in (no applicant user session)" do
    let(:admin) { create(:admin) }

    before do
      sign_in admin
      allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials)
      create(:payment_request, user: user, order_number: order_number, amount_cents: 10_000,
        request_timestamp: 1_771_827_677_567, camp_year: camp_config.camp_year)
      allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
    end

    it "records the payment for the order number owner and sends the browser to the applicant sign-in" do
      get payment_receipt_path, params: nelnet_receipt_params("transactionId" => "admin-session-only-1")
      # The admin session is not an applicant session, so the receipt page (all_payments_path)
      # would only redirect again; go straight to the applicant sign-in with the notice.
      expect(response).to redirect_to(new_user_session_path)
      expect(flash[:notice]).to eq("Your payment was successfully recorded")
      payment = Payment.find_by(transaction_id: "admin-session-only-1")
      expect(payment).to be_present
      expect(payment.user_id).to eq(user.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Full payment cycle: request → redirect → return from Nelnet → Payment + link
  # ---------------------------------------------------------------------------
  describe "full payment cycle (request → receipt → link)" do
    before do
      sign_in user
      allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials)
      allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
    end

    it "links PaymentRequest to Payment when user returns from Nelnet with matching orderNumber" do
      # 1. User initiates payment (TO Nelnet)
      post make_payment_path, params: {amount: "100"}
      expect(response).to have_http_status(:found)
      pr = PaymentRequest.last
      expect(pr.payment_id).to be_nil

      # 2. User returns from Nelnet (FROM Nelnet) with success params
      receipt_params = nelnet_receipt_params_for_payment_request(
        pr,
        "transactionId" => "432051518"
      )
      get payment_receipt_path, params: receipt_params

      expect(Payment.count).to eq(1)
      payment = Payment.find_by(transaction_id: "432051518")
      expect(payment.user_account).to eq(pr.order_number)

      # 3. PaymentRequest should now be linked to Payment
      pr.reload
      expect(pr.payment_id).to eq(payment.id)
      expect(payment.payment_request).to eq(pr)
    end

    it "accepts the gateway return timestamp when it differs from the original request timestamp" do
      post make_payment_path, params: {amount: "100"}
      pr = PaymentRequest.last

      receipt_params = nelnet_receipt_params_for_payment_request(
        pr,
        "timestamp" => (pr.request_timestamp + 120_000).to_s,
        "transactionId" => "return-timestamp"
      )
      get payment_receipt_path, params: receipt_params

      payment = Payment.find_by(transaction_id: "return-timestamp")
      expect(response).to redirect_to(all_payments_path)
      expect(payment).to be_present
      expect(pr.reload.payment_id).to eq(payment.id)
    end

    it "on duplicate return (same transactionId), does not create second Payment but still links PaymentRequest if not yet linked" do
      post make_payment_path, params: {amount: "100"}
      pr = PaymentRequest.last

      receipt_params = nelnet_receipt_params_for_payment_request(
        pr,
        "transactionId" => "432051520"
      )
      get payment_receipt_path, params: receipt_params
      expect(Payment.count).to eq(1)
      pr.reload
      expect(pr.payment_id).to eq(Payment.last.id)

      # Second hit with same transactionId (e.g. user refreshed)
      get payment_receipt_path, params: receipt_params
      expect(Payment.count).to eq(1)
      pr.reload
      expect(pr.payment_id).to eq(Payment.last.id)
    end

    it "links only the checkout that returned when two attempts have the same amount" do
      # Two payment attempts (e.g. user clicked Pay twice)
      post make_payment_path, params: {amount: "100"}
      first_pr = PaymentRequest.last
      post make_payment_path, params: {amount: "100"}
      second_pr = PaymentRequest.last
      expect(PaymentRequest.unmatched.count).to eq(2)

      expect(second_pr.order_number).not_to eq(first_pr.order_number)
      receipt_params = nelnet_receipt_params_for_payment_request(
        second_pr,
        "transactionId" => "single-return"
      )
      get payment_receipt_path, params: receipt_params

      first_pr.reload
      second_pr.reload
      expect(second_pr.payment_id).to eq(Payment.last.id)
      expect(first_pr.payment_id).to be_nil
      get payment_receipt_path, params: receipt_params
      expect(first_pr.reload.payment_id).to be_nil
    end
  end

  # ---------------------------------------------------------------------------
  # payment_show and index (existing behavior)
  # ---------------------------------------------------------------------------
  describe "GET /payment_show (all_payments)" do
    context "when signed in" do
      before { sign_in user }

      it "redirects to root until rankings and recommendation are complete" do
        get all_payments_path

        expect(response).to redirect_to(root_url)
        expect(flash[:alert]).to include("Complete your application details")
      end

      it "offers the exact unpaid fee after a declined attempt" do
        enrollment.course_preferences.order(:id).each.with_index(1) { |pref, rank| pref.update!(ranking: rank) }
        create(:recommendation, enrollment: enrollment)
        camp_config.update!(application_fee_cents: 10_050)
        create(:payment, user: user, camp_year: camp_config.camp_year, transaction_status: "2", transaction_id: "declined-1")

        get all_payments_path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(make_payment_path(amount: "100.50"), "declined-1")
      end

      it "renders the exact outstanding balance as the maximum tuition payment" do
        enrollment.course_preferences.order(:id).each.with_index(1) { |pref, rank| pref.update!(ranking: rank) }
        create(:recommendation, enrollment: enrollment)
        enrollment.update!(application_fee_required: false)
        session = create(:camp_occurrence, camp_configuration: camp_config, cost_cents: 1275)
        create(:session_assignment, :accepted, enrollment: enrollment, camp_occurrence: session)
        enrollment.update!(application_status: "offer accepted")
        get all_payments_path
        expect(response).to have_http_status(:ok)
        amount = Nokogiri::HTML(response.body).at_css("input[name=amount]")
        expect(%w[min step max value].map { |key| amount[key] }).to eq(%w[0.01 0.01 12.75 12.75])
      end
    end

    it "redirects to sign-in when not authenticated" do
      get all_payments_path
      expect(response).to have_http_status(:found)
      expect(response.location).to include("sign_in")
    end
  end

  describe "GET /payments (index)" do
    it "no longer exists (the admin listing is /admin/payments)" do
      sign_in user
      get "/payments"
      expect(response).to have_http_status(:not_found)
    end
  end

  # ---------------------------------------------------------------------------
  # Edge cases: unauthenticated callback, callback log before auth
  # ---------------------------------------------------------------------------
  describe "payment_receipt when not authenticated" do
    before do
      allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials)
      create(:payment_request, user: user, order_number: order_number, amount_cents: 10_000,
        request_timestamp: 1_771_827_677_567, camp_year: camp_config.camp_year)
      allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
    end

    it "logs callback, creates Payment from orderNumber, and redirects to sign-in with notice" do
      params = nelnet_receipt_params("transactionId" => "no-auth-1")
      expect {
        get payment_receipt_path, params: params
      }.to change(NelnetCallbackLog, :count).by(1)
        .and change(Payment, :count).by(1)

      expect(response).to have_http_status(:found)
      expect(response.location).to include("sign_in")
      expect(flash[:notice]).to include("successfully recorded")

      payment = Payment.find_by(transaction_id: "no-auth-1")
      expect(payment.user_id).to eq(user.id)
      expect(payment.payer_identity).to eq(user.email)

      log = NelnetCallbackLog.last
      expect(log.transaction_id).to eq("no-auth-1")
      expect(log.order_number).to eq(order_number)
    end

    it "rejects callback when orderNumber does not match a user" do
      params = nelnet_receipt_params(
        "transactionId" => "bad-order",
        "orderNumber" => "not-a-real-order-999999999"
      )
      expect {
        get payment_receipt_path, params: params
      }.to change(NelnetCallbackLog, :count).by(1)

      expect(response).to redirect_to(new_user_session_path)
      expect(Payment.count).to eq(0)
    end

    it "rejects orderNumber with no trailing user id without raising" do
      %w[invalid test-abc].each do |bad_order|
        params = nelnet_receipt_params("transactionId" => "txn-#{bad_order}", "orderNumber" => bad_order)
        expect {
          get payment_receipt_path, params: params
        }.not_to raise_error

        expect(response).to redirect_to(new_user_session_path)
        expect(Payment.count).to eq(0)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # CSRF: payment_receipt must not skip authenticity verification (CodeQL fix).
  # GET callbacks from Nelnet remain allowed; unauthenticated POSTs without a
  # token are rejected via ApplicationController's InvalidAuthenticityToken handler.
  # ---------------------------------------------------------------------------
  describe "payment_receipt CSRF protection", :aggregate_failures do
    around do |example|
      previous = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      example.run
    ensure
      ActionController::Base.allow_forgery_protection = previous
    end

    before do
      allow(Rails.application).to receive(:credentials).and_return(nelnet_credentials)
      create(:payment_request, user: user, order_number: order_number, amount_cents: 10_000,
        request_timestamp: 1_771_827_677_567, camp_year: camp_config.camp_year)
      allow_any_instance_of(Payment).to receive(:set_status).and_return(nil)
    end

    it "still accepts GET Nelnet redirects without a CSRF token" do
      params = nelnet_receipt_params("transactionId" => "csrf-get-1")

      expect {
        get payment_receipt_path, params: params
      }.to change(Payment, :count).by(1)

      expect(response).to have_http_status(:found)
      expect(flash[:notice]).to include("successfully recorded")
    end

    it "rejects POST without an authenticity token" do
      params = nelnet_receipt_params("transactionId" => "csrf-post-1")

      expect {
        post payment_receipt_path, params: params
      }.not_to change(Payment, :count)

      expect(response).to redirect_to(new_user_session_path)
      expect(flash[:alert]).to include("session expired")
    end
  end
end
