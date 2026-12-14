# frozen_string_literal: true

class PaymentState
  include ApplicantState

  def initialize(enrollment)
    @current_enrollment = enrollment
  end
end
