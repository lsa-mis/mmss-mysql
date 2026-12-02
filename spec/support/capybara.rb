# frozen_string_literal: true

require "capybara/rspec"
require "selenium-webdriver"

Selenium::WebDriver.logger.level = :error

# Capybara 3.40's Chrome reset uses a wildcard origin that Chrome 158 rejects.
Capybara.register_driver :selenium_firefox do |app|
  options = Selenium::WebDriver::Firefox::Options.new
  options.add_argument("-headless") if ENV["SHOW_BROWSER"].blank?

  Capybara::Selenium::Driver.new(app, browser: :firefox, options: options)
end

Capybara.javascript_driver = :selenium_firefox

RSpec.configure do |config|
  config.before(:each, type: :system) do
    driven_by(Capybara.javascript_driver)
  end
end
