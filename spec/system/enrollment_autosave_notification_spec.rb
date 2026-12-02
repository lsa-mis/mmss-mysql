# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Enrollment autosave notification", type: :system, js: true do
  it "labels the dismiss button and supports both keyboard activation keys" do
    enrollment = create(:enrollment, user: create(:user, :with_applicant_detail))
    login_as(enrollment.user, scope: :user, run_callbacks: false)
    visit edit_enrollment_path(enrollment)

    [:space, :enter].each do |key|
      page.refresh
      dismiss = find("#autosave-restore-message button")
      expect(dismiss.native.accessible_name).to eq("Dismiss notification")
      expect(dismiss[:type]).to eq("button")
      dismiss.send_keys(key)
      expect(page).to have_no_css("#autosave-restore-message")
      expect(page).to have_current_path(edit_enrollment_path(enrollment))
    end
  end
end
