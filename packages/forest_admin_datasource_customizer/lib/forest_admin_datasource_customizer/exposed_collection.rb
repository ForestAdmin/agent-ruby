module ForestAdminDatasourceCustomizer
  # What the agent exposes of a collection, seen from an internal hook: those run below the renames, the
  # removals and the binary conversion.
  class ExposedCollection
    # `internal_names` gives the name each exposed column has for the internal hooks.
    attr_reader :collection, :internal_names

    def initialize(stack, name)
      @binary = stack.binary.get_collection(name)
      @collection = stack.rename_field.get_collection(name)

      fields = stack.publication.get_collection(name).schema[:fields]
      columns = fields.keys.select { |field| fields[field].type == 'Column' }
      @internal_names = columns.to_h { |column| [@collection.from_child_collection[column] || column, column] }
    end

    def expose(record)
      converted = @binary.convert_record(false, record.slice(*@internal_names.values))

      @internal_names.select { |_exposed, internal| converted.key?(internal) }
                     .transform_values { |internal| converted[internal] }
    end
  end
end
