# frozen_string_literal: true

require "test_helper"
require "connection_registry"

class ConnectionRegistryTest < Minitest::Test
  def setup
    @registry = Socket2Me::ConnectionRegistry.new
  end

  def test_registers_and_looks_up
    info = { outbound: :queue }
    @registry.register("k7x2pq9wz3ma", info)
    assert_same info, @registry.get("k7x2pq9wz3ma")
    assert_nil @registry.get("m4q9zt2rv8nb")
  end

  def test_a_new_registration_replaces_the_old
    old = { outbound: :old }
    new = { outbound: :new }
    @registry.register("k7x2pq9wz3ma", old)
    @registry.register("k7x2pq9wz3ma", new)
    assert_same new, @registry.get("k7x2pq9wz3ma")
  end

  # A client reconnects before the server notices the old socket died; the old
  # handler's cleanup then runs second and must not remove the new registration.
  def test_stale_deregister_leaves_the_new_registration
    old = { outbound: :old }
    new = { outbound: :new }
    @registry.register("k7x2pq9wz3ma", old)
    @registry.register("k7x2pq9wz3ma", new)
    @registry.deregister("k7x2pq9wz3ma", old)
    assert_same new, @registry.get("k7x2pq9wz3ma")
  end

  # Identity, not equality: a different hash with the same contents is not the
  # registration and must not remove it.
  def test_deregister_compares_by_identity
    info = { outbound: :queue }
    @registry.register("k7x2pq9wz3ma", info)
    @registry.deregister("k7x2pq9wz3ma", { outbound: :queue })
    assert_same info, @registry.get("k7x2pq9wz3ma")

    @registry.deregister("k7x2pq9wz3ma", info)
    assert_nil @registry.get("k7x2pq9wz3ma")
  end
end
