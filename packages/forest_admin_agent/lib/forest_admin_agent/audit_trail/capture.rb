module ForestAdminAgent
  module AuditTrail
    # Datasource-agnostic capture layer, installed by the agent factory as soon as an audit-trail database is
    # configured. It instruments every collection through the Forest customizer hooks, so it behaves the same
    # whatever the audited datasource is (ActiveRecord, Mongoid, ...).
    #
    # Every operation is recorded twice: a PENDING row before the write, confirmed DONE after it. One code
    # path in both `critical` modes, so `status` always means the same thing — and what the protocol buys is
    # that no write goes unaudited, not that every row holds exact after-values. A row left pending says the
    # write may or may not have landed, which is evidence rather than a defect.
    class Capture
      include Recording

      # Signature imposed by DatasourceCustomizer#use; the agent always instruments the whole datasource.
      def run(datasource_customizer, _collection_customizer = nil, options = {})
        @store = options[:store]
        @redact = options[:redact] || {}
        @snapshots = Snapshots.new

        collections = datasource_customizer.collections
        exposed = collections.transform_values(&:exposed_collection)

        warn_unknown_redactions(datasource_customizer, exposed)
        stack = datasource_customizer.stack
        stack.action.audit_recorder = ChangeRecorder.new(@store, @redact, stack)
        collections.each { |name, collection| instrument(collection, exposed[name]) }
      end

      private

      # A name which matches nothing would otherwise leave the values in clear silently.
      def warn_unknown_redactions(datasource_customizer, exposed)
        known = datasource_customizer.stack.validation.collections

        @redact.each do |name, fields|
          if !known.key?(name)
            warn_redaction("names the collection #{name.inspect}, which does not exist.")
          elsif exposed.key?(name)
            (fields - exposed[name].internal_names.keys).each do |field|
              warn_unknown_field(name, field, exposed[name].internal_names.key(field), known[name])
            end
          end
        end
      end

      def warn_unknown_field(name, field, new_name, collection)
        if new_name
          warn_redaction("names #{field.inspect} of #{name.inspect}, renamed: use #{new_name.inspect} instead.")
        elsif collection.schema[:fields][field]&.type != 'Column'
          # Not reported when it is a removed field, which is never stored.
          warn_redaction("names #{field.inspect} of #{name.inspect}, which is not one of its columns. " \
                         'Ignore this if it is a field of a smart action form.')
        end
      end

      def warn_redaction(message)
        Facades::Container.logger.log('Warn', "[ForestAdmin] Audit trail: \"redact\" #{message}")
      end

      # The filters and the records the hooks handle keep their internal names: only what is stored is exposed.
      def instrument(collection_customizer, exposed)
        schema = exposed.collection.schema
        # Writable columns only: Forest audits what it writes. Read-only fields cover computed/virtual
        # fields and DB-managed columns, none of which Forest mutates.
        columns = schema[:fields].select do |_name, field|
          field.type == 'Column' && !field.is_read_only
        end.keys
        primary_keys = ForestAdminDatasourceToolkit::Utils::Schema.primary_keys(exposed.collection)
        # Reads must carry the primary keys (even read-only ones) so the record id can be built; the
        # diff itself stays restricted to the writable columns.
        projection = ForestAdminDatasourceToolkit::Components::Query::Projection.new(
          exposed.internal_names.values_at(*(primary_keys + columns).uniq)
        )
        target = { columns: columns, primary_keys: primary_keys, projection: projection,
                   name: collection_customizer.name, exposed: exposed }

        add_create_hooks(collection_customizer, target)
        add_update_hooks(collection_customizer, target)
        add_delete_hooks(collection_customizer, target)
      end

      # Hooks sit on the internal layer, below smart actions, so writes made from an action's `execute` are
      # audited too. The "after" hooks are prepended: `execute_after` stops at the first exception, so another
      # internal hook raising would otherwise drop the record of a write that already happened.
      def add_create_hooks(collection_customizer, target)
        collection_customizer.add_internal_hook('Before', 'Create') do |context|
          # No record id yet — that is what the column being nullable is for.
          ids = pending_rows(context.caller, 'create', target[:name]) do
            [{ record_id: nil, new_values: pick(target[:exposed].expose(context.data), target[:columns]) }]
          end

          @snapshots.push(context.data, ids: ids)
        end

        collection_customizer.add_internal_hook('After', 'Create', prepend: true) do |context|
          pending = @snapshots.pop_for(context.data)
          next unless pending

          audit_safely do
            record = target[:exposed].expose(context.record)

            confirm(pending[:ids].first,
                    record_id: record_id(record, target[:primary_keys]),
                    new_values: redacted(target[:name], pick(record, target[:columns])))
          end
        end
      end

      def add_update_hooks(collection_customizer, target)
        collection_customizer.add_internal_hook('Before', 'Update') do |context|
          records = @snapshots.take(context, target[:projection])
          ids = pending_rows(context.caller, 'update', target[:name]) do
            patch = target[:exposed].expose(context.patch)

            records.map { |record| target[:exposed].expose(record) }.map do |record|
              { record_id: record_id(record, target[:primary_keys]),
                previous_values: pick(record, patch.keys & target[:columns]),
                new_values: pick(patch, target[:columns]) }
            end
          end

          @snapshots.push(context.filter, records: records, patch: context.patch, ids: ids)
        end

        collection_customizer.add_internal_hook('After', 'Update', prepend: true) do |context|
          pending = @snapshots.pop_for(context.filter)
          next unless pending

          audit_safely { confirm_updates(context, pending, target) }
        end
      end

      def add_delete_hooks(collection_customizer, target)
        collection_customizer.add_internal_hook('Before', 'Delete') do |context|
          records = @snapshots.take(context, target[:projection])
          ids = pending_rows(context.caller, 'delete', target[:name]) do
            records.map { |record| target[:exposed].expose(record) }.map do |record|
              { record_id: record_id(record, target[:primary_keys]),
                previous_values: pick(record, target[:columns]) }
            end
          end

          @snapshots.push(context.filter, records: records, ids: ids)
        end

        collection_customizer.add_internal_hook('After', 'Delete', prepend: true) do |context|
          pending = @snapshots.pop_for(context.filter)
          next unless pending

          pending[:ids].each { |id| confirm(id) }
        end
      end

      # The diff is taken against the record as persisted, not the patch that was requested, so a value the
      # datasource normalised or a decorator rewrote is recorded as what actually landed. The id is packed from
      # those same values, so an update that changed a primary key files the row under the id the history will
      # be queried by.
      def confirm_updates(context, pending, target)
        pks = target[:primary_keys]
        persisted = reread(context, pending[:records], pending[:patch], target)
        empty = []

        pending[:records].each_with_index do |internal_record, index|
          # No row read back: the write may or may not have landed, and inventing after-values from the patch
          # would confirm — or worse, discard — a row for something that may never have happened. Left pending,
          # which is exactly what that state means.
          after = persisted[record_id(target[:exposed].expose(internal_record.merge(pending[:patch])), pks)]
          next if after.nil?

          delta = Diff.changed_values(target[:exposed].expose(internal_record), after, target[:columns])

          if delta[:new_values].empty?
            empty << pending[:ids][index]
          else
            confirm(pending[:ids][index],
                    record_id: record_id(after, pks),
                    previous_values: redacted(target[:name], delta[:previous_values]),
                    new_values: redacted(target[:name], delta[:new_values]))
          end
        end

        audit_safely { @store.discard(empty.compact) } if empty.any?
      end

      # Reads the updated records back in one query, keyed by their own id, so each snapshot can find what
      # actually landed — including when the patch moved a primary key.
      def reread(context, records, patch, target)
        return {} if records.empty?

        audit_safely do
          internal_pks = target[:exposed].internal_names.values_at(*target[:primary_keys])
          condition = ids_condition(internal_pks, records.map { |record| record.merge(patch).slice(*internal_pks) })
          filter = ForestAdminDatasourceToolkit::Components::Query::Filter.new(condition_tree: condition)

          context.collection.list(filter, target[:projection])
                 .map { |row| target[:exposed].expose(row) }
                 .to_h { |row| [record_id(row, target[:primary_keys]), row] }
        end || {}
      end

      # Built from the primary keys the instrumentation already resolved, rather than through
      # ConditionTreeFactory, which would need the underlying collection a hook context does not hand out.
      def ids_condition(primary_keys, ids)
        leaf = ForestAdminDatasourceToolkit::Components::Query::ConditionTree::Nodes::ConditionTreeLeaf
        factory = ForestAdminDatasourceToolkit::Components::Query::ConditionTree::ConditionTreeFactory

        operators = ForestAdminDatasourceToolkit::Components::Query::ConditionTree::Operators

        if primary_keys.size == 1
          key = primary_keys.first

          leaf.new(key, operators::IN, ids.map { |id| id[key] }.uniq)
        else
          factory.union(
            ids.map { |id| factory.intersect(id.map { |key, value| leaf.new(key, operators::EQUAL, value) }) }
          )
        end
      end

      # The one place the audit trail may refuse an operation, and only under `critical: true`: if we cannot
      # record that a write is about to happen, the write does not happen.
      def pending_rows(caller, operation, collection)
        timestamp = now
        correlation_key = correlation_key_for(caller)
        identity = identity_of(caller)

        AuditTrail.gate do
          @store.append_all(
            yield.map do |row|
              AuditRecord.new(
                timestamp: timestamp, operation: operation, collection: collection, status: PENDING,
                correlation_key: correlation_key, record_id: row[:record_id],
                previous_values: redacted(collection, row[:previous_values] || {}),
                new_values: redacted(collection, row[:new_values] || {}),
                **identity
              )
            end
          )
        end || []
      end

      def confirm(id, attributes = {})
        return unless id

        audit_safely { @store.confirm(id, attributes) }
      end

      def redacted(collection, values)
        redact(values, @redact[collection] || [])
      end

      def record_id(record, primary_keys)
        primary_keys.map { |pk| record[pk].to_s }.join('|')
      end

      def pick(record, columns)
        columns.to_h { |column| [column, record[column]] }
      end
    end
  end
end
