require 'spec_helper'

module ForestAdminAgent
  module AuditTrail
    describe ExposedStore do
      let(:names) { { 'accounts' => { 'id' => 'id', 'name' => 'holderName', 'status' => 'status' } } }
      let(:store) { instance_double(Store) }
      let(:exposed) { described_class.new(store) { |collection| names[collection] } }
      let(:query) { { collection: 'accounts', record_id: '1' } }

      def row(**attributes)
        AuditRecord.new(id: 1, operation: 'update', collection: 'accounts', previous_values: {}, new_values: {},
                        **attributes)
      end

      {
        list_by_record: { collection: 'accounts', record_id: '1' },
        list_since: { collection: 'accounts', record_id: '1', timestamp: '2026-12-18T00:00:00Z' },
        list_by_correlation: { collection: 'accounts', record_id: '1', correlation_key: 'r-1' },
        list_by_correlations: { collection: 'accounts', record_id: '1', correlation_keys: ['r-1'] },
        list_timeline: { collections: ['accounts'], limit: 1 }
      }.each do |method, arguments|
        it "serves the fields under their exposed names from #{method}" do
          allow(store).to receive(method).and_return(
            [row(previous_values: { 'name' => 'Acme', 'status' => 'open' }, new_values: { 'name' => 'Globex' })]
          )

          expect(exposed.public_send(method, **arguments).map { |entry| entry.to_h.slice(:previous_values, :new_values) })
            .to eq([{ previous_values: { 'holderName' => 'Acme', 'status' => 'open' },
                      new_values: { 'holderName' => 'Globex' } }])
        end
      end

      it 'serves as stored the names of an entry written under the exposed ones' do
        allow(store).to receive(:list_by_record).and_return([row(new_values: { 'holderName' => 'Globex', 'legacy' => 1 })])

        expect(exposed.list_by_record(**query).first.new_values).to eq({ 'holderName' => 'Globex', 'legacy' => 1 })
      end

      it 'serves as stored the form values of an action, and the entries of a collection it does not know' do
        allow(store).to receive(:list_timeline).and_return(
          [row(operation: 'action', new_values: { 'name' => 'reason' }),
           row(collection: 'gone', new_values: { 'name' => 'Acme' })]
        )

        expect(exposed.list_timeline(collections: %w[accounts gone], limit: 2).map(&:new_values))
          .to eq([{ 'name' => 'reason' }, { 'name' => 'Acme' }])
      end

      %i[list_by_record count_by_record authors_by_record].each do |method|
        it "filters #{method} on the original and the exposed name of a field" do
          allow(store).to receive(method).and_return([])

          exposed.public_send(method, **query, fields: %w[holderName status])

          expect(store).to have_received(method).with(**query, fields: %w[holderName name status])
        end
      end

      it 'filters a field on its own entries only when its exposed name is the original name of another' do
        names['accounts'] = { 'name' => 'title', 'title' => 'heading' }
        allow(store).to receive(:list_by_record).and_return([])

        exposed.list_by_record(**query, fields: %w[title])

        expect(store).to have_received(:list_by_record).with(**query, fields: %w[name])
      end

      it 'does not serve the values of a hidden field, even under a name another field is exposed under' do
        names['accounts'] = { 'title' => 'status', 'status' => nil }
        allow(store).to receive(:list_by_record).and_return([row(new_values: { 'status' => 'secret', 'title' => 'Boss' })])

        expect(exposed.list_by_record(**query).first.new_values).to eq({ 'status' => 'Boss' })
      end

      it 'passes the other calls to the store' do
        allow(store).to receive(:life_boundary_of).and_return(nil)

        exposed.life_boundary_of(**query)

        expect(store).to have_received(:life_boundary_of).with(**query)
      end
    end

    describe 'the store of the audit-trail routes' do
      let(:route) { Class.new { include ForestAdminAgent::Routes::Resources::AuditTrailRoute }.new }
      let(:customizer) { ForestAdminDatasourceCustomizer::DatasourceCustomizer.new }
      let(:raw_store) { instance_double(Store) }

      before do
        source = ForestAdminDatasourceToolkit::Datasource.new
        collection = ForestAdminDatasourceToolkit::Collection.new(source, 'accounts')
        collection.add_field('id', ForestAdminDatasourceToolkit::Schema::ColumnSchema.new(column_type: 'Number',
                                                                                          is_primary_key: true))
        %w[name secret].each do |field|
          collection.add_field(field, ForestAdminDatasourceToolkit::Schema::ColumnSchema.new(column_type: 'String'))
        end
        source.add_collection(collection)
        customizer.add_datasource(source, {})
        customizer.customize_collection('accounts') do |accounts|
          accounts.rename_field('name', 'holderName')
          accounts.remove_field('secret')
        end
        customizer.datasource(instance_spy(Services::LoggerService))

        allow(Builder::AgentFactory.instance).to receive(:customizer).and_return(customizer)
        allow(AuditTrail).to receive(:store).and_return(raw_store)
        allow(raw_store).to receive(:list_by_record).and_return(
          [AuditRecord.new(operation: 'update', collection: 'accounts', previous_values: {},
                           new_values: { 'name' => 'Acme', 'secret' => 'x' })]
        )
      end

      it 'serves the fields under the names the agent exposes, without the hidden ones' do
        expect(route.store.list_by_record(collection: 'accounts', record_id: '1').first.new_values)
          .to eq({ 'holderName' => 'Acme' })
      end
    end
  end
end
