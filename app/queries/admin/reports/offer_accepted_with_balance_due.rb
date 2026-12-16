# frozen_string_literal: true

# Balance due is computed in SQL with the same arithmetic as PaymentState#balance_due and
# Admin::BalanceDueQuery: accepted session costs + costs of activities in those sessions
# minus aid up to those costs, plus the required application fee, minus successful payments.
class Admin::Reports::OfferAcceptedWithBalanceDue < Admin::Reports::Base
  self.label = "Offer Accepted with Balance Due"
  self.description = "Applicants who accepted their offer for the camp year, with date of birth, gender, parent " \
                     "email and the balance still due."
  self.csv_title = "offer_accepted_with_balance_due"
  self.sql = <<~SQL
    SELECT
      CONCAT(REPLACE(ad.firstname, ',', ' '), ' ', REPLACE(ad.lastname, ',', ' ')) AS name,
      DATE_FORMAT(ad.birthdate, '%Y-%m-%d') AS 'date_of_birth',
      (CASE WHEN ad.gender = '' THEN NULL ELSE
      (SELECT genders.name FROM genders WHERE CAST(ad.gender AS UNSIGNED) = genders.id) END) as gender,
      ad.parentemail AS 'parent_email',
      (#{Admin::BalanceDueQuery::BALANCE_SQL}) AS 'balance_due'
      FROM enrollments
      LEFT JOIN users AS u ON enrollments.user_id = u.id
      LEFT JOIN applicant_details AS ad ON ad.user_id = enrollments.user_id
      WHERE enrollments.application_status = 'offer accepted'
      AND enrollments.campyear = :camp_year
      ORDER BY name
  SQL

  private

  def transform_row(row)
    index = column_index(:balance_due)
    row[index] = money(row[index])
    row
  end
end
