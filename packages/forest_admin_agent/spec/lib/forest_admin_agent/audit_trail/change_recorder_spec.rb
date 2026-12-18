require 'spec_helper'

module ForestAdminAgent
  module AuditTrail
    describe ChangeRecorder do
      include_context 'with caller'

      let(:records) { [] }
      let(:store) { instance_double(Store) }
      let(:logger) { instance_spy(Services::LoggerService) }
      let(:redact) { {} }
      let(:customizer) { ForestAdminDatasourceCustomizer::DatasourceCustomizer.new }
      let(:change) do
        { collection: 'accounts', record_id: 1, before: { 'status' => 'open' }, after: { 'status' => 'closed' } }
      end

      before do
        allow(ForestAdminAgent::Facades::Container).to receive(:logger).and_return(logger)
        allow(store).to receive(:append) { |record| records << record }
        source = ForestAdminDatasourceToolkit::Datasource.new
        source.add_collection(build_source(source, 'accounts', keys: %w[id]))
        source.add_collection(build_source(source, 'memberships', keys: %w[org_id user_id]))
        source.add_collection(build_source(source, 'removed', keys: %w[id]))
        source.add_collection(build_source(source, 'files', keys: %w[id], key_type: 'Binary'))
        customizer.add_datasource(source, {})
        customizer.customize_collection('accounts') do |collection|
          collection.remove_field('secret')
          collection.rename_field('name', 'holderName')
        end
        customizer.customize_collection('removed') { |collection| collection.rename_field('name', 'taxName') }
        customizer.remove_collection('removed')
      end

      def build_source(source, name, keys:, key_type: 'Number')
        column = ForestAdminDatasourceToolkit::Schema::ColumnSchema
        operators = ForestAdminDatasourceToolkit::Components::Query::ConditionTree::Operators

        ForestAdminDatasourceToolkit::Collection.new(source, name).tap do |collection|
          keys.each do |key|
            collection.add_field(key, column.new(column_type: key_type, is_primary_key: true,
                                                 filter_operators: [operators::EQUAL, operators::IN]))
          end
          %w[status name secret].each { |field| collection.add_field(field, column.new(column_type: 'String')) }
          collection.add_field('address', column.new(column_type: 'Json'))
        end
      end

      def run(*changes, audit: true)
        action = ForestAdminDatasourceCustomizer::Decorators::Action
        customizer.customize_collection('accounts') do |collection|
          collection.add_action(
            'Sync',
            action::BaseAction.new(scope: action::Types::ActionScope::GLOBAL) do |context, result_builder|
              changes.each { |change| context.audit_trail.record(**change) }
              result_builder.success(message: 'done')
            end
          )
        end
        customizer.use(Capture, { store: store, redact: redact }) if audit
        execute
      end

      def execute
        customizer.datasource(logger).get_collection('accounts')
                  .execute(caller, 'Sync', {}, ForestAdminDatasourceToolkit::Components::Query::Filter.new)
      end

      def entries
        records.map { |row| [row.collection, row.operation, row.record_id, row.previous_values, row.new_values] }
      end

      it 'stores only the changed fields, as done, with the caller and the correlation key' do
        allow(caller).to receive(:request_id).and_return('req-1')

        run(change.merge(before: { 'status' => 'open', 'address' => { 'city' => 'Paris', 'zip' => '1' } },
                         after: { 'status' => 'open', 'address' => { 'city' => 'Lyon', 'zip' => '1' } }))

        expect(entries).to eq([['accounts', 'update', '1', { 'address' => { 'city' => 'Paris' } },
                                { 'address' => { 'city' => 'Lyon' } }]])
        expect(records.first).to have_attributes(status: Recording::DONE, correlation_key: 'req-1',
                                                 user_id: caller.id, user_email: caller.email, action_name: nil)
      end

      it 'stores one entry per impacted record, whatever its collection' do
        run(change, change.merge(collection: 'memberships', record_id: [1, 2]))

        expect(records.map { |row| [row.collection, row.record_id] }).to eq([%w[accounts 1], ['memberships', '1|2']])
      end

      it 'stores a create when there is no before, and a delete when there is no after' do
        run(change.merge(before: nil), change.merge(after: nil))

        expect(entries).to eq([['accounts', 'create', '1', {}, { 'status' => 'closed' }],
                               ['accounts', 'delete', '1', { 'status' => 'open' }, {}]])
      end

      it 'stores nothing when the record did not change' do
        run(change.merge(after: { 'status' => 'open' }))

        expect(records).to be_empty
      end

      it 'stores a field set from nil, and one set to nil' do
        run(change.merge(before: { 'status' => nil, 'name' => 'Acme' }, after: { 'status' => 'open', 'name' => nil }))

        expect(entries.first.last(2)).to eq([{ 'status' => nil, 'name' => 'Acme' },
                                             { 'status' => 'open', 'name' => nil }])
      end

      it 'accepts symbols as field names, nested ones included' do
        run(change.merge(before: { status: 'open', address: { city: 'Paris' } },
                         after: { 'status' => 'closed', 'address' => { 'city' => 'Paris' } }))

        expect(entries.first.last(2)).to eq([{ 'status' => 'open' }, { 'status' => 'closed' }])
      end

      context 'when a renamed field is redacted by its original name' do
        let(:redact) { { 'accounts' => ['name'] } }

        it 'stores and masks it under its original name' do
          run(change.merge(before: { 'name' => 'Acme' }, after: { 'name' => 'Globex' }))

          expect(entries.map { |entry| entry.last(2) }).to eq([[{ 'name' => '[redacted]' }, { 'name' => '[redacted]' }]])
        end
      end

      it 'ignores a renamed field given under its exposed name, and warns about it' do
        run(change.merge(before: { 'holderName' => 'Acme' }, after: { 'holderName' => 'Globex' }))

        expect(records).to be_empty
        expect(logger).to have_received(:log).with('Warn', /not columns of "accounts": holderName/)
      end

      it 'stores nothing for a collection the agent removed, and warns once' do
        removed = change.merge(collection: 'removed', before: { 'name' => 'Acme' }, after: { 'name' => 'Globex' })
        run(removed, removed)

        expect(records).to be_empty
        expect(logger).to have_received(:log).with('Warn', /"removed", which this agent removed/).once
      end

      it 'stores a binary id and value as the agent exposes them' do
        run(change.merge(collection: 'files', record_id: "\xAB\xCD".b, before: { 'id' => "\xAB\xCD".b, 'status' => 'open' },
                         after: { 'id' => "\xAB\xCD".b, 'status' => 'closed' }),
            change.merge(collection: 'files', record_id: "\xAB\xCD".b, before: nil, after: { 'id' => "\xAB\xCD".b }))

        expect(entries).to eq([['files', 'update', 'abcd', { 'status' => 'open' }, { 'status' => 'closed' }],
                               ['files', 'create', 'abcd', {}, { 'id' => 'abcd' }]])
      end

      it 'ignores a removed field, even when a renamed one is exposed under its name' do
        customizer.customize_collection('memberships') do |collection|
          collection.remove_field('status')
          collection.rename_field('name', 'status')
        end

        run(change.merge(collection: 'memberships', record_id: [1, 2],
                         before: { 'status' => 'hidden', 'name' => 'Acme' },
                         after: { 'name' => 'Globex', 'status' => 'hidden too' }))

        expect(entries.first.last(2)).to eq([{ 'name' => 'Acme' }, { 'name' => 'Globex' }])
      end

      it 'ignores a removed field, an unknown one and one given on one side only, and warns once' do
        incomplete = change.merge(before: { 'status' => 'open', 'secret' => 'x', 'foo' => 1, 'name' => 'Acme' },
                                  after: { 'status' => 'closed', 'secret' => 'y', 'foo' => 2 })
        run(incomplete, incomplete)

        expect(entries.map { |entry| entry.last(2) }.uniq).to eq([[{ 'status' => 'open' }, { 'status' => 'closed' }]])
        expect(logger).to have_received(:log).with('Warn', /not columns of "accounts": secret, foo/).once
        expect(logger).to have_received(:log).with('Warn', /missing from before or after: name/).once
      end

      it 'stores a change on a collection the agent does not expose, with a warning' do
        run(change.merge(collection: 'elsewhere'))

        expect(entries).to eq([['elsewhere', 'update', '1', { 'status' => 'open' }, { 'status' => 'closed' }]])
        expect(logger).to have_received(:log).with('Warn', /"elsewhere", which this agent does not expose/)
      end

      {
        'no after' => [->(c) { c.except(:after) }, /before and after must be given/],
        'neither before nor after' => [->(c) { c.merge(before: nil, after: nil) }, /both nil/],
        'a before which is not a hash' => [->(c) { c.merge(before: 'open') }, /must be hashes/],
        'no record id' => [->(c) { c.except(:record_id) }, /missing record id/],
        'a record as id' => [->(c) { c.merge(record_id: { 'ssn' => '123' }) }, /of record Hash .*not a key value/],
        'an incomplete composite id' => [->(c) { c.merge(collection: 'memberships') }, /expected 2 primary key/]
      }.each do |name, (transform, message)|
        it "stores nothing, logs the reason and lets the action go on when given #{name}" do
          expect(run(transform.call(change))[:message]).to eq('done')

          expect(records).to be_empty
          expect(logger).to have_received(:log).with('Error', message)
        end
      end

      it 'lets the action go on when the store fails, even when critical' do
        allow(ForestAdminAgent::AuditTrail).to receive(:critical?).and_return(true)
        allow(store).to receive(:append).and_raise(StandardError, 'audit db is down')

        expect(run(change)[:message]).to eq('done')
        expect(logger).to have_received(:log).with('Error', /record 1 of "accounts".*audit db is down/)
      end

      it 'only warns, once, when the audit trail is not configured' do
        expect(run(change, change, audit: false)[:message]).to eq('done')

        expect(logger).to have_received(:log).with('Warn', /record is ignored/).once
      end

      it 'still records after a reload' do
        run(change.merge(before: { 'name' => 'Acme' }, after: { 'name' => 'Globex' }))
        customizer.reload!(logger: logger)
        execute

        expect(entries.map(&:last)).to eq([{ 'name' => 'Globex' }, { 'name' => 'Globex' }])
      end
    end
  end
end
