module ForestAdminDatasourceZendesk
  class Configuration
    SUBDOMAIN_FORMAT = /\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/

    attr_reader :subdomain, :username, :token

    def initialize(subdomain:, username:, token:)
      @subdomain = subdomain
      @username  = username
      @token     = token
      validate!
    end

    def url
      "https://#{@subdomain}.zendesk.com/api/v2"
    end

    private

    def validate!
      validate_presence!
      validate_subdomain_format!
    end

    def validate_presence!
      missing = []
      missing << 'subdomain' if blank?(@subdomain)
      missing << 'username'  if blank?(@username)
      missing << 'token'     if blank?(@token)
      return if missing.empty?

      raise ConfigurationError,
            "ForestAdminDatasourceZendesk missing required config: #{missing.join(", ")}"
    end

    def validate_subdomain_format!
      return if SUBDOMAIN_FORMAT.match?(@subdomain.to_s)

      raise ConfigurationError,
            'ForestAdminDatasourceZendesk invalid config: subdomain must be a single DNS label ' \
            '(letters, digits and hyphens, 63 characters at most, no hyphen at either end)'
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end
  end
end
