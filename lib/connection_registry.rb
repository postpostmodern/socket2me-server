# frozen_string_literal: true

module Socket2Me
  # Tracks the live tunnel for each username: one registration per user, and a
  # new one replaces the old.
  #
  # There is no lock here on purpose. See the concurrency note on Socket2Me::App.
  class ConnectionRegistry
    def initialize
      @by_user = {}
    end

    def register(username, conn_info)
      @by_user[username] = conn_info
    end

    # Removes the registration only if it is still this exact one. When a client
    # reconnects before the server notices the old socket has died, the old
    # handler's cleanup runs after the new registration and must not remove it.
    def deregister(username, conn_info)
      @by_user.delete(username) if @by_user[username].equal?(conn_info)
    end

    def get(username)
      @by_user[username]
    end
  end
end
