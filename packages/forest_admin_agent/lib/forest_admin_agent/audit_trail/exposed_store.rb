require 'delegate'

module ForestAdminAgent
  module AuditTrail
    # Fields are stored under their names before rename_field, and served under the exposed ones, so a rename covers
    # the whole history. A name mapped to nil is a hidden field, which older entries may hold: it is not served.
    # A name the collection doesn't know is served as stored.
    class ExposedStore < SimpleDelegator
      def initialize(store, &exposed_names_of)
        super(store)
        @exposed_names_of = exposed_names_of
      end

      %i[list_by_record list_since list_by_correlation list_by_correlations list_timeline].each do |method|
        define_method(method) do |**query|
          names = Hash.new { |cache, collection| cache[collection] = @exposed_names_of.call(collection) }

          __getobj__.public_send(method, **with_stored_fields(query)).map { |row| expose(row, names[row.collection]) }
        end
      end

      %i[count_by_record authors_by_record].each do |method|
        define_method(method) { |**query| __getobj__.public_send(method, **with_stored_fields(query)) }
      end

      private

      # The values of an action are those of its form, whose fields are not the collection's.
      def expose(row, names)
        return row if names.nil? || %w[action action_failed].include?(row.operation)

        row.dup.tap do |exposed|
          exposed.previous_values = rename(row.previous_values, names)
          exposed.new_values = rename(row.new_values, names)
        end
      end

      def rename(values, names)
        values.to_h.each_with_object({}) do |(name, value), renamed|
          exposed_name = names.fetch(name.to_s, name)
          renamed[exposed_name] = value unless exposed_name.nil?
        end
      end

      # Searched under both names: the original one, and the exposed one older entries may hold, unless it is
      # the original name of another field.
      def with_stored_fields(query)
        names = query[:collection] && @exposed_names_of.call(query[:collection])
        return query if names.nil? || query[:fields].nil?

        fields = query[:fields].flat_map do |field|
          own = !names.key?(field) || names[field] == field ? [field] : []
          own + names.select { |_, name| name == field }.keys
        end
        query.merge(fields: fields.uniq)
      end
    end
  end
end
