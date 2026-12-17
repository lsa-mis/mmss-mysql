# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Course preferences enrollment resolution", type: :request do
  let!(:camp_config) { create(:camp_configuration, :active, camp_year: Date.current.year) }

  before do
    CampConfiguration.update_all(active: false)
    camp_config.update!(active: true)
  end

  it "redirects to home when the user has no current-year enrollment (no NoMethodError)" do
    user = create(:user)
    sign_in user

    get course_preferences_path

    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to eq("No current enrollment found.")
  end

  it "lists selected courses when the session description has surrounding spaces" do
    user = create(:user)
    sessions = [1, 2, 3].map do |number|
      create(:camp_occurrence, camp_configuration: camp_config, description: "Session #{number}", active: true)
    end
    # update_column skips the strip-on-save callback, matching a row saved before that callback.
    sessions[0].update_column(:description, "Session 1 ")
    sessions[1].update_column(:description, " Session 2")
    sessions[2].update_column(:description, " Session 3 ")
    courses = sessions.map.with_index(1) do |session, number|
      create(:course, camp_occurrence: session, status: "open", title: "Padded Session #{number} Course", faculty_uniqname: "padded#{number}")
    end
    enrollment = create(:enrollment, user: user, campyear: camp_config.camp_year,
      session_registration_ids: sessions.map(&:id),
      course_registration_ids: courses.map(&:id))
    sign_in user

    get enrollment_course_preferences_path(enrollment)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Padded Session 1 Course")
    expect(response.body).to include("Padded Session 2 Course")
    expect(response.body).to include("Padded Session 3 Course")
    expect(response.body).not_to include("No session courses were found")
  end

  it "redirects to home when enrollment_id does not belong to the current user" do
    owner = create(:user)
    enrollment = create(:enrollment, user: owner, campyear: camp_config.camp_year)
    other = create(:user)
    sign_in other

    get enrollment_course_preferences_path(enrollment)

    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to eq("No current enrollment found.")
  end
end
