require "test_helper"

# Goes through the real ParamsWrapper: it copies only Gadget's columns into params[:gadget].
class FlatBodyParamsTest < ActionDispatch::IntegrationTest
  teardown { ActionController::Base.allow_forgery_protection = @forgery }

  setup do
    @forgery = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = false
  end

  test "a flat JSON body keeps declared fields that are not model columns" do
    post "/api/gadgets", params: { title: "t", label_ids: [ "a" ], ignored: "no" }, as: :json

    assert_response :success
    assert_equal({ "title" => "t", "label_ids" => [ "a" ] }, response.parsed_body)
  end

  test "a flat JSON body of only non-column fields is read" do
    post "/api/gadgets?description=from-query", params: { label_ids: [ "a" ] }, as: :json

    assert_equal({ "label_ids" => [ "a" ] }, response.parsed_body)
  end

  test "a wrapper the client sends is used alone" do
    post "/api/gadgets", params: { gadget: { title: "t" }, label_ids: [ "a" ], description: "outside" }, as: :json

    assert_equal({ "title" => "t" }, response.parsed_body)
  end
end
