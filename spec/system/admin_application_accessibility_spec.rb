# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin application accessibility", type: :system, js: true do
  it "returns focus to the activated status filter and sortable header after navigation" do
    login_as(create(:admin), scope: :admin, run_callbacks: false)
    visit admin_applications_path

    enrolled = '[data-focus-preserve-id="admin-scope-enrolled"]'
    find(enrolled).send_keys(:enter)
    expect(page).to have_css("#{enrolled}[aria-current='page']:focus")
    page.driver.browser.action.send_keys(:tab).perform
    expect(page).to have_css('[data-focus-preserve-id="admin-scope-withdrawn"]:focus')

    applicant = '[data-focus-preserve-id="admin-sort-applicant"]'
    find(applicant).send_keys(:enter)
    expect(page).to have_css("th[aria-sort] #{applicant}:focus")
  end

  it "underlines the links in the application review content at rest" do
    enrollment = create(:enrollment, user: create(:user, :with_applicant_detail))
    login_as(create(:admin), scope: :admin, run_callbacks: false)
    visit admin_application_path(enrollment)

    expect(page).to have_link("Add Manual Payment")
    within("main") do
      all("a[href]", minimum: 1).each do |link|
        expect(link.native.css_value("text-decoration-line")).to include("underline"), link.text
      end
    end
  end
end
