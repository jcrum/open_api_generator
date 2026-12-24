# frozen_string_literal: true

require "test_helper"

class InputValidatorTest < ActiveSupport::TestCase
  setup do
    @previous = OpenApiGenerator.config.input_validator
    @seen = []
    OpenApiGenerator.config.input_validator = lambda do |type, value|
      @seen << [ type, value ]
      "is not a valid #{type}." unless value == "ok" || value == ""
    end
    @spec = OpenApiGenerator::InputSpec.new(action: :create, permit: {
      title: :string, due_on: :date, at: :datetime, days: [ :date ], owner: { born_on: :date },
      events: [ { at: :datetime } ]
    })
  end

  teardown { OpenApiGenerator.config.input_validator = @previous }

  test "checks declared date and datetime values only" do
    permit(title: "bad", due_on: "ok", at: "", days: [ "ok" ], owner: { born_on: nil }, events: [ { at: "ok" } ])

    assert_equal [ [ :date, "ok" ], [ :datetime, "" ], [ :date, "ok" ], [ :datetime, "ok" ] ], @seen
  end

  test "refuses every bad value by field" do
    error = assert_raises(OpenApiGenerator::InvalidInput) do
      permit(due_on: "bad", at: [ "ok" ], days: [ "ok", "bad" ], owner: { born_on: "bad" }, events: [ { at: "bad" } ])
    end

    assert_equal %w[due_on at days owner.born_on events.0.at], error.errors.map(&:field)
    assert_equal "Due on is not a valid date.", error.errors.first.message
  end

  test "keeps permitted output unchanged without a validator" do
    OpenApiGenerator.config.input_validator = nil

    assert_equal "anything", permit(due_on: "anything")[:due_on]
  end

  private

  def permit(hash)
    @spec.permit(ActionController::Parameters.new(hash))
  end
end
