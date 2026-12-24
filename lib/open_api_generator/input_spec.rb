# frozen_string_literal: true

module OpenApiGenerator
  # A declared field holds a value of the wrong shape or type, or one the configured
  # input_validator refuses.
  class InvalidInput < StandardError
    Error = Struct.new(:field, :message)

    attr_reader :errors

    def initialize(errors)
      @errors = errors
      super(errors.map(&:message).to_sentence)
    end
  end

  class InputSpec
    Field = Struct.new(:name, :type, :array, :required, :children, :array_children, :max_items, keyword_init: true) do
      def array?
        array
      end

      def object?
        children.present?
      end

      def array_object?
        array? && array_children.present?
      end
    end

    # Enough to fix a request; a huge bad list does not make a huge response.
    MAX_INPUT_ERRORS = 20

    attr_reader :action, :wrapped_in, :model, :fields

    def initialize(action:, permit:, wrapped_in: nil, model: nil, max_items: nil, validate_input: true)
      @validate_input = validate_input
      @max_items = (max_items || {}).transform_keys(&:to_s)
      @action = action.to_s
      @wrapped_in = wrapped_in
      @model = model
      @fields = permit.map { |name, token| parse(name, token) }
    end

    # @param path_keys [Array<Symbol,String>] route path parameter names. When the body is
    #   flat (no wrapper), these are ignored for required enforcement so a path segment
    #   cannot satisfy a body field of the same name.
    # @param body [Hash, nil] the request body (`request.request_parameters`). Rails'
    #   ParamsWrapper copies only model columns under the wrapper key, so declared fields
    #   such as `label_ids` in a flat body are read from here.
    def permit(params, path_keys: [], body: nil)
      source = wrapped_in ? wrapped_source(params, body) : params
      raise ActionController::ParameterMissing, wrapped_in if wrapped_in && !source.is_a?(ActionController::Parameters)

      validate_inputs!(source, params, path_keys)

      permitted = source.permit(*permit_filters(fields)).to_h.deep_symbolize_keys
      if OpenApiGenerator.config.enforce_required
        body = source.equal?(params) ? source.except(*path_keys.map(&:to_s)).permit(*permit_filters(fields)).to_h.deep_symbolize_keys : permitted
        enforce_required!(body)
      end
      permitted
    end

    # Refuses a declared field whose value has the wrong shape or type, or that the
    # configured input_validator rejects (InvalidInput). The DSL runs this before
    # every declared action, so it holds whether or not the action reads its input
    # through `permit`. Undeclared and path params are not looked at.
    def validate!(params, body: nil, path_keys: [])
      source = wrapped_in ? wrapped_source(params, body) : params
      validate_inputs!(source, params, path_keys)
    end

    def schema(config = OpenApiGenerator.config)
      object_schema(fields, config)
    end

    def schema_name(controller_class: nil)
      base = if model
        model.name.to_s.gsub("::", "")
      elsif controller_class
        controller_class.name.to_s.split("::").last.to_s.sub(/Controller\z/, "")
      else
        action.classify
      end
      "#{base}#{action.classify}Request"
    end

    private

    INPUT_TYPES = { date: :date, datetime: :datetime, timestamp: :datetime }.freeze

    # What the message asks for. A type that is not listed (json) is not checked.
    EXPECTED_TYPES = {
      string: "text", text: "text", email: "text",
      integer: "a whole number", bigint: "a whole number",
      float: "a number", decimal: "a number", number: "a number",
      boolean: "true or false", uuid: "an id",
      date: "a date", datetime: "a date and time", timestamp: "a date and time"
    }.freeze

    # Text forms that casting reads without changing the meaning. "" is what a form
    # sends for an empty field and keeps each model's meaning.
    INTEGER_TEXT = /\A\s*(?:[+-]?\d+\s*)?\z/
    NUMBER_TEXT = /\A\s*(?:[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?\s*)?\z/i
    BOOLEAN_TEXT = /\A(?:|0|1|t|f|true|false|on|off)\z/i
    INDEX_KEY = /\A-?\d+\z/

    # Checked before `permit`, which would silently drop an array or object sent for a
    # scalar field (or a scalar sent for a list or object). nil and absent values are
    # not checked. Only the declared structure is walked, so the depth of the request
    # does not matter.
    def validate_inputs!(source, params, path_keys)
      return unless @validate_input

      list = fields
      # A path segment is not body input, even when a field has its name.
      list = list.reject { |field| path_keys.map(&:to_s).include?(field.name) } if source.equal?(params)

      errors = []
      collect_input_errors(list, source, nil, errors)
      raise InvalidInput, errors if errors.any?
    end

    def collect_input_errors(list, source, prefix, errors)
      return unless source.respond_to?(:key?)

      list.each do |field|
        break if errors.size >= MAX_INPUT_ERRORS
        next unless source.key?(field.name)

        value = source[field.name]
        next if value.nil?

        check_field(field, value, [ prefix, field.name ].compact.join("."), errors)
      end
    end

    def check_field(field, value, path, errors)
      if field.array_object?
        return refuse(errors, field, path, "must be a list") unless value.is_a?(Array) || object_value?(value)

        entries(value).each_with_index do |entry, index|
          break if errors.size >= MAX_INPUT_ERRORS
          next if entry == "" # how a form sends an empty list

          check_object(field, field.array_children, entry, "#{path}.#{index}", errors)
        end
      elsif field.array?
        return refuse(errors, field, path, "must be a list") unless value.is_a?(Array)

        # One error per list, however many of its entries are bad.
        message = value.lazy.filter_map { |item| item_error(field.type, item) }.first
        errors << InvalidInput::Error.new(path, "#{field.name.humanize} #{message}") if message
      elsif field.children
        check_object(field, field.children, value, path, errors)
      else
        message = item_error(field.type, value)
        errors << InvalidInput::Error.new(path, "#{field.name.humanize} #{message}") if message
      end
    end

    def check_object(field, children, value, path, errors)
      return if value.nil?
      return refuse(errors, field, path, "must be an object") unless object_value?(value)

      collect_input_errors(children, value, path, errors)
    end

    def refuse(errors, field, path, message)
      errors << InvalidInput::Error.new(path, "#{field.name.humanize} #{message}.")
    end

    # The message for one scalar value, or nil.
    def item_error(type, value)
      return if value.nil?

      input_type = INPUT_TYPES[type]
      validator = OpenApiGenerator.config.input_validator
      return validator.call(input_type, value) if input_type && validator

      expected = EXPECTED_TYPES[type]
      "must be #{expected}." if expected && !scalar_of?(type, value)
    end

    def scalar_of?(type, value)
      return false if value.is_a?(Array) || object_value?(value)

      case type
      when :integer, :bigint
        value.is_a?(String) ? INTEGER_TEXT.match?(value) : value.is_a?(Numeric) && value.finite? && value == value.to_i
      when :float, :decimal, :number
        value.is_a?(String) ? NUMBER_TEXT.match?(value) : value.is_a?(Numeric)
      when :boolean
        value == true || value == false || value == 0 || value == 1 || (value.is_a?(String) && BOOLEAN_TEXT.match?(value))
      when :uuid
        # Which strings name a record is the endpoint's business (usually 404).
        value.is_a?(String)
      else
        true
      end
    end

    def object_value?(value)
      value.is_a?(Hash) || value.is_a?(ActionController::Parameters)
    end

    # A JSON array, the index-keyed hash a form sends, or one object alone (which
    # `permit` has always accepted for a list of objects).
    def entries(value)
      return value if value.is_a?(Array)

      value.keys.all? { |key| INDEX_KEY.match?(key.to_s) } ? value.values : [ value ]
    end

    # A wrapper whose every entry is repeated at the top level of the body is a flat
    # request (ParamsWrapper's partial copy): add the declared fields it left out. A
    # wrapper the client sent itself is used alone. Path and query params are never added.
    def wrapped_source(params, body)
      wrapper = params[wrapped_in]
      return wrapper || params unless wrapper.is_a?(ActionController::Parameters) && body

      body = body.to_h.stringify_keys
      return wrapper unless wrapper.to_unsafe_h.all? { |key, value| body.key?(key) && body[key] == value }

      wrapper.merge(body.slice(*fields.map(&:name)))
    end

    # A trailing `!` on a Hash or Array-of-Hash key marks the nested object (or the
    # array of objects) itself required: `"actor!": { kind: :string! }`.
    def parse(name, token)
      name = name.to_s
      required = name.end_with?("!")
      name = name.chomp("!")

      if token.is_a?(Hash)
        Field.new(
          name: name,
          type: :object,
          array: false,
          required: required,
          children: token.map { |child_name, child_token| parse(child_name, child_token) },
          array_children: nil
        )
      elsif token.is_a?(Array)
        inner = token.first
        if inner.is_a?(Array) && inner.length == 1 && inner.first.is_a?(Hash)
          children = inner.first
          Field.new(name: name, type: :object, array: true, required: required, children: nil, max_items: @max_items[name],
            array_children: children.map { |child_name, child_token| parse(child_name, child_token) })
        elsif inner.is_a?(Hash)
          Field.new(name: name, type: :object, array: true, required: required, children: nil, max_items: @max_items[name],
            array_children: inner.map { |child_name, child_token| parse(child_name, child_token) })
        else
          value = inner.to_s
          Field.new(name: name, type: value.chomp("!").to_sym, array: true, required: required || value.end_with?("!"), children: nil, array_children: nil, max_items: @max_items[name])
        end
      else
        value = token.to_s
        Field.new(name: name, type: value.chomp("!").to_sym, array: false, required: required || value.end_with?("!"), children: nil, array_children: nil)
      end
    end

    # Raises ParameterMissing for the first top-level required field that is absent
    # or nil in the permitted output. `false` and "" are present values and reach the
    # model. A wrong-shaped value has already been refused as InvalidInput.
    def enforce_required!(permitted)
      fields.each do |field|
        next unless field.required

        raise ActionController::ParameterMissing, field.name if permitted[field.name.to_sym].nil?
      end
    end

    def permit_filters(list)
      list.map do |field|
        if field.array_object?
          { field.name.to_sym => permit_filters(field.array_children) }
        elsif field.object?
          { field.name.to_sym => permit_filters(field.children) }
        elsif field.array?
          { field.name.to_sym => [] }
        else
          field.name.to_sym
        end
      end
    end

    def object_schema(list, config)
      result = { type: "object", properties: list.each_with_object({}) { |field, properties| properties[field.name] = field_schema(field, config) } }
      required = list.select(&:required).map(&:name)
      result[:required] = required if required.any?
      result
    end

    def field_schema(field, config)
      if field.array_object?
        with_max_items({ type: "array", items: object_schema(field.array_children, config) }, field)
      elsif field.object?
        object_schema(field.children, config)
      elsif field.array?
        with_max_items(TypeMapper.array(field.type, config), field)
      else
        column_or_scalar(field, config)
      end
    end

    def with_max_items(schema, field)
      schema[:maxItems] = field.max_items if field.max_items
      schema
    end

    def column_or_scalar(field, config)
      if model&.respond_to?(:defined_enums) && model.defined_enums.key?(field.name)
        { type: "string", enum: model.defined_enums[field.name].keys }
      else
        TypeMapper.scalar(field.type, config)
      end
    end
  end
end
