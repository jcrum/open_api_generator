# frozen_string_literal: true

module OpenApiGenerator
  # A declared field holds a value the configured input_validator refuses.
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

    attr_reader :action, :wrapped_in, :model, :fields

    def initialize(action:, permit:, wrapped_in: nil, model: nil, max_items: nil)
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

      validate_inputs!(source)

      permitted = source.permit(*permit_filters(fields)).to_h.deep_symbolize_keys
      if OpenApiGenerator.config.enforce_required
        body = source.equal?(params) ? source.except(*path_keys.map(&:to_s)).permit(*permit_filters(fields)).to_h.deep_symbolize_keys : permitted
        enforce_required!(body)
      end
      permitted
    end

    # Refuses declared date and datetime values the configured input_validator
    # rejects (InvalidInput). The DSL runs this before every declared action, so
    # it holds whether or not the action reads its input through `permit`.
    def validate!(params, body: nil)
      source = wrapped_in ? wrapped_source(params, body) : params
      validate_inputs!(source)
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

    # Checked before `permit`, which would silently drop an array or object sent for a
    # scalar field. A nil or absent value is not checked.
    def validate_inputs!(source)
      return unless OpenApiGenerator.config.input_validator

      errors = []
      collect_input_errors(fields, source, nil, errors)
      raise InvalidInput, errors if errors.any?
    end

    def collect_input_errors(list, source, prefix, errors)
      return unless source.respond_to?(:key?)

      list.each do |field|
        next unless source.key?(field.name)

        value = source[field.name]
        path = [ prefix, field.name ].compact.join(".")
        if field.object?
          collect_input_errors(field.children, value, path, errors)
        elsif field.array_object?
          entries(value).each_with_index do |entry, index|
            collect_input_errors(field.array_children, entry, "#{path}.#{index}", errors)
          end
        elsif (type = INPUT_TYPES[field.type])
          (field.array? ? entries(value) : [ value ]).each do |item|
            message = !item.nil? && OpenApiGenerator.config.input_validator.call(type, item)
            errors << InvalidInput::Error.new(path, "#{field.name.humanize} #{message}") if message
          end
        end
      end
    end

    # A JSON array, or the index-keyed hash a form sends.
    def entries(value)
      return value if value.is_a?(Array)

      value.respond_to?(:values) ? value.values : []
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
    # or nil in the permitted output (so a wrong-shaped value that permit drops counts
    # as missing). `false` and "" are present values and reach the model.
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
