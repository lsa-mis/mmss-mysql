# frozen_string_literal: true

require "rails_helper"

# Public applicant controllers must scope every lookup through current_user's enrollments: a
# signed-in applicant can never read, change or create records against another applicant's
# enrollment (a foreign id is a 404, a foreign enrollment_id in the form is ignored).
RSpec.describe "Applicant-facing controllers scope records to the signed-in user", type: :request do
  let(:user_a) { create(:user, :with_applicant_detail) }
  let(:user_b) { create(:user, :with_applicant_detail) }
  let!(:enrollment_a) { create(:enrollment, user: user_a) }
  let!(:enrollment_b) { create(:enrollment, user: user_b) }
  let(:session) { CampOccurrence.active.first }

  # Devise's `sign_in` only sets up the next request; a normal request first writes the session
  # cookie so it survives the 404 responses (the exceptions app does not commit the session).
  before do
    sign_in user_a
    get root_path
  end

  describe "TravelsController" do
    let!(:travel_b) { create(:travel, enrollment: enrollment_b, note: "private note") }
    let(:travel_attributes) do
      {arrival_session: session.description_with_month_and_day, depart_session: session.description_with_month_and_day,
       arrival_transport: "Bus", depart_transport: "Bus"}
    end

    it "keeps the applicant's own travel pages working" do
      travel_a = create(:travel, enrollment: enrollment_a)

      get new_enrollment_travel_path(enrollment_a)
      expect(response).to have_http_status(:ok)

      get enrollment_travel_path(enrollment_a, travel_a)
      expect(response).to have_http_status(:ok)

      expect { post enrollment_travels_path(enrollment_a), params: {travel: travel_attributes} }.to change(Travel, :count).by(1)
      expect(Travel.last.enrollment).to eq(enrollment_a)
    end

    it "404s on another applicant's enrollment for show, new, edit, update and create" do
      get enrollment_travel_path(enrollment_b, travel_b)
      expect(response).to have_http_status(:not_found)

      get new_enrollment_travel_path(enrollment_b)
      expect(response).to have_http_status(:not_found)

      get edit_enrollment_travel_path(enrollment_b, travel_b)
      expect(response).to have_http_status(:not_found)

      patch enrollment_travel_path(enrollment_b, travel_b), params: {travel: {note: "tampered"}}
      expect(response).to have_http_status(:not_found)
      expect(travel_b.reload.note).to eq("private note")

      expect { post enrollment_travels_path(enrollment_b), params: {travel: travel_attributes} }.not_to change(Travel, :count)
      expect(response).to have_http_status(:not_found)
    end

    it "404s on another applicant's travel id even under the caller's own enrollment" do
      get enrollment_travel_path(enrollment_a, travel_b)
      expect(response).to have_http_status(:not_found)
    end

    it "ignores a client-supplied enrollment_id on create" do
      post enrollment_travels_path(enrollment_a), params: {travel: travel_attributes.merge(enrollment_id: enrollment_b.id)}

      expect(Travel.last.enrollment).to eq(enrollment_a)
    end

    it "redirects admins (no applicant session) to the applicant login" do
      sign_out user_a
      sign_in create(:admin)
      get root_path

      get new_enrollment_travel_path(enrollment_a)
      expect(response).to redirect_to(new_user_session_path)
    end
  end

  describe "RecommendationsController" do
    let!(:recommendation_b) { create(:recommendation, enrollment: enrollment_b, organization: "Private School") }
    let(:recommendation_attributes) { {email: "rec@example.com", firstname: "Alan", lastname: "Turing", organization: "Bletchley"} }

    it "confirms a fee-waived submission once, even after the letter arrives" do
      enrollment_a.update!(application_fee_required: false)
      expect(RegistrationMailer).to receive(:app_complete_email).with(user_a).once.and_call_original

      post enrollment_recommendations_path(enrollment_a), params: {recommendation: recommendation_attributes}
      expect(enrollment_a.reload.application_status).to eq("submitted")
      create(:recupload, recommendation: enrollment_a.recommendation)
      expect(enrollment_a.reload.application_status).to eq("application complete")
    end

    it "keeps the applicant's own recommendation flow working" do
      get new_enrollment_recommendation_path(enrollment_a)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("recommendation[enrollment_id]")

      expect do
        post enrollment_recommendations_path(enrollment_a), params: {recommendation: recommendation_attributes}
      end.to change(Recommendation, :count).by(1)
      expect(Recommendation.last.enrollment).to eq(enrollment_a)

      recommendation_a = Recommendation.last
      get recommendation_path(recommendation_a)
      expect(response).to have_http_status(:ok)
      get edit_recommendation_path(recommendation_a)
      expect(response).to have_http_status(:ok)
      patch recommendation_path(recommendation_a), params: {recommendation: {organization: "Manchester"}}
      expect(response).to redirect_to(recommendation_path(recommendation_a))
      expect(recommendation_a.reload.organization).to eq("Manchester")
    end

    it "404s on another applicant's recommendation for show, edit and update" do
      get recommendation_path(recommendation_b)
      expect(response).to have_http_status(:not_found)

      get enrollment_recommendation_path(enrollment_b, recommendation_b)
      expect(response).to have_http_status(:not_found)

      get edit_recommendation_path(recommendation_b)
      expect(response).to have_http_status(:not_found)

      patch recommendation_path(recommendation_b), params: {recommendation: {organization: "tampered"}}
      expect(response).to have_http_status(:not_found)
      expect(recommendation_b.reload.organization).to eq("Private School")
    end

    it "constrains nested routes to the routed enrollment, even between the user's own enrollments" do
      create(:camp_configuration, camp_year: 2019, active: false)
      old_enrollment = create(:enrollment, user: user_a, campyear: 2019)
      old_recommendation = create(:recommendation, enrollment: old_enrollment)

      get enrollment_recommendation_path(old_enrollment, old_recommendation)
      expect(response).to have_http_status(:ok)

      get enrollment_recommendation_path(enrollment_a, old_recommendation)
      expect(response).to have_http_status(:not_found)

      patch enrollment_recommendation_path(enrollment_a, old_recommendation), params: {recommendation: {organization: "tampered"}}
      expect(response).to have_http_status(:not_found)
      expect(old_recommendation.reload.organization).not_to eq("tampered")
    end

    it "cannot create a recommendation for another applicant's enrollment" do
      recommendation_b.destroy!

      expect do
        post enrollment_recommendations_path(enrollment_b), params: {recommendation: recommendation_attributes}
      end.not_to change(Recommendation, :count)
      expect(response).to have_http_status(:not_found)

      get new_enrollment_recommendation_path(enrollment_b)
      expect(response).to have_http_status(:not_found)
    end

    it "ignores a client-supplied enrollment_id on create" do
      post enrollment_recommendations_path(enrollment_a), params: {recommendation: recommendation_attributes.merge(enrollment_id: enrollment_b.id)}

      expect(Recommendation.last.enrollment).to eq(enrollment_a)
      expect(enrollment_b.reload.recommendation).to eq(recommendation_b)
    end
  end

  describe "SessionAssignmentsController" do
    let!(:assignment_b) { create(:session_assignment, enrollment: enrollment_b, camp_occurrence: session) }

    it "404s when accepting or declining another applicant's session offer" do
      post accept_session_offer_path(assignment_b)
      expect(response).to have_http_status(:not_found)
      expect(assignment_b.reload.offer_status).to be_nil

      post decline_session_offer_path(assignment_b)
      expect(response).to have_http_status(:not_found)
      expect(assignment_b.reload.offer_status).to be_nil
    end

    it "still lets the applicant answer their own offer" do
      enrollment_a.update_columns(application_status: "offer accepted", offer_status: "offered")
      assignment_a = create(:session_assignment, enrollment: enrollment_a, camp_occurrence: session)

      post decline_session_offer_path(assignment_a)

      expect(response).to redirect_to(root_path)
      expect(assignment_a.reload.offer_status).to eq("declined")
    end
  end

  describe "RecuploadsController (recommender token flow, no login)" do
    let!(:recommendation_a) { create(:recommendation, enrollment: enrollment_a) }
    let!(:recommendation_b) { create(:recommendation, enrollment: enrollment_b) }
    let(:token_for_a) { recommendation_a.upload_token }

    before { sign_out user_a }

    it "attaches the letter to the recommendation the emailed link resolves to, ignoring a submitted recommendation_id" do
      expect do
        post recuploads_path, params: {token: token_for_a,
                                       recupload: {recommendation_id: recommendation_b.id, authorname: "Prof. X", studentname: "Ada",
                                                   letter: "A fine student."}}
      end.to change(Recupload, :count).by(1)

      expect(response).to redirect_to(recupload_success_path)
      expect(Recupload.last.recommendation).to eq(recommendation_a)
      expect(recommendation_b.reload.recupload).to be_nil
    end

    it "renders no recommendation_id field on the upload form" do
      get new_recupload_path, params: {token: token_for_a}

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("recupload[recommendation_id]")
    end

    it "never resolves another applicant's recommendation from its id (the legacy hash link)" do
      get new_recupload_path, params: {hash: "x_nGklDoc2egIkzFxr0U#{recommendation_b.id}"}
      expect(response).to have_http_status(:not_found)

      get new_recupload_path, params: {token: recommendation_b.id.to_s}
      expect(response).to have_http_status(:not_found)
    end

    it "re-renders the form on validation errors" do
      post recuploads_path, params: {token: token_for_a, recupload: {authorname: "", studentname: "", letter: ""}}

      expect(response).to have_http_status(:unprocessable_content)
      expect(Recupload.count).to eq(0)
    end
  end

  describe "ApplicantDetailsController" do
    it "ignores a client-supplied user_id on update (the record stays with the signed-in applicant)" do
      detail_a = user_a.applicant_detail

      patch applicant_detail_path(detail_a), params: {applicant_detail: {city: "Detroit", user_id: user_b.id}}

      expect(response).to redirect_to(root_path)
      detail_a.reload
      expect(detail_a.city).to eq("Detroit")
      expect(detail_a.user).to eq(user_a)
      expect(user_b.reload.applicant_detail).to be_present
    end

    it "ignores a client-supplied user_id on create" do
      user_c = create(:user)
      sign_in user_c
      get root_path

      attrs = attributes_for(:applicant_detail).except(:ensure_demographic)
        .merge(gender: Gender.first.id.to_s, demographic_id: Demographic.first.id,
          parentemail: "guardian-c@example.com", user_id: user_b.id)
      post applicant_details_path, params: {applicant_detail: attrs}

      expect(response).to redirect_to(root_path)
      expect(user_c.reload.applicant_detail).to be_present
      expect(ApplicantDetail.where(user_id: user_b.id).count).to eq(1)
    end

    it "sends an applicant without details to the new form instead of failing" do
      user_c = create(:user)
      sign_in user_c
      get root_path

      get edit_applicant_detail_path(user_c)

      expect(response).to redirect_to(new_applicant_detail_path)
    end
  end

  describe "FinancialAidsController" do
    it "redirects an applicant without a current application instead of failing" do
      user_c = create(:user, :with_applicant_detail)
      sign_in user_c
      get root_path

      get new_financial_aid_path

      expect(response).to redirect_to(root_path)
      expect(flash[:alert]).to include("No current application")
    end

    it "creates the request against the applicant's own enrollment whatever enrollment_id the form sends" do
      post financial_aids_path, params: {financial_aid: {enrollment_id: enrollment_b.id, note: "help", adjusted_gross_income: 10_000}}

      expect(FinancialAid.last.enrollment).to eq(enrollment_a)
    end

    it "404s on another applicant's financial aid request" do
      aid_b = create(:financial_aid, enrollment: enrollment_b)

      get financial_aid_path(aid_b)
      expect(response).to have_http_status(:not_found)

      patch financial_aid_path(aid_b), params: {financial_aid: {note: "tampered", enrollment_id: enrollment_a.id}}
      expect(response).to have_http_status(:not_found)
      expect(aid_b.reload.enrollment).to eq(enrollment_b)
    end

    it "never accepts the award fields (amount, source, status, deadline) from an applicant" do
      post financial_aids_path, params: {
        financial_aid: {note: "help", adjusted_gross_income: 10_000, amount_cents: 500_000, source: "Self-award",
                        status: "awarded", payments_deadline: Date.current}
      }

      aid = FinancialAid.last
      expect(aid.enrollment).to eq(enrollment_a)
      expect(aid.amount_cents).to eq(0)
      expect(aid.source).to be_blank
      expect(aid.status).not_to eq("awarded")
      expect(aid.payments_deadline).to be_nil

      patch financial_aid_path(aid), params: {financial_aid: {note: "updated", amount_cents: 500_000, status: "awarded"}}
      expect(aid.reload.note).to eq("updated")
      expect(aid.amount_cents).to eq(0)
      expect(aid.status).not_to eq("awarded")
    end
  end

  describe "EnrollmentsController" do
    it "ignores the owner and the admin-only status columns in the application form" do
      original_campyear = enrollment_a.campyear

      patch enrollment_path(enrollment_a), params: {
        enrollment: {room_mate_request: "Sam", user_id: user_b.id, application_status: "enrolled",
                     offer_status: "accepted", notes: "self-note", partner_program: "VIP",
                     camp_doc_form_completed: true, campyear: original_campyear - 1}
      }

      enrollment_a.reload
      expect(enrollment_a.room_mate_request).to eq("Sam")
      expect(enrollment_a.user).to eq(user_a)
      expect(enrollment_a.application_status).to be_nil
      expect(enrollment_a.offer_status).to be_nil
      expect(enrollment_a.notes).to be_nil
      expect(enrollment_a.partner_program).to be_nil
      expect(enrollment_a.camp_doc_form_completed).to be(false)
      expect(enrollment_a.campyear).to eq(original_campyear)
    end

    it "has no index or destroy (the admin listing is /admin/applications)" do
      get "/enrollments"
      expect(response).to have_http_status(:not_found)

      expect { delete enrollment_path(enrollment_a) }.not_to change(Enrollment, :count)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "admin sessions on applicant pages" do
    # Admins have no current_user; every applicant-facing controller requires an applicant session
    # (the old devise_group let admins in and then failed or fell into admin-only branches).
    it "redirects an admin-only session to the applicant sign-in" do
      sign_out user_a
      sign_in create(:admin)
      get admin_root_path

      {new_financial_aid_path => FinancialAid, new_enrollment_path => Enrollment, all_payments_path => nil,
       new_feedback_path => Feedback, enrollment_course_preferences_path(enrollment_a) => CoursePreference,
       edit_applicant_detail_path(user_a.applicant_detail) => ApplicantDetail}.each_key do |path|
        get path
        expect(response).to redirect_to(new_user_session_path), "expected #{path} to require an applicant session"
      end
    end
  end
end
