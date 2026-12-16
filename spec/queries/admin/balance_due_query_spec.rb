# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admin::BalanceDueQuery do
  let(:camp) { CampConfiguration.active.first }
  let(:session) { CampOccurrence.active.no_any_session.first }

  def accepted_enrollment(payments: [])
    user = create(:user, :with_applicant_detail)
    enrollment = create(:enrollment, :accepted, user: user)
    create(:session_assignment, :accepted, enrollment: enrollment, camp_occurrence: session)
    payments.each { |attrs| create(:payment, user: user, camp_year: enrollment.campyear, **attrs) }
    enrollment.update_columns(application_status: "offer accepted", offer_status: "accepted")
    enrollment
  end

  before { create(:enrollment) } # ensures camp/session/course seed data exists

  it "matches PaymentState#balance_due, including activities, awarded aid and successful payments" do
    enrollment = accepted_enrollment(payments: [{total_amount: "3000", transaction_status: "1"},
      {total_amount: "9999", transaction_status: "2"}])
    activity = create(:activity, camp_occurrence: session, cost_cents: 2_500)
    create(:enrollment_activity, enrollment: enrollment, activity: activity)
    create(:financial_aid, enrollment: enrollment, status: "awarded", amount_cents: 1_000)

    query = described_class.new(camp)
    row = query.enrollments(limit: 20).first

    expect(row).to eq(enrollment)
    expect(row.balance_due_cents.to_i).to eq(PaymentState.new(enrollment).balance_due)
    expect(row.balance_due_cents.to_i).to eq(session.cost_cents + 2_500 + camp.application_fee_cents - 1_000 - 3_000)
    expect(query.count).to eq(1)
  end

  it "keeps the application fee payable in checkout, the dashboard, and the CSV when aid exceeds tuition" do
    enrollment = accepted_enrollment
    create(:financial_aid, enrollment: enrollment, status: "awarded", amount_cents: session.cost_cents + 2500)

    expect(PaymentState.new(enrollment).balance_due).to eq(camp.application_fee_cents)
    expect(described_class.new(camp).enrollments(limit: 20).sole.balance_due_cents.to_i).to eq(camp.application_fee_cents)
    expect(Admin::Reports::OfferAcceptedWithBalanceDue.new(camp).rows.sole.last).to eq(Money.new(camp.application_fee_cents))
  end

  it "excludes fully paid applications, other statuses and other camp years" do
    owing = accepted_enrollment
    paid = accepted_enrollment(payments: [{transaction_status: "1", total_amount: (session.cost_cents + camp.application_fee_cents).to_s}])
    expect(PaymentState.new(paid).balance_due).to eq(0)
    create(:enrollment, :enrolled, user: create(:user, :with_applicant_detail))

    query = described_class.new(camp)

    expect(query.enrollments(limit: 20)).to eq([owing])
    expect(query.count).to eq(1)
  end

  it "orders by applicant name and honours the limit" do
    first = accepted_enrollment
    second = accepted_enrollment
    first.applicant_detail.update!(lastname: "Zed")
    second.applicant_detail.update!(lastname: "Abel")

    query = described_class.new(camp)

    expect(query.enrollments(limit: 20)).to eq([second, first])
    expect(query.enrollments(limit: 1)).to eq([second])
    expect(query.count).to eq(2)
  end

  describe ".with_balance_due" do
    it "adds balance_due_cents to any Enrollment relation, matching PaymentState for every row" do
      owing = accepted_enrollment(payments: [{total_amount: "1500", transaction_status: "1"}])
      plain = create(:enrollment, user: create(:user, :with_applicant_detail))

      rows = described_class.with_balance_due(Enrollment.where(id: [owing.id, plain.id]).order(:id)).to_a

      expect(rows.map(&:id)).to eq([owing.id, plain.id])
      rows.each { |row| expect(row.balance_due_cents.to_i).to eq(PaymentState.new(row).balance_due) }
      expect(rows.first.balance_due_cents.to_i).to eq(session.cost_cents + camp.application_fee_cents - 1_500)
      expect(described_class.with_balance_due(Enrollment.all).count(:all)).to eq(Enrollment.count)
    end
  end

  it "is empty without an active camp" do
    query = described_class.new(nil)

    expect(query.enrollments(limit: 20)).to eq([])
    expect(query.count).to eq(0)
  end
end
