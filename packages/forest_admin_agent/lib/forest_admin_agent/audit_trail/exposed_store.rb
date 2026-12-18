require 'delegate'

module ForestAdminAgent
  module AuditTrail
    # Serves the routes the entries under the field names the agent exposes, while the store keeps the names the
    # hooks read: a rename then covers the whole history. A name the collection doesn't know is kept as stored:
    # entries written before the names were kept hold the exposed ones.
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
        values.to_h.transform_keys { |name| names.fetch(name.to_s, name) }
      end

      # An entry holds the name stored when it was written: the original one, or the exposed one before.
      def with_stored_fields(query)
        names = query[:collection] && @exposed_names_of.call(query[:collection])
        return query if names.nil? || query[:fields].nil?

        query.merge(fields: query[:fields].flat_map { |field| [field, *names.select { |_, name| name == field }.keys] }
                                          .uniq)
      end
    end
  end
end
