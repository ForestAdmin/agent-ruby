require 'spec_helper'
require 'singleton'
require 'ostruct'

require 'json'

module ForestAdminAgent
  module Routes
    module Resources
      module Related
        include ForestAdminDatasourceToolkit
        include ForestAdminDatasourceToolkit::Schema
        include ForestAdminDatasourceToolkit::Components::Query::ConditionTree

        describe CountRelated do
          include_context 'with caller'
          subject(:count) { described_class.new }
          let(:args) do
            {
              headers: { 'HTTP_AUTHORIZATION' => bearer },
              params: {
                'collection_name' => 'user',
                'timezone' => 'Europe/Paris'
              }
            }
          end
          let(:permissions) { instance_double(ForestAdminAgent::Services::Permissions) }

          before do
            user_class = Struct.new(:id, :first_name, :last_name)
            stub_const('User', user_class)

            @datasource = Datasource.new
            collection_user = build_collection(
              name: 'user',
              schema: {
                fields: {
                  'id' => ColumnSchema.new(column_type: 'Number', is_primary_key: true),
                  'first_name' => ColumnSchema.new(column_type: 'String'),
                  'last_name' => ColumnSchema.new(column_type: 'String'),
                  'category_id' => ColumnSchema.new(column_type: 'Number'),
                  'category' => Relations::ManyToOneSchema.new(
                    foreign_key: 'category_id',
                    foreign_collection: 'category',
                    foreign_key_target: 'id'
                  )
                }
              }
            )
            collection_category = build_collection(
              name: 'category',
              is_countable?: true,
              schema: {
                fields: {
                  'id' => ColumnSchema.new(column_type: 'Number', is_primary_key: true),
                  'label' => ColumnSchema.new(column_type: 'String', filter_operators: [Operators::I_CONTAINS])
                },
                segments: ['popular']
              }
            )
            allow(ForestAdminAgent::Builder::AgentFactory.instance).to receive(:send_schema).and_return(nil)
            @datasource.add_collection(collection_user)
            @datasource.add_collection(collection_category)
            ForestAdminAgent::Builder::AgentFactory.instance.add_datasource(@datasource)
            ForestAdminAgent::Builder::AgentFactory.instance.build

            allow(ForestAdminAgent::Services::Permissions).to receive(:new).and_return(permissions)
            allow(permissions).to receive_messages(can?: true, get_scope: Nodes::ConditionTreeBranch.new('Or', []), assert_can_read_query_fields: nil)
            allow(permissions).to receive(:get_scope).with(having_attributes(name: 'user')).and_return(nil)
          end

          it 'adds the route forest_related_count' do
            count.setup_routes
            expect(count.routes.include?('forest_related_count')).to be true
            expect(count.routes.length).to eq 1
          end

          context 'when collection is countable' do
            it 'call aggregate_relation with expected args' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              ForestAdminAgent::Facades::Container.datasource.get_collection('category').enable_count
              allow(ForestAdminDatasourceToolkit::Utils::Collection).to receive(:aggregate_relation)
                .and_return([{ value: 1 }])
              count.handle_request(args)

              expect(ForestAdminDatasourceToolkit::Utils::Collection).to have_received(:aggregate_relation) do
              |collection, id, relation_name, caller, foreign_filter, aggregation|
                expect(caller).to be_instance_of(Components::Caller)
                expect(collection.name).to eq('user')
                expect(id).to eq({ 'id' => 1 })
                expect(relation_name).to eq('category')
                expect(foreign_filter).to have_attributes(
                  condition_tree: have_attributes(aggregator: 'Or', conditions: []),
                  page: nil,
                  search: nil,
                  search_extended: false,
                  segment: nil,
                  sort: nil
                )
                expect(aggregation).to be_instance_of(Components::Query::Aggregation)
                expect(aggregation).to have_attributes(operation: 'Count')
              end
            end
          end

          context 'when the related list is searched and segmented' do
            it 'counts only the related records the search and the segment match' do
              args[:params].merge!('relation_name' => 'category', 'id' => 1, search: 'bar', segment: 'popular')
              ForestAdminAgent::Facades::Container.datasource.get_collection('category').enable_count
              allow(ForestAdminDatasourceToolkit::Utils::Collection).to receive(:aggregate_relation)
                .and_return([{ value: 1 }])

              count.handle_request(args)

              expect(ForestAdminDatasourceToolkit::Utils::Collection).to have_received(:aggregate_relation) do
              |collection, id, relation_name, caller, foreign_filter, aggregation|
                expect(caller).to be_instance_of(Components::Caller)
                expect(collection.name).to eq('user')
                expect(id).to eq({ 'id' => 1 })
                expect(relation_name).to eq('category')
                expect(foreign_filter).to have_attributes(
                  condition_tree: have_attributes(aggregator: 'Or', conditions: []),
                  page: nil,
                  search: 'bar',
                  search_extended: false,
                  segment: 'popular',
                  sort: nil
                )
                expect(aggregation).to have_attributes(operation: 'Count')
              end
            end
          end

          context 'when checking permissions and scope' do
            it 'authorizes on the related collection only, and filters the records by its scope' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              ForestAdminAgent::Facades::Container.datasource.get_collection('category').enable_count
              allow(permissions).to receive(:get_scope)
                .and_return(Nodes::ConditionTreeLeaf.new('label', Operators::EQUAL, 'active'))
              allow(permissions).to receive(:get_scope).with(having_attributes(name: 'user')).and_return(nil)
              allow(ForestAdminDatasourceToolkit::Utils::Collection).to receive(:aggregate_relation)
                .and_return([{ 'value' => 1 }])
              result = count.handle_request(args)

              expect(result[:content]).to eq({ count: 1 })
              expect(permissions).to have_received(:can?).with(:browse, having_attributes(name: 'category'))
              expect(permissions).not_to have_received(:can?).with(anything, having_attributes(name: 'user'))
              expect(permissions).to have_received(:get_scope).with(having_attributes(name: 'category'))
              expect(ForestAdminDatasourceToolkit::Utils::Collection).to have_received(:aggregate_relation) do
              |_collection, _id, _relation_name, _caller, foreign_filter, _aggregation|
                expect(foreign_filter.condition_tree).to have_attributes(
                  field: 'label', operator: Operators::EQUAL, value: 'active'
                )
              end
            end
          end

          context 'when collection is not countable' do
            it 'return response without call aggregate_relation' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              args[:params][:filters] = JSON.generate({ field: 'id', operator: Operators::GREATER_THAN, value: 7 })
              allow(ForestAdminDatasourceToolkit::Utils::Collection).to receive(:aggregate_relation).and_return([])
              result = count.handle_request(args)

              expect(ForestAdminDatasourceToolkit::Utils::Collection).not_to have_received(:aggregate_relation)
              expect(result[:content]).to eq({ count: 'deactivated' })
            end
          end
        end
      end
    end
  end
end
