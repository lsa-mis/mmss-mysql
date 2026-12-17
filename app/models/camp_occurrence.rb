# frozen_string_literal: true

# == Schema Information
#
# Table name: camp_occurrences
#
#  id                    :bigint           not null, primary key
#  camp_configuration_id :bigint           not null
#  description           :string(255)      not null
#  begin_date            :date             not null
#  end_date              :date             not null
#  active                :boolean          default(FALSE), not null
#  created_at            :datetime         not null
#  updated_at            :datetime         not null
#  cost_cents            :integer
#
# Indexes
#
#  index_camp_occurrences_on_camp_configuration_id  (camp_configuration_id)
#
# Foreign Keys
#
#  fk_rails_...  (camp_configuration_id => camp_configurations.id)
#
class CampOccurrence < ApplicationRecord
  include MoneyRails::ActionViewExtension
  include AdminCommentable

  belongs_to :camp_configuration
  # Existing rows may already have a padded description ("Session 1 "). New and edited
  # records should not keep those spaces; the enrollment form also strips when matching.
  before_validation :strip_description

  has_many :activities, dependent: :destroy
  has_many :courses, dependent: :destroy

  has_many :session_activities, dependent: :destroy
  has_many :enrollments, through: :session_activities

  has_many :session_assignments, dependent: :destroy

  validates :description, presence: true
  validates :begin_date, presence: true, format: {with: ConstantData::VALID_DATE_REGEX}
  validates :end_date, presence: true, format: {with: ConstantData::VALID_DATE_REGEX}
  validates :cost_cents, presence: true, numericality: {only_integer: true}

  monetize :cost_cents

  scope :active, -> { where(active: true).order(description: :asc) }
  scope :no_any_session, -> { where.not(description: "Any Session") }

  scope :session_description, ->(description = "") { where(description: description).active.first }

  def description_with_date
    if description == "Any Session"
      description.to_s
    else
      "#{description} -- #{begin_date} until #{end_date}"
    end
  end

  def description_with_date_and_price
    if description == "Any Session"
      description.to_s
    else
      "#{description} -- #{begin_date} until #{end_date} -- #{humanized_money_with_symbol(cost)}"
    end
  end

  def display_name
    "#{description} - #{begin_date} to #{end_date}" # or whatever column you want
  end

  def description_with_month_and_day
    "#{description}: #{begin_date.strftime("%B %d")} to #{end_date.strftime("%B %d")}"
  end

  private

  def strip_description
    self.description = description.strip if description.is_a?(String)
  end
end
