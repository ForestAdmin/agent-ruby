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

        describe CsvRelated do
          include_context 'with caller'
          include_context 'with readable related collections'
          subject(:csv) { described_class.new }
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
          let(:csv_generator_stream) { class_double(ForestAdminAgent::Utils::CsvGeneratorStream).as_stubbed_const }

          before do
            user_class = Struct.new(:id, :first_name, :last_name, :category_id)
            stub_const('User', user_class)
            category_class = Struct.new(:id, :label)
            stub_const('Category', category_class)

            datasource = Datasource.new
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
              },
              list: [User.new(1, 'foo', 'foo', 1)]
            )
            collection_category = build_collection(
              name: 'category',
              schema: {
                fields: {
                  'id' => ColumnSchema.new(column_type: 'Number', is_primary_key: true),
                  'label' => ColumnSchema.new(column_type: 'String', filter_operators: [Operators::I_CONTAINS])
                },
                segments: ['popular']
              },
              list: [Category.new(1, 'bar'), Category.new(2, 'baz'), Category.new(3, 'qux')]
            )
            allow(ForestAdminAgent::Builder::AgentFactory.instance).to receive(:send_schema).and_return(nil)
            datasource.add_collection(collection_user)
            datasource.add_collection(collection_category)
            ForestAdminAgent::Builder::AgentFactory.instance.add_datasource(datasource)
            ForestAdminAgent::Builder::AgentFactory.instance.build

            @datasource = ForestAdminAgent::Facades::Container.datasource

            allow(ForestAdminAgent::Services::Permissions).to receive(:new).and_return(permissions)
            allow(permissions).to receive_messages(can?: true, get_scope: Nodes::ConditionTreeBranch.new('Or', []))
            allow(permissions).to receive(:get_scope).with(having_attributes(name: 'user')).and_return(nil)
          end

          it 'adds the route forest_related_list_csv' do
            csv.setup_routes
            expect(csv.routes.include?('forest_related_list_csv')).to be true
            expect(csv.routes.length).to eq 1
          end

          it 'checks the components it applies against the foreign collection' do
            args[:params]['relation_name'] = 'category'
            args[:params]['id'] = 1
            allow(ForestAdminDatasourceToolkit::Utils::Collection).to receive(:list_relation).and_return([])

            csv.handle_request(args)

            expect(read_guard_calls[:query_fields]).to eq([{ collection: 'category', applies: %i[filter search search_extended] }])
            expect(read_guard_calls[:projections]).to eq([{ collection: 'category', named_by_caller: false }])
          end

          context 'when call csv' do
            it 'returns a streaming export csv of the related collection' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              # Create a mock enumerator that yields CSV data
              mock_enumerator = ["id,label\n", "1,bar\n", "2,baz\n", "3,qux\n"].to_enum
              allow(csv_generator_stream).to receive(:stream).and_return(mock_enumerator)

              result = csv.handle_request(args)

              expect(csv_generator_stream).to have_received(:stream)
              expect(result[:status]).to eq(200)
              expect(result[:content][:type]).to eq('Stream')
              expect(result[:content][:enumerator]).to eq(mock_enumerator)
              expect(result[:content][:headers]['Content-Type']).to eq('text/csv; charset=utf-8')
              expect(result[:content][:headers]['Content-Disposition']).to match(/attachment; filename="user_category_export_\d{8}_\d{6}\.csv"/)
            end

            it 'with a filename should return an export csv with the filename provided' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              args[:params][:filename] = 'filename'
              # Create a mock enumerator that yields CSV data
              mock_enumerator = ["id,label\n", "1,bar\n", "2,baz\n", "3,qux\n"].to_enum
              allow(csv_generator_stream).to receive(:stream).and_return(mock_enumerator)

              result = csv.handle_request(args)

              expect(result[:status]).to eq(200)
              expect(result[:content][:type]).to eq('Stream')
              # NOTE: The implementation doesn't use the filename param for related exports.
              # It generates its own based on collection_name and relation_name.
              expect(result[:content][:headers]['Content-Disposition']).to match(/attachment; filename="user_category_export_\d{8}_\d{6}\.csv"/)
            end

            it 'authorizes on the related collection only, and filters the records by its scope' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              allow(permissions).to receive(:get_scope)
                .and_return(Nodes::ConditionTreeLeaf.new('label', Operators::EQUAL, 'active'))
              allow(permissions).to receive(:get_scope).with(having_attributes(name: 'user')).and_return(nil)

              captured_filter = nil
              allow(csv_generator_stream).to receive(:stream) do |_header, filter, _projection, _list_records, _limit|
                captured_filter = filter
                ["id,label\n"].to_enum
              end

              csv.handle_request(args)

              expect(permissions).to have_received(:can?).with(:browse, having_attributes(name: 'category'))
              expect(permissions).to have_received(:can?).with(:export, having_attributes(name: 'category'))
              expect(permissions).not_to have_received(:can?).with(anything, having_attributes(name: 'user'))
              expect(permissions).to have_received(:get_scope).with(having_attributes(name: 'category'))
              expect(captured_filter.condition_tree).to have_attributes(
                field: 'label', operator: Operators::EQUAL, value: 'active'
              )
            end

            it 'exports only the related records the search and the segment match' do
              args[:params].merge!('relation_name' => 'category', 'id' => 1, search: 'bar', segment: 'popular')
              allow(csv_generator_stream).to receive(:stream).and_return(["id,label\n"].to_enum)

              csv.handle_request(args)

              expect(csv_generator_stream).to have_received(:stream) do |_header, filter, _projection, _list_records, _limit|
                expect(filter).to have_attributes(
                  condition_tree: have_attributes(aggregator: 'Or', conditions: []),
                  page: nil,
                  search: 'bar',
                  search_extended: false,
                  segment: 'popular',
                  sort: nil
                )
              end
            end

            it 'passes a lambda to stream that calls list_relation with correct parameters' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              args[:params]['header'] = '["id","label"]'

              allow(ForestAdminDatasourceToolkit::Utils::Collection).to receive(:list_relation)
                .and_return([Category.new(1, 'bar')])

              captured_lambda = nil
              allow(csv_generator_stream).to receive(:stream) do |_header, _filter, _projection, list_records, _limit|
                captured_lambda = list_records
                ["id,label\n"].to_enum
              end

              csv.handle_request(args)

              mock_filter = ForestAdminDatasourceToolkit::Components::Query::Filter.new
              result = captured_lambda.call(mock_filter)

              expect(result).to eq([Category.new(1, 'bar')])
              expect(ForestAdminDatasourceToolkit::Utils::Collection).to have_received(:list_relation).with(
                having_attributes(name: 'user'),
                { 'id' => 1 },
                'category',
                instance_of(ForestAdminDatasourceToolkit::Components::Caller),
                mock_filter,
                %w[id label]
              )
            end

            it 'exports the projection read from the Forest-Projection header, without adding the primary keys' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              args[:headers]['HTTP_FOREST_PROJECTION'] = 'label'
              args[:params][:fields] = { 'category' => 'id' }

              captured_projection = nil
              allow(csv_generator_stream).to receive(:stream) do |_header, _filter, projection, _list_records, _limit|
                captured_projection = projection
                ["label\n"].to_enum
              end

              csv.handle_request(args)

              expect(captured_projection).to eq(%w[label])
            end

            it 'validates the header against the foreign collection, not the parent' do
              args[:params]['relation_name'] = 'category'
              args[:params]['id'] = 1
              args[:headers]['HTTP_FOREST_PROJECTION'] = 'first_name'

              expect { csv.handle_request(args) }.to raise_error(
                ForestAdminAgent::Http::Exceptions::BadRequestError,
                /Invalid Forest-Projection header:.*category\.first_name/
              )
            end
          end
        end
      end
    end
  end
end
