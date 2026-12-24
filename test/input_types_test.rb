# frozen_string_literal: true

require "test_helper"

class InputTypesTest < ActiveSupport::TestCase
  setup do
    @spec = OpenApiGenerator::InputSpec.new(action: :create, permit: {
      title: :string, count: :integer, price: :decimal, size: :number, done: :boolean, owner_id: :uuid,
      tag_ids: [ :uuid ], names: [ :string ], detail: { count: :integer, names: [ :string ] },
      lines: [ { quantity: :decimal } ], revisions: {}
    })
  end

  test "keeps every lossless form" do
    [
      { title: "t", count: 5, price: 12.5, size: 1, done: true },
      { title: 5, count: "5", price: "12.50", size: "-1.5e3", done: "false", owner_id: "not-an-id!" },
      { title: true, count: 5.0, price: ".5", done: "0", tag_ids: [], names: [ "a", nil ] },
      { count: "", price: "", done: "on" },
      { title: nil, count: nil, tag_ids: nil, detail: nil, lines: nil, revisions: nil },
      { detail: {}, lines: [], revisions: { "a" => 1 } },
      { lines: { "0" => { quantity: "1" }, "1" => { quantity: 2 } } },
      { lines: { quantity: 1 } },
      { lines: [ "" ] },
      { undeclared: { deep: [ 1 ] } }
    ].each { |input| assert_nil errors_for(input), input.inspect }
  end

  test "refuses wrong shapes" do
    {
      { title: [ "a" ] } => "Title must be text.",
      { title: { a: 1 } } => "Title must be text.",
      { owner_id: [ "a" ] } => "Owner must be an id.",
      { tag_ids: "a" } => "Tag ids must be a list.",
      { tag_ids: { "0" => "a" } } => "Tag ids must be a list.",
      { tag_ids: [ "a", [ "b" ] ] } => "Tag ids must be an id.",
      { names: [ { a: 1 } ] } => "Names must be text.",
      { detail: "x" } => "Detail must be an object.",
      { detail: [ {} ] } => "Detail must be an object.",
      { revisions: "x" } => "Revisions must be an object.",
      { lines: "x" } => "Lines must be a list.",
      { lines: [ "x" ] } => "Lines must be an object."
    }.each { |input, message| assert_equal [ message ], errors_for(input)&.map(&:message), input.inspect }
  end

  test "refuses unparseable scalars by field" do
    input = { count: "five", price: "1,50", size: true, done: "no", owner_id: 7,
      detail: { count: 1.5 }, lines: [ { quantity: "1" }, { quantity: "a lot" } ] }

    assert_equal %w[count price size done owner_id detail.count lines.1.quantity], errors_for(input).map(&:field)
  end

  test "bounds the errors of a huge bad list and reads deep input" do
    deep = 2_000.times.reduce("x") { |value, _| [ value ] }

    assert_equal 1, errors_for(names: Array.new(10_000) { { a: 1 } }).size
    assert_equal OpenApiGenerator::InputSpec::MAX_INPUT_ERRORS, errors_for(lines: Array.new(10_000, "x")).size
    assert_equal %w[title], errors_for(title: deep).map(&:field)
  end

  test "validate_input false leaves the check to the controller" do
    spec = OpenApiGenerator::InputSpec.new(action: :create, permit: { title: :string }, validate_input: false)

    assert_nothing_raised { spec.validate!(ActionController::Parameters.new(title: [ "a" ])) }
  end

  test "a path segment is not read as a body field" do
    spec = OpenApiGenerator::InputSpec.new(action: :create, permit: { board_id: :integer })
    params = ActionController::Parameters.new(board_id: "ABC")

    assert_nothing_raised { spec.validate!(params, path_keys: [ :board_id ]) }
  end

  private

  def errors_for(input)
    @spec.validate!(ActionController::Parameters.new(input))
    nil
  rescue OpenApiGenerator::InvalidInput => error
    error.errors
  end
end
