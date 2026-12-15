# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Payment callbacks", type: :model do
  let!(:camp_config) { create(:camp_configuration, :active, camp_year: Date.current.year, application_fee_cents: 1000) }
  let(:user) { create(:user, :with_applicant_detail) }
  let!(:enrollment) { create(:enrollment, user: user, campyear: camp_config.camp_year) }

  def build_payment(attrs = {})
    build(:payment, {user: user, transaction_status: "1", camp_year: camp_config.camp_year}.merge(attrs))
  end

  it "on first successful payment (fee required) sets status submitted and sends app_complete email when no recupload" do
    # Ensure fee required is true for current enrollment
    enrollment.update!(application_fee_required: true)

    expect(RegistrationMailer).to receive(:app_complete_email).with(user).and_return(double(deliver_now: true))

    payment = build_payment
    expect { payment.save! }.to change { Payment.count }.by(1)

    expect(enrollment.reload.application_status).to eq("submitted")
    expect(enrollment.application_status_updated_on).to eq(Date.current)
  end

  it "sends one confirmation when a second checkout completes during delivery" do
    # Interleave the callbacks deterministically, without sleeping or sharing a test transaction across threads.
    delivery = double("confirmation")
    allow(RegistrationMailer).to receive(:app_complete_email).with(user).and_return(delivery)
    deliveries = 0
    allow(delivery).to receive(:deliver_now) do
      deliveries += 1
      build_payment(total_amount: "1000").save! if deliveries == 1
    end

    expect { build_payment(total_amount: "1000").save! }.to change(Payment, :count).by(2)
    expect(enrollment.reload.application_status).to eq("submitted")
    expect(deliveries).to eq(1)
  end

  it "rechecks a stale enrollment before claiming the submission" do
    stale = Enrollment.find(enrollment.id)
    enrollment.transition_application_status!("submitted")
    allow(user.enrollments).to receive(:current_camp_year_applications).and_return([stale])

    expect(RegistrationMailer).not_to receive(:app_complete_email)
    build_payment(total_amount: "1000").save!
    expect(enrollment.reload.application_status).to eq("submitted")
  end

  it "on first successful payment + recupload sets application complete" do
    enrollment.update!(application_fee_required: true)
    # Create recommendation + recupload
    recommendation = create(:recommendation, enrollment: enrollment)
    create(:recupload, recommendation: recommendation)

    expect(RegistrationMailer).to receive(:app_complete_email).with(user).and_return(double(deliver_now: true))

    payment = build_payment
    payment.save!

    expect(enrollment.reload.application_status).to eq("application complete")
    expect(enrollment.application_status_updated_on).to eq(Date.current)
  end

  context "with a partial fee payment already marked submitted by the previous callback" do
    before do
      build_payment(total_amount: "400").save!
      enrollment.update!(application_status: "submitted")
      create(:recupload, recommendation: create(:recommendation, enrollment: enrollment))
    end

    it "completes the application when the final payment clears without sending another submission email" do
      expect(enrollment.reload.application_status).to eq("submitted")
      expect(RegistrationMailer).not_to receive(:app_complete_email)
      build_payment(total_amount: "600").save!
      expect(enrollment.reload.application_status).to eq("application complete")
    end

    it "preserves a later admissions decision when the remaining fee is paid" do
      enrollment.update!(application_status: "offer accepted")
      expect(RegistrationMailer).not_to receive(:app_complete_email)
      build_payment(total_amount: "600").save!
      expect(enrollment.reload.application_status).to eq("offer accepted")
    end
  end

  it "does not change status on subsequent successful payments (until enrolled condition met)" do
    enrollment.update!(application_fee_required: true)
    create(:payment, user: user, transaction_status: "1", camp_year: camp_config.camp_year)
    expect(enrollment.reload.application_status).to be_in(["submitted", "application complete"])

    expect {
      create(:payment, user: user, transaction_status: "1", camp_year: camp_config.camp_year)
    }.not_to change { enrollment.reload.application_status }
  end

  it "sets enrolled when balance_due is 0 and camp_doc_form_completed is true" do
    # Ensure PaymentState balance uses a stable active camp and 0 balance
    allow_any_instance_of(PaymentState).to receive(:balance_due).and_return(0)
    enrollment.update!(camp_doc_form_completed: true)

    payment = build_payment
    # Also ensure Payment callback path sees zero due
    allow_any_instance_of(Payment).to receive(:balance_due).and_return(0)

    payment.save!
    expect(enrollment.reload.application_status).to eq("enrolled")
  end

  it "enforces unique transaction_id" do
    tid = "TXN-#{SecureRandom.hex(4)}"
    create(:payment, user: user, transaction_id: tid, camp_year: camp_config.camp_year)
    dup = build(:payment, user: user, transaction_id: tid, camp_year: camp_config.camp_year)
    expect(dup).not_to be_valid
    expect(dup.errors[:transaction_id]).to be_present
  end
end
