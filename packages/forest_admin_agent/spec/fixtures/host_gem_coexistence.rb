require 'json'
require 'active_support/all'

def load_agent
  require 'active_record'
  require 'forest_admin_datasource_toolkit'
  require 'forest_admin_datasource_customizer'
  require 'forest_admin_agent'
  Zeitwerk::Loader.eager_load_all
end

HostAuthor = Struct.new(:id, :name)

class HostBook
  attr_reader :id, :title, :author

  def initialize
    @id = 1
    @title = 'Dune'
    @author = HostAuthor.new(2, 'Herbert')
  end
end

def forest_document
  toolkit = ForestAdminDatasourceToolkit
  datasource = toolkit::Datasource.new
  key = toolkit::Schema::ColumnSchema.new(column_type: 'Number', is_primary_key: true)
  author = toolkit::Collection.new(datasource, 'HostAuthor')
  author.add_fields('id' => key)
  book = toolkit::Collection.new(datasource, 'HostBook')
  book.add_fields(
    'id' => key,
    'author' => toolkit::Schema::Relations::ManyToOneSchema.new(
      foreign_key: 'author_id', foreign_key_target: 'id', foreign_collection: 'HostAuthor'
    )
  )
  [author, book].each { |collection| datasource.add_collection(collection) }
  ForestAdminAgent::Facades::Container.define_singleton_method(:datasource) { datasource }

  ForestAdminAgent::Serializer::JsonApi.serialize(
    { 'id' => 1, 'author' => { 'id' => 2 } }, class_name: 'HostBook', include: ['author']
  )
end

def host_document(gem_name)
  case gem_name
  when 'jsonapi-serializer'
    serializer = Class.new do
      include JSONAPI::Serializer

      set_type :host_book
      attributes :title
    end
    serializer.new(HostBook.new).serializable_hash
  when 'jsonapi-serializers'
    Object.const_set(:HostAuthorSerializer, Class.new do
      include JSONAPI::Serializer

      attribute :name
    end)
    Object.const_set(:HostBookSerializer, Class.new do
      include JSONAPI::Serializer

      attribute :title
      has_one :author
    end)
    JSONAPI::Serializer.serialize(HostBook.new, include: ['author'], skip_collection_check: true)
  end
end

order, gem_name, output_path = ARGV
entry_point = { 'jsonapi-serializer' => 'jsonapi/serializer', 'jsonapi-serializers' => 'jsonapi-serializers' }[gem_name]

require entry_point if order == 'host_first'
load_agent
defined_by_agent = order != 'host_first' && !defined?(JSONAPI).nil?
require entry_point if order == 'agent_first'

forest = forest_document
result = { defined_by_agent: defined_by_agent, forest: forest, host: host_document(gem_name) }
File.write(output_path, JSON.generate(result))
