module ForestAdminDatasourceCustomizer
  module Decorators
    module Action
      class ActionDatasourceDecorator < ForestAdminDatasourceToolkit::Decorators::DatasourceDecorator
        # What `context.audit_trail.record` writes to, plugged by the agent when its audit trail is on.
        attr_writer :audit_recorder

        def initialize(child_datasource)
          super(child_datasource, ActionCollectionDecorator)
        end

        def record_change(caller, change)
          return @audit_recorder.record(caller, change) if @audit_recorder
          return if @warned

          @warned = true
          ForestAdminAgent::Facades::Container.logger.log(
            'Warn',
            '[ForestAdmin] context.audit_trail.record is ignored: it needs the audit trail of the agent to be ' \
            'configured, and only works in actions defined on the agent.'
          )
        end
      end
    end
  end
end
