require 'set'
require 'active_support/core_ext/hash/keys'

module ForestAdminAgent
  module AuditTrail
    # Records the changes a smart action declares with `context.audit_trail.record`, since no hook can see a
    # write made outside Forest.
    class ChangeRecorder
      include Recording

      PREFIX = '[ForestAdmin] Audit trail: context.audit_trail.record'.freeze

      def initialize(store, redact, stack)
        @store = store
        @redact = redact || {}
        @stack = stack
        @warned = Set.new
      end

      # The change already happened: the action goes on without its entry, even under `critical: true`.
      def record(caller, change)
        collection = change[:collection].to_s
        entry = to_entry(collection, change)
        return unless entry

        @store.append(
          AuditRecord.new(
            timestamp: now, collection: collection, status: DONE, correlation_key: correlation_key_for(caller),
            operation: entry[:operation], record_id: entry[:record_id],
            previous_values: redact(entry[:previous_values], @redact[collection] || []),
            new_values: redact(entry[:new_values], @redact[collection] || []),
            **identity_of(caller)
          )
        )
      rescue StandardError => e
        Facades::Container.logger.log(
          'Error',
          "#{PREFIX} failed, the change of record #{loggable_id(change[:record_id])} of #{collection.inspect} " \
          "(request #{correlation_key_for(caller)}) may be missing from the audit trail: #{e.message}"
        )
      end

      private

      def to_entry(collection, change)
        # Forgotten is not the same as nil, which says the record was created or deleted.
        raise ArgumentError, 'before and after must be given' unless change.key?(:before) && change.key?(:after)
        raise ArgumentError, 'before and after are both nil' if change[:before].nil? && change[:after].nil?

        fields = exposed_fields(collection)
        record_id = pack_record_id(collection, change[:record_id], fields)
        before = exposed_values(collection, change[:before], fields)
        after = exposed_values(collection, change[:after], fields)

        return { operation: 'create', record_id: record_id, previous_values: {}, new_values: after } if before.nil?
        return { operation: 'delete', record_id: record_id, previous_values: before, new_values: {} } if after.nil?

        values = Diff.changed_values(before, after, compared_fields(collection, before, after))
        return if values.values.all?(&:empty?)

        { operation: 'update', record_id: record_id, **values }
      end

      # nil for a collection the agent does not expose, whose change is recorded as given.
      def exposed_fields(collection)
        exposed = @stack.datasource.collections[collection]
        return exposed.schema[:fields] if exposed

        warn_once("received the collection #{collection.inspect}, which this agent does not expose.")
        nil
      end

      def exposed_values(collection, record, fields)
        return if record.nil?
        raise ArgumentError, 'before and after must be hashes' unless record.is_a?(Hash)

        values = rename(collection, record.deep_stringify_keys)
        ignored = fields ? values.keys.reject { |name| fields[name]&.type == 'Column' } : []
        if ignored.any?
          warn_once("ignored fields which are not columns of #{collection.inspect}: #{ignored.join(", ")}.")
        end

        values.except(*ignored)
      end

      # Actions run below the renames, while the audit trail and `redact` use the exposed names.
      def rename(collection, record)
        renames = renames_of(collection)

        record.each_with_object({}) do |(name, value), renamed|
          exposed_name = renames[name] || name
          # A removed field can bear the name another one is exposed under: the exposed field wins.
          renamed[exposed_name] = value if exposed_name != name || !renamed.key?(name)
        end
      end

      def renames_of(collection)
        @stack.rename_field.get_collection(collection).from_child_collection
      rescue ForestAdminDatasourceToolkit::Exceptions::ForestException
        {}
      end

      # A field given on one side only can't be told apart from one really added or removed: storing it would
      # write a change which may never have happened.
      def compared_fields(collection, before, after)
        one_sided = (before.keys | after.keys) - (before.keys & after.keys)
        if one_sided.any?
          warn_once("ignored fields of #{collection.inspect} missing from before or after: #{one_sided.join(", ")}.")
        end

        before.keys & after.keys
      end

      def pack_record_id(collection, record_id, fields)
        keys = record_id.is_a?(Array) ? record_id : [record_id]
        raise ArgumentError, 'missing record id' if keys.empty? || keys.include?(nil) || keys.include?('')
        raise ArgumentError, 'the record id is not a key value' unless keys.all? { |key| key?(key) }

        packed = keys.join('|')
        count = fields&.count { |_name, field| field.type == 'Column' && field.is_primary_key }
        if count && packed.split('|', -1).size != count
          raise ArgumentError, "expected #{count} primary key value(s) for #{collection.inspect}"
        end

        packed
      end

      # An ObjectId or a date prints as its key, unlike a whole record given by mistake (`#<Account...>`).
      def key?(value)
        !value.is_a?(Hash) && !value.is_a?(Array) && !value.to_s.start_with?('#<')
      end

      # The values of an object given as id stay out of the logs.
      def loggable_id(record_id)
        keys = record_id.is_a?(Array) ? record_id : [record_id]

        keys.map { |key| key.nil? || key?(key) ? key.inspect : key.class.name }.join('|')
      end

      def warn_once(message)
        return unless @warned.add?(message)

        Facades::Container.logger.log('Warn', "#{PREFIX} #{message}")
      end
    end
  end
end
