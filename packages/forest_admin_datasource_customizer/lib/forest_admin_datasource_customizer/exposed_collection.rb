module ForestAdminDatasourceCustomizer
  # What the agent exposes of the records an internal hook reads, under the names the hook reads: those run below
  # the renames, the removals and the binary conversion.
  class ExposedCollection
    # `collection` has no removed field, and `exposed_names` gives the name each column is exposed under.
    attr_reader :collection, :exposed_names

    def initialize(stack, name)
      @binary = stack.binary.get_collection(name)
      @collection = stack.publication.get_collection(name)
      renamed = stack.rename_field.get_collection(name)

      fields = @collection.schema[:fields]
      columns = fields.keys.select { |field| fields[field].type == 'Column' }
      @exposed_names = columns.to_h { |column| [column, renamed.from_child_collection[column] || column] }
    end

    # Keeps the columns which are not removed, with their values as the agent exposes them.
    def expose(record)
      @binary.convert_record(false, record.slice(*@exposed_names.keys))
    end
  end
end
