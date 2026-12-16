# frozen_string_literal: true

require "rails_helper"

RSpec.describe NelnetGateway do
  let(:config) do
    {
      SERVICE_SELECTOR: "PRODUCTION",
      DEVELOPMENT_URL: "https://qa.example.test/pay",
      DEVELOPMENT_REDIRECT_URL: "https://qa.example.test/return",
      DEVELOPMENT_KEY: "qa-key",
      PRODUCTION_URL: "https://production.example.test/pay",
      PRODUCTION_REDIRECT_URL: "https://production.example.test/return",
      PRODUCTION_KEY: "production-key"
    }
  end
  let(:gateway) { described_class.new }

  before do
    allow(Rails.application).to receive(:credentials).and_return(double(NELNET_SERVICE: config))
  end

  describe "merchant configuration" do
    # Only build the URL. All hosts and keys are fictitious.
    [
      %w[production PRODUCTION production],
      %w[production QA qa],
      %w[staging PRODUCTION qa],
      %w[development PRODUCTION qa]
    ].each do |environment, selector, merchant|
      it "uses the #{merchant} URLs and signing key in #{environment} with selector #{selector}" do
        allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new(environment))
        config[:SERVICE_SELECTOR] = selector

        url = gateway.checkout_url(order_number: "order-42", amount_cents: 10_000, timestamp: 1_797_266_312_783)
        endpoint, query = url.split("?", 2)
        fields = URI.decode_www_form(query).to_h
        signature = fields.delete("hash")

        expect(endpoint).to eq("https://#{merchant}.example.test/pay")
        expect(fields["redirectUrl"]).to eq("https://#{merchant}.example.test/return")
        expect(signature).to eq(Digest::SHA256.hexdigest(fields.values.join + "#{merchant}-key"))
        expect(url).not_to include("production-key", "qa-key")
      end
    end

    it "does not fall back to QA when the production key is absent" do
      config.delete(:PRODUCTION_KEY)
      expect { described_class.new }.to raise_error(KeyError, /PRODUCTION_KEY/)
    end

    it "refuses a blank merchant key before building a checkout" do
      config[:PRODUCTION_KEY] = " "
      expect { described_class.new }.to raise_error(KeyError, "Nelnet merchant key is missing")
    end
  end

  describe "#verified_receipt" do
    let(:fields) do
      {
        "transactionStatus" => "1",
        "transactionId" => "71000321",
        "transactionTotalAmount" => "10000",
        "orderNumber" => "order-42",
        "orderType" => "MMSS Univ of Michigan",
        "timestamp" => "1797266414707",
        "transactionDate" => "202612141140"
      }
    end

    # Sign the altered fields so a bad digest cannot mask a missing format check.
    def signed_pairs(receipt, key: "production-key")
      receipt.to_a + [["hash", Digest::SHA256.hexdigest(receipt.values.join + key)]]
    end

    it "accepts a production signature and rejects the same receipt signed with the QA key" do
      pairs = signed_pairs(fields)
      expect(gateway.verified_receipt(pairs)).to eq(pairs.to_h)
      expect(gateway.verified_receipt(signed_pairs(fields, key: "qa-key"))).to be_nil
    end

    %w[transactionStatus transactionId transactionTotalAmount orderNumber orderType timestamp].each do |name|
      it "rejects a signed receipt missing #{name}" do
        expect(gateway.verified_receipt(signed_pairs(fields.except(name)))).to be_nil
      end
    end

    {
      "transactionId" => " ",
      "orderType" => "Another merchant",
      "timestamp" => "1797266414",
      "transactionTotalAmount" => "10000.00"
    }.each do |name, value|
      it "rejects a signed receipt with invalid #{name}" do
        expect(gateway.verified_receipt(signed_pairs(fields.merge(name => value)))).to be_nil
      end
    end
  end
end
