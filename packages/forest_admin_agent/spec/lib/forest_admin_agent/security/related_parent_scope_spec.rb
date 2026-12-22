require 'spec_helper'

# Runs the routes on in-memory collections, so what a scope keeps is decided by the records themselves
# and not by a stubbed answer.
module ForestAdminAgent
  module Routes
    include ForestAdminDatasourceToolkit::Schema
    include ForestAdminDatasourceCustomizer::Decorators::Action::Types
    include ForestAdminDatasourceToolkit::Components::Query
    include ForestAdminDatasourceToolkit::Components::Query::ConditionTree

    describe 'related records of a parent read within its scope' do
      include_context 'with caller'
      include_context 'with readable related collections'

      let(:permissions) { instance_double(ForestAdminAgent::Services::Permissions, can?: true, can_smart_action?: true) }
      let(:scope) { Nodes::ConditionTreeLeaf.new('region', Operators::EQUAL, 'EU') }
      let(:not_found) { ForestAdminAgent::Http::Exceptions::NotFoundError }
      let(:refused_parents) { %w[US|1 EU|999] }

      # Organizations are keyed on (region, number), and only the EU ones are in scope.
      let(:rows) do
        {
          'organizations' => [
            { 'region' => 'EU', 'number' => 1, 'code' => 'eu-1' },
            { 'region' => 'US', 'number' => 1, 'code' => 'us-1' }
          ],
          'accounts' => [
            { 'id' => 10, 'organization_code' => 'eu-1' },
            { 'id' => 20, 'organization_code' => 'us-1' }
          ],
          'memberships' => [
            { 'id' => 100, 'organization_code' => 'eu-1', 'account_id' => 10 },
            { 'id' => 200, 'organization_code' => 'us-1', 'account_id' => 20 }
          ]
        }
      end

      let(:datasource) do
        operators = [Operators::EQUAL, Operators::IN, Operators::PRESENT]
        text = build_column(filter_operators: operators)
        number = build_column(column_type: 'Number', filter_operators: operators)

        build_datasource_with_collections(
          [
            build_collection(
              name: 'organizations',
              schema: {
                fields: {
                  'region' => build_column(is_primary_key: true, filter_operators: operators),
                  'number' => build_column(column_type: 'Number', is_primary_key: true, filter_operators: operators),
                  'code' => text,
                  'accounts' => build_one_to_many(
                    foreign_collection: 'accounts', origin_key: 'organization_code', origin_key_target: 'code'
                  ),
                  'members' => build_many_to_many(
                    foreign_collection: 'accounts', through_collection: 'memberships',
                    origin_key: 'organization_code', origin_key_target: 'code', foreign_key: 'account_id'
                  )
                }
              }
            ),
            build_collection(
              name: 'accounts',
              is_countable?: true,
              schema: {
                fields: { 'id' => build_numeric_primary_key, 'organization_code' => text },
                actions: {
                  'Archive' => instance_double(ForestAdminDatasourceCustomizer::Decorators::Action::BaseAction,
                                               scope: ActionScope::BULK),
                  'Recount' => instance_double(ForestAdminDatasourceCustomizer::Decorators::Action::BaseAction,
                                               scope: ActionScope::GLOBAL)
                }
              }
            ),
            build_collection(
              name: 'memberships',
              schema: {
                fields: { 'id' => build_numeric_primary_key, 'organization_code' => text, 'account_id' => number }
              }
            )
          ]
        )
      end
      let(:accounts) { datasource.get_collection('accounts') }

      before do
        allow(ForestAdminAgent::Facades::Container).to receive(:datasource).and_return(datasource)
        allow(ForestAdminAgent::Services::Permissions).to receive(:new).and_return(permissions)
        allow(permissions).to receive(:get_scope) { |collection| scope if collection.name == 'organizations' }

        datasource.collections.each_value do |collection|
          allow(collection).to receive(:list) { |_caller, filter, _projection| matched(collection, filter) }
          allow(collection).to receive(:aggregate) do |_caller, filter, *|
            [{ 'value' => matched(collection, filter).size, 'group' => {} }]
          end
        end
        allow(accounts).to receive_messages(get_form: [], execute: { type: 'Success', message: 'done' })
      end

      def matched(collection, filter)
        filter.condition_tree&.apply(rows[collection.name], collection, 'Europe/Paris') || rows[collection.name]
      end

      def request(params)
        { headers: { 'HTTP_AUTHORIZATION' => bearer }, params: { 'timezone' => 'Europe/Paris' }.merge(params) }
      end

      def written_ids
        written = Hash.new { |ids, name| ids[name] = [] }
        datasource.collections.each_value do |collection|
          %i[delete update].each do |write|
            allow(collection).to receive(write) do |_caller, filter, *|
              written[collection.name].concat(matched(collection, filter).map { |record| record['id'] })
            end
          end
        end
        yield
        written
      end

      %w[accounts members].each do |relation|
        describe "reading #{relation}" do
          def read(route, parent_id, relation)
            route.new.handle_request(
              request('collection_name' => 'organizations', 'relation_name' => relation, 'id' => parent_id,
                      :fields => { 'accounts' => 'id' })
            )[:content]
          end

          def count(parent_id, relation)
            read(Resources::Related::CountRelated, parent_id, relation)
          end

          def export(parent_id, relation)
            read(Resources::Related::CsvRelated, parent_id, relation)[:enumerator].to_a.join
          end

          it 'lists, counts and exports the related records of a parent in scope' do
            listed = read(Resources::Related::ListRelated, 'EU|1', relation)
            expect(listed['data'].map { |record| record['id'] }).to eq(['10'])
            expect(count('EU|1', relation)).to eq(count: 1)
            expect(export('EU|1', relation)).to eq("id\n10\n")
          end

          context 'when the parent collection has no scope' do
            let(:scope) { nil }

            it 'counts and exports the related records of any parent, without checking the parent' do
              expect(count('US|1', relation)).to eq(count: 1)
              expect(export('US|1', relation)).to eq("id\n20\n")
              # The relation itself reads the code of the parent, and nothing else.
              expect(datasource.get_collection('organizations')).to have_received(:list)
                .with(anything, anything, contain_exactly('code')).at_least(:once)
              expect(datasource.get_collection('organizations')).not_to have_received(:list)
                .with(anything, anything, satisfy { |projection| projection.to_a != ['code'] })
            end
          end

          it 'answers not found on the list, count and export of a parent out of scope or missing' do
            refused_parents.each do |parent_id|
              [Resources::Related::ListRelated, Resources::Related::CountRelated,
               Resources::Related::CsvRelated].each do |route|
                expect { read(route, parent_id, relation) }.to raise_error(not_found)
              end
            end
          end
        end
      end

      it 'answers forbidden before looking at the parent' do
        forbidden = ForestAdminAgent::Http::Exceptions::ForbiddenError
        allow(permissions).to receive(:can?).and_raise(forbidden, 'Forbidden')
        params = { 'collection_name' => 'organizations', 'relation_name' => 'accounts', 'id' => 'US|1',
                   :data => { attributes: { ids: [], all_records: true, all_records_ids_excluded: [] } } }

        [Resources::Related::ListRelated, Resources::Related::CountRelated, Resources::Related::CsvRelated,
         Resources::Related::DissociateRelated].each do |route|
          expect { route.new.handle_request(request(params)) }.to raise_error(forbidden)
        end
      end

      describe 'a select-all on a relation' do
        def remove(parent_id, relation, extra = {})
          Resources::Related::DissociateRelated.new.handle_request(
            request({ 'collection_name' => 'organizations', 'relation_name' => relation, 'id' => parent_id,
                      :data => { attributes: { ids: [], all_records: true, all_records_ids_excluded: [] } } }
                      .merge(extra))
          )
        end

        it 'writes the related records of a parent in scope' do
          expect(written_ids { remove('EU|1', 'accounts') }).to eq('accounts' => [10])
          expect(written_ids { remove('EU|1', 'members', delete: true) })
            .to eq('memberships' => [100], 'accounts' => [10])
        end

        it 'answers not found and writes nothing when the parent is out of scope' do
          written = written_ids do
            expect { remove('US|1', 'accounts') }.to raise_error(not_found)
            expect { remove('US|1', 'members', delete: true) }.to raise_error(not_found)
          end

          expect(written).to be_empty
        end
      end

      describe 'an action on the related records' do
        let(:select_all) { { ids: [], all_records: true, all_records_ids_excluded: [] } }

        def action_request(parent_id, attributes)
          request(
            'collection_name' => 'accounts',
            :data => {
              attributes: { values: {}, parent_collection_name: 'organizations', parent_collection_id: parent_id,
                            parent_association_name: 'accounts' }.merge(attributes)
            }
          )
        end

        def executed_ids
          ids = nil
          allow(accounts).to receive(:execute) do |_caller, _name, _data, filter|
            ids = matched(accounts, filter).map { |record| record['id'] }
            { type: 'Success', message: 'done' }
          end
          yield
          ids
        end

        it 'runs a select-all on the related records of a parent in scope' do
          route = Action::Actions.new(accounts, 'Archive')

          expect(executed_ids { route.handle_request(action_request('EU|1', select_all)) }).to eq([10])
        end

        it 'runs a global action on the related records of a parent in scope' do
          route = Action::Actions.new(accounts, 'Recount')

          expect(executed_ids { route.handle_request(action_request('EU|1', {})) }).to eq([10])
        end

        it 'loads the form of a select-all on the related records of a parent in scope' do
          ids = nil
          allow(accounts).to receive(:get_form) do |_caller, _name, _data, filter, *|
            ids = matched(accounts, filter).map { |record| record['id'] }
            []
          end
          Action::Actions.new(accounts, 'Archive').handle_hook_request(action_request('EU|1', select_all))

          expect(ids).to eq([10])
        end

        it 'still runs on records selected by id' do
          route = Action::Actions.new(accounts, 'Archive')

          expect(executed_ids { route.handle_request(action_request('US|1', ids: ['20'])) }).to eq([20])
        end

        it 'answers not found and does not run when the parent is out of scope' do
          bulk = Action::Actions.new(accounts, 'Archive')
          global = Action::Actions.new(accounts, 'Recount')

          expect { bulk.handle_request(action_request('US|1', select_all)) }.to raise_error(not_found)
          expect { bulk.handle_hook_request(action_request('US|1', select_all)) }.to raise_error(not_found)
          expect { global.handle_request(action_request('US|1', {})) }.to raise_error(not_found)
          expect(accounts).not_to have_received(:execute)
          expect(accounts).not_to have_received(:get_form)
        end
      end
    end
  end
end
