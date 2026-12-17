module ForestAdminDatasourceCustomizer
  module Decorators
    module Action
      module Context
        class AuditTrailContext
          def initialize(datasource, caller)
            @datasource = datasource
            @caller = caller
          end

          # Add to the audit trail a change this action made outside of Forest (an API call, for instance).
          #
          # Call it once per impacted record, after the change succeeded. It never raises: a failure to record
          # is logged, as the change itself already happened.
          #
          # Expects `collection:`, `record_id:` (an array for a composite key), and the state of the record
          # `before:` and `after:` the change, nil when it did not exist.
          # @example
          #   before = context.get_record(%w[id status])
          #   account = api.suspend_account(before['id'])
          #   context.audit_trail.record(
          #     collection: 'accounts', record_id: before['id'],
          #     before: before, after: { 'id' => account.id, 'status' => account.status }
          #   )
          def record(**change)
            @datasource.record_change(@caller, change)

            nil
          end
        end
      end
    end
  end
end
