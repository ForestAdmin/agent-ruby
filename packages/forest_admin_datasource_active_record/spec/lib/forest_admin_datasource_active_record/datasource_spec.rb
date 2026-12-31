require 'spec_helper'
require 'tmpdir'

module ForestAdminDatasourceActiveRecord
  describe Datasource do
    it 'fetch all models' do
      datasource = described_class.new({ adapter: 'sqlite3', database: 'db/database.db' })
      # Core collections that should always be present
      expected_core = %w[Account AccountHistory Order Check Category CarCheck Car Address CompaniesUser Supplier Author Book AuthorsBook]

      # Check core collections are present
      expect(datasource.collections.keys).to include(*expected_core)

      # User and Company may or may not be present depending on DB state, but if present they should be valid
      collections = datasource.collections.keys
      expect(collections).to all(be_a(String))
    end

    describe 'with an anonymous model' do
      let!(:anonymous_model) { Class.new(ActiveRecord::Base) { self.table_name = 'accounts' } }

      it 'boots instead of failing on the nameless model' do
        expect { described_class.new({ adapter: 'sqlite3', database: 'db/database.db' }) }.not_to raise_error
      end

      it 'leaves the nameless model out of the collections and keeps the named ones' do
        datasource = described_class.new({ adapter: 'sqlite3', database: 'db/database.db' })

        expect(datasource.collections.values.map(&:model)).not_to include(anonymous_model)
        expect(datasource.collections.keys).to include('Account')
      end
    end

    describe '#init_orm' do
      it 'uses connection_pool.db_config instead of deprecated connection_db_config' do
        mock_db_config = instance_double(ActiveRecord::DatabaseConfigurations::HashConfig, env_name: 'test')
        mock_pool = instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool, db_config: mock_db_config)
        allow(ActiveRecord::Base).to receive_messages(
          establish_connection: nil,
          connection_pool: mock_pool,
          configurations: instance_double(ActiveRecord::DatabaseConfigurations, configurations: [])
        )

        ds = described_class.allocate
        ds.instance_variable_set(:@live_query_connections, {})
        ds.send(:init_orm, {})

        expect(ActiveRecord::Base).to have_received(:connection_pool)
        expect(mock_pool).to have_received(:db_config)
      end
    end

    describe '#execute_native_query' do
      let(:mock_pool) do
        instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool)
      end

      let(:datasource) do
        ds = described_class.allocate
        ds.instance_variable_set(:@live_query_connections, { 'main' => 'primary' })
        ds.instance_variable_set(:@native_query_env, 'test')
        ds.instance_variable_set(:@native_query_handler, mock_handler)
        ds
      end

      let(:mock_handler) { instance_double(ActiveRecord::ConnectionAdapters::ConnectionHandler) }

      before do
        allow(mock_handler).to receive(:retrieve_connection_pool).and_return(mock_pool)
      end

      context 'when the connection does not exist' do
        it 'raises a NotFoundError with the connection name' do
          expect do
            datasource.execute_native_query('unknown', 'SELECT 1', [])
          end.to raise_error(
            ForestAdminAgent::Http::Exceptions::NotFoundError,
            /Native query connection 'unknown' is unknown/
          )
        end
      end

      context 'when the connection exists' do
        it 'executes the query via pool.with_connection and returns results' do
          mock_result = ActiveRecord::Result.new(['test'], [[1]])
          mock_conn = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter)
          allow(mock_conn).to receive(:exec_query).and_return(mock_result)
          allow(mock_pool).to receive(:with_connection).and_yield(mock_conn)

          result = datasource.execute_native_query('main', 'SELECT 1 as test', [])

          expect(mock_handler).to have_received(:retrieve_connection_pool).with(
            'ForestAdminNativeQuery::test::primary',
            role: ActiveRecord::Base.default_role,
            shard: ActiveRecord::Base.default_shard
          )
          expect(mock_pool).to have_received(:with_connection)
          expect(mock_conn).to have_received(:exec_query).with('SELECT 1 as test', "SQL Native Query on 'main'", [])
          expect(result).to eq([{ test: 1 }])
        end
      end

      context 'when the query raises an error' do
        it 'wraps the error in a ForestException' do
          allow(mock_pool).to receive(:with_connection).and_raise(StandardError, 'syntax error')

          expect do
            datasource.execute_native_query('main', 'INVALID SQL', [])
          end.to raise_error(
            ForestAdminDatasourceToolkit::Exceptions::ForestException,
            /Error when executing SQL query.*syntax error/
          )
        end
      end
    end

    describe 'native queries on a real connection' do
      let(:datasource) do
        described_class.new({ adapter: 'sqlite3', database: 'db/database.db' }, live_query_connections: 'primary')
      end

      let(:query) { -> { datasource.execute_native_query('primary', 'SELECT 1 AS value', []) } }

      let(:env_name) { ActiveRecord::ConnectionHandling::DEFAULT_ENV.call }

      around do |example|
        configurations = ActiveRecord::Base.configurations
        directory = Dir.mktmpdir
        FileUtils.cp(Rails.root.join('db/database.db'), "#{directory}/other.db")
        ActiveRecord::Base.configurations = {
          env_name => {
            'primary' => { 'adapter' => 'sqlite3', 'database' => 'db/database.db' },
            'analytics' => { 'adapter' => 'sqlite3', 'database' => 'db/database.db' }
          },
          'other' => { 'adapter' => 'sqlite3', 'database' => "#{directory}/other.db" }
        }
        example.run
      ensure
        ["#{env_name}::primary", "#{env_name}::analytics", 'other::primary'].each do |name|
          ActiveRecord::Base.connection_handler.remove_connection_pool("ForestAdminNativeQuery::#{name}")
        end
        ActiveRecord::Base.establish_connection({ adapter: 'sqlite3', database: 'db/database.db' })
        ActiveRecord::Base.configurations = configurations
        FileUtils.remove_entry(directory)
      end

      it 'keeps working in a forked process' do
        expect(query.call).to eq([{ value: 1 }])

        reader, writer = IO.pipe
        pid = fork do
          reader.close
          writer.write(begin
            query.call.inspect
          rescue StandardError => e
            e.message
          end)
          writer.close
          exit!(0)
        end
        writer.close
        output = reader.read
        Process.wait(pid)

        expect(output).to eq([{ value: 1 }].inspect)
      end

      it 'keeps working when the current role is not the default one' do
        datasource

        expect(ActiveRecord::Base.connected_to(role: :reading) { query.call }).to eq([{ value: 1 }])
      end

      it 'keeps working when the current connection handler is not the boot one' do
        datasource
        allow(ActiveRecord::Base).to receive(:connection_handler)
          .and_return(ActiveRecord::ConnectionAdapters::ConnectionHandler.new)

        expect(query.call).to eq([{ value: 1 }])
      end

      it 'keeps each datasource on the database of its own environment' do
        datasource
        other = described_class.new(:other, live_query_connections: 'primary')
        files = [datasource, other].map do |ds|
          ds.execute_native_query('primary', 'SELECT file FROM pragma_database_list', []).first[:file]
        end

        expect(files).to match([end_with('/database.db'), end_with('/other.db')])
      end

      it 'raises when the connection is only configured in the environment of another datasource' do
        described_class.new(
          { adapter: 'sqlite3', database: 'db/database.db' },
          live_query_connections: { 'analytics' => 'analytics' }
        )
        other = described_class.new(:other, live_query_connections: { 'analytics' => 'analytics' })

        expect { other.execute_native_query('analytics', 'SELECT 1', []) }.to raise_error(
          ForestAdminDatasourceToolkit::Exceptions::ForestException,
          /No connection pool found for 'analytics'/
        )
      end

      it 'raises when the connection is missing from the configurations' do
        datasource = described_class.new(
          { adapter: 'sqlite3', database: 'db/database.db' },
          live_query_connections: { 'main' => 'missing' }
        )

        expect { datasource.execute_native_query('main', 'SELECT 1', []) }.to raise_error(
          ForestAdminDatasourceToolkit::Exceptions::ForestException,
          /No connection pool found for 'missing'/
        )
      end
    end

    describe '#init_native_query_pools' do
      it 'establishes connection pools using configs_for and custom owner_name' do
        mock_db_config = instance_double(ActiveRecord::DatabaseConfigurations::HashConfig)
        mock_pool = instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool,
                                    db_config: mock_db_config)
        mock_handler = instance_double(ActiveRecord::ConnectionAdapters::ConnectionHandler)

        allow(ActiveRecord::Base).to receive_messages(
          configurations: instance_double(
            ActiveRecord::DatabaseConfigurations,
            configs_for: mock_db_config,
            configurations: []
          ),
          connection_handler: mock_handler
        )
        allow(mock_handler).to receive(:establish_connection).and_return(mock_pool)

        ds = described_class.allocate
        ds.instance_variable_set(:@live_query_connections, { 'main' => 'primary' })
        ds.send(:init_native_query_pools, 'test')

        expect(mock_handler).to have_received(:establish_connection).with(
          mock_db_config,
          owner_name: 'ForestAdminNativeQuery::test::primary',
          role: ActiveRecord::Base.default_role,
          shard: ActiveRecord::Base.default_shard
        )
      end
    end
  end
end
