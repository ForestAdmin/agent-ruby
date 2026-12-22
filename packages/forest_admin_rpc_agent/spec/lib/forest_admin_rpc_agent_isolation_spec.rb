require 'spec_helper'
require 'open3'
require 'rbconfig'

# In its own process: a constant loaded by another spec would hide or fake the result.
describe ForestAdminRpcAgent do
  it 'does not load a JSONAPI constant into the host application' do
    script = <<~RUBY
      require 'rails'
      require 'action_controller/railtie'
      require 'forest_admin_rpc_agent'
      Zeitwerk::Loader.eager_load_all
      print "JSONAPI: \#{defined?(JSONAPI).inspect}"
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, '-e', script)

    expect(status).to be_success, output
    expect(output).to end_with('JSONAPI: nil')
  end
end
