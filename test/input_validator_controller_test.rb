# frozen_string_literal: true

require "test_helper"

class InputValidatorControllerTest < ActionController::TestCase
  class EventsController < ActionController::API
    include OpenApiGenerator::ControllerDSL

    before_action { head :not_found if params[:hidden] }
    api_params :create, wrapped_in: :event, permit: { at: :datetime }

    # Reads params itself, like a controller that never calls `permitted`.
    def create
      render json: { at: params.dig(:event, :at) || params[:at] }
    end
  end

  tests EventsController

  setup do
    @previous = OpenApiGenerator.config.input_validator
    OpenApiGenerator.config.input_validator = ->(_type, value) { "is not a valid time." unless value == "ok" }
    @routes = ActionDispatch::Routing::RouteSet.new
    @routes.draw { post "events", to: "input_validator_controller_test/events#create" }
  end

  teardown { OpenApiGenerator.config.input_validator = @previous }

  test "checks a declared value even when the action does not call permitted" do
    post :create, params: { event: { at: "bad" } }, as: :json

    assert_response :unprocessable_entity
    error = response.parsed_body.fetch("errors").first
    assert_equal [ "validation_failed", "At is not a valid time.", "at" ],
      [ error["code"], error["message"], error.dig("details", "field") ]
  end

  test "lets a good value through" do
    post :create, params: { event: { at: "ok" } }, as: :json

    assert_response :success
  end

  test "before_actions answer first" do
    post :create, params: { hidden: true, event: { at: "bad" } }, as: :json

    assert_response :not_found
  end
end
