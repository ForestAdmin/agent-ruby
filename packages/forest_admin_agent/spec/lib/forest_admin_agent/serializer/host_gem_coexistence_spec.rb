require 'spec_helper'
require 'open3'
require 'rbconfig'
require 'tempfile'

module ForestAdminAgent
  module Serializer
    # Each case runs in its own process: the two host gems cannot be loaded together, nor unloaded.
    describe JsonApi do
      def run_with(order, gem_name)
        script = File.expand_path('../../../fixtures/host_gem_coexistence.rb', __dir__)
        Tempfile.create('host_gem_coexistence') do |result|
          output, status = Open3.capture2e(RbConfig.ruby, script, order, gem_name, result.path)
          raise output unless status.success?

          JSON.parse(File.read(result.path))
        end
      end

      gem_names = %w[jsonapi-serializer jsonapi-serializers]

      %w[host_first agent_first].each do |order|
        gem_names.each do |gem_name|
          it "leaves #{gem_name} to the host application (#{order})" do
            result = run_with(order, gem_name)

            expect(result['defined_by_agent']).to be(false)
            expect(result['forest']['data']).to include('type' => 'HostBook', 'id' => '1')
            expect(result['forest']['included'].map { |resource| resource['type'] }).to eq(['HostAuthor'])
            expect(result['host']['data']['attributes']).to eq('title' => 'Dune')
          end
        end
      end

      it 'keeps the includes and types of the host serializers' do
        result = run_with('host_first', 'jsonapi-serializers')

        expect(result['host']['data']['type']).to eq('host-books')
        expect(result['host']['included'].first).to include('type' => 'host-authors', 'attributes' => { 'name' => 'Herbert' })
      end
    end
  end
end
