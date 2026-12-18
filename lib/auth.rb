# frozen_string_literal: true

require "yaml"
require "openssl"
require "digest"

module Socket2Me
  # The users who may open a tunnel and their tokens, loaded at boot, and the
  # check of a login against them.
  module Auth
    module_function

    DEFAULT_PATH = File.expand_path("../config/server.yml", __dir__)

    # Token source, in precedence order:
    #   1. S2M_USERS env — "user:token,user:token" — how Kamal injects the secret.
    #   2. config/server.yml — local development only.
    #
    # Raises if neither yields at least one user. The app calls this at boot, so
    # a missing or empty config stops the server from starting instead of
    # surfacing later as a failed login.
    def load_users(config_path = ENV.fetch("S2M_USERS_PATH", DEFAULT_PATH))
      @users = from_env? ? parse_env(ENV.fetch("S2M_USERS")) : parse_file(config_path)
      raise ArgumentError, "no users configured: set S2M_USERS or add users to #{config_path}" if @users.empty?

      @users
    end

    def from_env?
      !ENV["S2M_USERS"].to_s.strip.empty?
    end

    def parse_file(path)
      data = File.exist?(path) ? YAML.load_file(path) : nil
      users = data.is_a?(Hash) ? data["users"] : nil
      return {} unless users.is_a?(Hash)

      users.transform_keys(&:to_s).transform_values(&:to_s)
    end

    def parse_env(str)
      str.split(",").each_with_object({}) do |pair, users|
        pair = pair.strip
        next if pair.empty?

        user, token = pair.split(":", 2)
        if user.nil? || token.nil? || user.empty? || token.empty?
          raise ArgumentError, "S2M_USERS entry #{pair.inspect} must be user:token"
        end
        raise ArgumentError, "S2M_USERS lists user #{user.inspect} more than once" if users.key?(user)

        users[user] = token
      end
    end

    def users
      @users ||= load_users
    end

    def reset!
      @users = nil
    end

    # Fail fast on roster drift: the deployed token set must equal the committed
    # roster exactly. A roster user with no token would be refused at login; a
    # token for a user not in the roster is a credential for a subdomain that
    # kamal-proxy has no cert or route for. Both are deploy bugs, so raise at
    # load rather than run half-configured: the Falcon worker never serves and
    # the deploy fails its healthcheck.
    def verify_roster!(names)
      have = users.keys.sort
      want = Array(names).map(&:to_s).sort
      return true if have == want

      problems = []
      missing = want - have
      extra = have - want
      problems << "roster users without tokens: #{missing.join(", ")}" unless missing.empty?
      problems << "tokens for users not in roster: #{extra.join(", ")}" unless extra.empty?
      raise ArgumentError, "S2M_USERS does not match config/users.yml — #{problems.join("; ")}"
    end

    def verify_token(username, token)
      expected = users[username]
      # Unknown users and missing or empty tokens are refused here: compared as
      # strings below, an unknown user’s token (nil) would match an empty one.
      return false if expected.nil?
      return false if token.nil? || token.to_s.empty?

      secure_equal?(expected.to_s, token.to_s)
    end

    # Constant-time comparison that does not leak length. Both sides are hashed
    # to a fixed 32 bytes first so fixed_length_secure_compare never raises on
    # differing lengths (which would itself be a timing/length side channel).
    def secure_equal?(left, right)
      OpenSSL.fixed_length_secure_compare(
        Digest::SHA256.digest(left),
        Digest::SHA256.digest(right)
      )
    end
  end
end
