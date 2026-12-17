# frozen_string_literal: true

require "rails_helper"

RSpec.describe RecommendationMailer, type: :mailer do
  let(:user) { create(:user, :with_applicant_detail) }
  let(:enrollment) { create(:enrollment, user: user) }
  let(:recommendation) { create(:recommendation, enrollment: enrollment, email: "recommender@example.edu") }
  let(:mail) { described_class.with(recommendation: recommendation).request_email }

  describe "#request_email" do
    it "renders the headers" do
      expect(mail.to).to eq(["recommender@example.edu"])
      expect(mail.subject).to eq("University of Michigan - Michigan Math and Science Scholars: Recommendation Request for #{user.applicant_detail.firstname} #{user.applicant_detail.lastname}")
      expect(mail.header["X-SMTPAPI"].value).to include("clicktrack")
    end

    it "links the upload page with only the random token" do
      [mail.html_part, mail.text_part].each do |part|
        body = part.body.decoded
        expect(body).to include("/recuploads/new?token=#{recommendation.upload_token}")
        expect(body).not_to include("nGklDoc2egIkzFxr0U")
        expect(body).not_to include("hash=")
        expect(body).not_to include("id=#{user.applicant_detail.id}")
        expect(body).not_to include(CGI.escape(recommendation.email))
      end
    end

    # ApplicationMailer#default_url_options picks the host. config.action_mailer.default_url_options
    # does not, so these examples stub the env the mailer actually reads.
    describe "upload link host" do
      def upload_bodies
        [mail.html_part, mail.text_part].map { |part| part.body.decoded }
      end

      context "when Rails.env.staging?" do
        before do
          allow(Rails.env).to receive(:production?).and_return(false)
          allow(Rails.env).to receive(:staging?).and_return(true)
        end

        it "uses the staging host" do
          upload_bodies.each do |body|
            expect(body).to include("https://mmss-registration-staging.lsa.umich.edu/recuploads/new?token=#{recommendation.upload_token}")
            expect(body).not_to include("http://localhost:3000")
          end
        end
      end

      context "when Rails.env.production?" do
        before do
          allow(Rails.env).to receive(:production?).and_return(true)
          allow(Rails.env).to receive(:staging?).and_return(false)
        end

        it "uses the live host and not the staging host" do
          upload_bodies.each do |body|
            expect(body).to include("https://mmss-registration.math.lsa.umich.edu/recuploads/new?token=#{recommendation.upload_token}")
            expect(body).not_to include("mmss-registration-staging.lsa.umich.edu")
          end
        end
      end
    end

    it "tells the recommender when the link expires" do
      expected = recommendation.upload_token_expires_at.to_date.strftime("%B %-d, %Y")

      expect(mail.html_part.body.decoded).to include(expected)
      expect(mail.text_part.body.decoded).to include(expected)
    end

    # EmailErrorHandler rescues mailer exceptions (and re-raises only when raise_delivery_errors
    # is on), so a tokenless recommendation produces a logged error and an unaddressed message
    # rather than an email with a broken link.
    it "refuses to build a link for a recommendation without an active token" do
      recommendation.invalidate_upload_token!

      expect_no_link_built
    end

    it "refuses to build a link for an expired token" do
      recommendation.update_columns(upload_token_expires_at: 1.minute.ago)

      expect_no_link_built
    end

    it "refuses to build a link once a letter has been received, even with a stale token left in place" do
      create(:recupload, recommendation: recommendation)
      recommendation.update_columns(upload_token: "stale12345678901234567890")

      expect_no_link_built
    end

    def expect_no_link_built
      logged = []
      allow(Rails.logger).to receive(:error) { |msg| logged << msg }

      message = described_class.with(recommendation: recommendation).request_email.message

      expect(message.to).to be_nil
      expect(message.body.to_s).not_to include("recuploads/new")
      expect(logged.join("\n")).to include("no active upload token")
    end
  end
end
