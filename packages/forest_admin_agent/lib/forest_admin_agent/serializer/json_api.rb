# Adapted from jsonapi-serializers 1.0.1 (MIT, Copyright (c) 2015 Mike Fotinakis), see LICENSE-jsonapi-serializers.
# Kept under our own namespace because the top-level JSONAPI::Serializer belongs to the host application.
module ForestAdminAgent
  module Serializer
    module JsonApi
      class Error < StandardError; end
      class AmbiguousCollectionError < Error; end
      class InvalidIncludeError < Error; end

      class << self
        def serialize(objects, class_name:, is_collection: false, include: nil, meta: nil)
          assert_collection_flag(objects, is_collection)

          paths = (include.is_a?(String) ? include.split(',') : include)&.uniq
          options = { class_name: class_name }
          options[:include_linkages] = paths.map { |path| path.to_s.split('.').first } if paths

          result = { 'data' => serialize_data(objects, is_collection, options) }
          result['meta'] = meta if meta
          result['included'] = serialize_included(is_collection ? objects.to_a : [objects], paths, options) if paths
          result
        end

        private

        def assert_collection_flag(objects, is_collection)
          if is_collection && !objects.respond_to?(:each)
            raise AmbiguousCollectionError, 'Attempted to serialize a single object as a collection.'
          end

          return unless !is_collection && objects.is_a?(Array)

          raise AmbiguousCollectionError,
                'Must provide `is_collection: true` to `serialize` when serializing collections.'
        end

        def serialize_data(objects, is_collection, options)
          return serialize_resource(objects, options) unless is_collection

          objects.map { |object| serialize_resource(object, options) }
        end

        def serialize_resource(object, options)
          return if object.nil?

          serializer = ForestSerializer.new(object, options)
          id = serializer.id
          attributes = serializer.attributes
          relationships = serializer.relationships

          data = { 'type' => serializer.type.to_s }
          data['id'] = id unless id.empty?
          data['attributes'] = attributes unless attributes.empty?
          data['links'] = serializer.links
          data['relationships'] = relationships unless relationships.empty?
          data
        end

        def serialize_included(objects, paths, options)
          inclusion_tree = build_inclusion_tree(paths)
          included = {}
          objects.compact.each { |object| collect_included(object, inclusion_tree, included, options) }

          included.values.map { |entry| serialize_resource(entry[:object], entry[:options]) }
        end

        # ['author', 'comments.user'] => { 'author' => {}, 'comments' => { 'user' => {} } }
        def build_inclusion_tree(paths)
          paths.each_with_object({}) do |path, tree|
            path.split('.').reduce(tree) { |level, name| level[name.strip] ||= {} }
          end
        end

        def collect_included(object, inclusion_tree, included, options)
          serializer = ForestSerializer.new(object, options)

          inclusion_tree.each do |relation_name, child_tree|
            related_objects = related_objects(serializer, relation_name)
            next if related_objects.empty?

            related_options = options.merge(class_name: serializer.related_class_name(relation_name))
            related_objects.each do |related|
              add_included(related, child_tree.keys, included, related_options)
              collect_included(related, child_tree, included, related_options)
            end
          end
        end

        def related_objects(serializer, relation_name)
          key = relation_name.to_sym
          to_one = serializer.has_one_relationships[key]
          to_many = serializer.has_many_relationships[key]
          raise InvalidIncludeError, "'#{relation_name}' is not a valid include." unless to_one || to_many

          return serializer.has_many_relationship(key, to_many) || [] if to_many

          related = serializer.has_one_relationship(key, to_one)
          related.nil? || related.empty? ? [] : [related]
        end

        # A resource reached through several paths appears once, with the linkages of all of them.
        def add_included(object, linkages, included, options)
          serializer = ForestSerializer.new(object, options)
          key = [serializer.type, serializer.id]
          linkages |= included[key][:options][:include_linkages] if included.key?(key)

          included[key] = { object: object, options: options.merge(include_linkages: linkages) }
        end
      end
    end
  end
end
