require 'spec_helper'

# Runs the capture on a real customizer stack, where the hooks sit below the renames, the removals and the
# binary conversion.
module ForestAdminAgent
  module AuditTrail
    describe Capture do
      include_context 'with caller'

      let(:filter) { ForestAdminDatasourceToolkit::Components::Query::Filter.new }
      let(:logger) { instance_spy(Services::LoggerService) }
      let(:warnings) { [] }
      let(:id_type) { 'Number' }
      let(:rows) { [{ 'id' => 1, 'status' => 'open', 'name' => 'Acme', 'secret' => 'x' }] }
      let(:redact) { {} }
      let(:customizer) { ForestAdminDatasourceCustomizer::DatasourceCustomizer.new }
      let(:accounts) { customizer.datasource(logger).get_collection('accounts') }

      let(:store) do
        Class.new do
          attr_reader :records

          def initialize
            @records = []
          end

          def append_all(rows)
            first = @records.size
            @records.concat(rows)

            (first...@records.size).to_a
          end

          def confirm(id, attributes = {})
            attributes.each { |key, value| @records[id][key] = value }
            @records[id][:status] = 'done'
          end

          def discard(_ids); end
        end.new
      end

      let(:collection_class) do
        Class.new(ForestAdminDatasourceToolkit::Collection) do
          attr_accessor :rows

          def list(_caller, filter, projection)
            @rows.select { |row| filter.condition_tree.nil? || filter.condition_tree.match(row, self, 'UTC') }
                 .map { |row| row.slice(*projection) }
          end

          def create(_caller, data)
            @rows << { 'id' => @rows.size + 1 }.merge(data)
            @rows.last.dup
          end

          def update(_caller, _filter, patch)
            @rows.each { |row| row.merge!(patch) }
          end

          def delete(_caller, _filter)
            @rows.clear
          end
        end
      end

      before do
        Thread.current[:forest_audit_trail_snapshots] = nil
        allow(ForestAdminAgent::Facades::Container).to receive_messages(logger: logger, config_from_cache: {})
        allow(logger).to receive(:log) { |level, message| warnings << message if level == 'Warn' }
        source = ForestAdminDatasourceToolkit::Datasource.new
        source.add_collection(build_rows('accounts', source, rows, id_type))
        source.add_collection(build_rows('archives', source, [], 'Number'))
        customizer.add_datasource(source, {})
        customize
        customizer.use(described_class, { store: store, redact: redact })
      end

      def customize
        customizer.customize_collection('accounts') do |collection|
          collection.rename_field('name', 'holderName')
          collection.remove_field('secret')
        end
      end

      def build_rows(name, source, rows, id_type)
        operators = ForestAdminDatasourceToolkit::Components::Query::ConditionTree::Operators
        column = lambda do |type, primary_key: false|
          ForestAdminDatasourceToolkit::Schema::ColumnSchema.new(
            column_type: type, is_primary_key: primary_key, filter_operators: [operators::EQUAL, operators::IN]
          )
        end

        collection_class.new(source, name).tap do |collection|
          collection.rows = rows
          collection.add_field('id', column.call(id_type, primary_key: true))
          %w[status name secret].each { |field| collection.add_field(field, column.call('String')) }
        end
      end

      def entries
        store.records.map { |row| [row.operation, row.record_id, row.previous_values, row.new_values] }
      end

      it 'stores the exposed names, without the removed fields, before and after the write' do
        accounts
        accounts.update(caller, filter, { 'holderName' => 'Globex' })
        accounts.delete(caller, filter)
        accounts.create(caller, { 'holderName' => 'Initech' })

        expect(entries).to eq(
          [
            ['update', '1', { 'holderName' => 'Acme' }, { 'holderName' => 'Globex' }],
            ['delete', '1', { 'id' => 1, 'status' => 'open', 'holderName' => 'Globex' }, {}],
            ['create', '1', {}, { 'id' => 1, 'status' => nil, 'holderName' => 'Initech' }]
          ]
        )
        expect(store.records.map(&:status).uniq).to eq(['done'])
      end

      context 'when redacting a renamed field by its exposed name' do
        let(:redact) { { 'accounts' => ['holderName'] } }

        it 'masks it on every operation, without a warning' do
          accounts.update(caller, filter, { 'holderName' => 'Globex' })
          accounts.delete(caller, filter)
          accounts.create(caller, { 'holderName' => 'Initech' })

          expect(entries.map { |_, _, previous, _| previous['holderName'] }).to eq(['[redacted]', '[redacted]', nil])
          expect(entries.map { |_, _, _, current| current['holderName'] }).to eq(['[redacted]', nil, '[redacted]'])
          expect(warnings).to be_empty
        end

        it 'masks it in the row written before the operation, which may stay pending' do
          allow(store).to receive(:confirm)
          accounts.update(caller, filter, { 'holderName' => 'Globex' })

          expect(entries).to eq([['update', '1', { 'holderName' => '[redacted]' },
                                  { 'id' => nil, 'status' => nil, 'holderName' => '[redacted]' }]])
        end
      end

      context 'when the primary key is renamed' do
        def customize
          customizer.customize_collection('accounts') { |collection| collection.rename_field('id', 'ref') }
        end

        it 'files an update moving it under the new id' do
          accounts.update(caller, filter, { 'ref' => 2 })

          expect(entries).to eq([['update', '2', { 'ref' => 1 }, { 'ref' => 2 }]])
        end
      end

      context 'when the primary key is binary' do
        let(:id_type) { 'Binary' }
        let(:rows) { [{ 'id' => "\xAB\xCD".b, 'status' => 'open', 'name' => 'Acme', 'secret' => 'x' }] }

        it 'stores the id in the format Forest uses' do
          accounts.update(caller, filter, { 'status' => 'closed' })
          accounts.delete(caller, filter)

          expect(entries).to eq(
            [
              ['update', 'abcd', { 'status' => 'open' }, { 'status' => 'closed' }],
              ['delete', 'abcd', { 'id' => 'abcd', 'status' => 'closed', 'holderName' => 'Acme' }, {}]
            ]
          )
        end
      end

      context 'when a smart action writes' do
        def customize
          super
          action = ForestAdminDatasourceCustomizer::Decorators::Action
          customizer.customize_collection('accounts') do |collection|
            collection.add_action(
              'Close',
              action::BaseAction.new(scope: action::Types::ActionScope::GLOBAL) do |context, result_builder|
                context.collection.update(ForestAdminDatasourceToolkit::Components::Query::Filter.new,
                                          { 'name' => 'Globex', 'secret' => 'y' })
                context.datasource.get_collection('archives').create({ 'name' => 'Acme' })
                result_builder.success
              end
            )
          end
          customizer.remove_collection('archives')
        end

        let(:redact) { { 'accounts' => ['holderName'], 'archives' => ['name'] } }

        it 'stores the exposed names, and nothing for a removed collection' do
          accounts.execute(caller, 'Close', {}, filter)

          expect(entries).to eq([['update', '1', { 'holderName' => '[redacted]' }, { 'holderName' => '[redacted]' }]])
          expect(warnings).to be_empty
        end
      end

      it 'still stores one entry per write after reloads' do
        accounts
        2.times { customizer.reload!(logger: logger) }

        customizer.datasource(logger).get_collection('accounts').delete(caller, filter)

        expect(entries.size).to eq(1)
      end

      it 'lets the write through when a value cannot be exposed' do
        allow_any_instance_of(ForestAdminDatasourceCustomizer::ExposedCollection) # rubocop:disable RSpec/AnyInstance
          .to receive(:expose).and_raise(StandardError, 'unexpected value')

        expect { accounts.create(caller, { 'holderName' => 'Initech' }) }.not_to raise_error
        expect(logger).to have_received(:log).with('Error', /unexpected value/).at_least(:once)
      end

      context 'when redacted names match nothing' do
        let(:redact) { { 'accounts' => %w[name holderName secret nmae], 'acounts' => ['name'] } }

        it 'warns about them, with the exposed name of a renamed field' do
          accounts

          expect(warnings).to contain_exactly(
            /"name" of "accounts", renamed: use "holderName" instead/,
            /"nmae" of "accounts", which is not one of its columns/,
            /the collection "acounts", which does not exist/
          )
        end
      end
    end
  end
end
