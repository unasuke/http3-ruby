# frozen_string_literal: true

require "test_helper"
require "pp"
require "socket"

# HTTP3::Connection, the handle a Rack application gets in
# env["http3.connection"], without a server.
class TestConnectionHandle < Minitest::Test
  # What Connection.info_from reads from a QUIC connection.
  FakeQUIC = Struct.new(:alpn_protocol, :negotiated_version, :cipher_suite, :remote_address, keyword_init: true)

  # Random, so that one connection's key does not tell another's.
  def test_key_is_random_hex
    first = new_connection
    second = new_connection
    assert_match(/\A\h{32}\z/, first.key)
    assert_predicate first.key, :frozen?
    refute_equal first.key, second.key
  end

  def test_keys_made_on_several_threads_differ
    keys = Array.new(4) { Thread.new { Array.new(100) { new_connection.key } } }.flat_map(&:value)
    assert_equal 400, keys.uniq.size
  end

  def test_info_starts_with_every_key_nil
    info = new_connection.info
    assert_equal({alpn: nil, quic_version: nil, cipher_suite: nil, remote_address: nil}, info)
    assert_predicate info, :frozen?
  end

  def test_update_info_replaces_it_with_a_frozen_hash
    connection = new_connection
    info = {alpn: "h3", quic_version: 1, cipher_suite: "TLS_AES_128_GCM_SHA256", remote_address: "203.0.113.5:54321"}
    assert_nil connection.update_info(info)
    assert_equal info, connection.info
    assert_predicate connection.info, :frozen?
    assert_same connection.info, connection.info
  end

  def test_flush_qlog_calls_flush_once
    calls = 0
    connection = new_connection(flush: -> { calls += 1 })
    assert_nil connection.flush_qlog
    assert_equal 1, calls
  end

  def test_flush_qlog_without_a_qlog_does_not_call_flush
    calls = 0
    connection = new_connection(qlog_path: nil, flush: -> { calls += 1 })
    assert_nil connection.qlog_path
    assert_nil connection.flush_qlog
    assert_equal 0, calls
  end

  def test_qlog_path
    assert_equal "/var/qlog/0a1b.sqlog", new_connection.qlog_path
  end

  def test_after_mark_closed
    calls = 0
    connection = new_connection(flush: -> { calls += 1 })
    info = {alpn: "h3", quic_version: 1, cipher_suite: "TLS_AES_128_GCM_SHA256", remote_address: "203.0.113.5:54321"}
    connection.update_info(info)
    assert_nil connection.mark_closed

    assert_nil connection.qlog_path
    assert_nil connection.flush_qlog
    assert_equal 0, calls
    assert_equal info, connection.info
    assert_equal "#<HTTP3::Connection key=#{connection.key} closed>", connection.inspect
  end

  # The flush callable holds the QUIC connection; a handle the application
  # keeps must not keep a closed connection from being collected.
  def test_mark_closed_lets_go_of_flush
    connection = new_connection
    connection.mark_closed
    assert_nil connection.instance_variable_get(:@flush)
  end

  # No qlog path, address or info: an error page that shows the env must not
  # show where the qlog is.
  def test_inspect_shows_only_the_key
    connection = new_connection
    connection.update_info({alpn: "h3", quic_version: 1, cipher_suite: "TLS_AES_128_GCM_SHA256",
                            remote_address: "203.0.113.5:54321"})
    assert_equal "#<HTTP3::Connection key=#{connection.key}>", connection.inspect
    refute_includes connection.pretty_inspect, "qlog"
  end

  def test_info_from_a_quic_connection
    quic = FakeQUIC.new(alpn_protocol: "h3".b.freeze, negotiated_version: :v1,
      cipher_suite: "TLS_AES_128_GCM_SHA256", remote_address: Addrinfo.udp("203.0.113.5", 54_321))
    info = HTTP3::Connection.info_from(quic)
    assert_equal({alpn: "h3", quic_version: 0x00000001, cipher_suite: "TLS_AES_128_GCM_SHA256",
                  remote_address: "203.0.113.5:54321"}, info)
    assert_predicate info, :frozen?
  end

  def test_info_from_converts_the_versions_it_knows
    assert_equal 0x00000001, info_from(negotiated_version: :v1)[:quic_version]
    assert_equal 0x6b3343cf, info_from(negotiated_version: :v2)[:quic_version]
    assert_nil info_from(negotiated_version: nil)[:quic_version]
    assert_nil info_from(negotiated_version: :v3)[:quic_version]
  end

  def test_info_from_writes_addresses
    assert_equal "203.0.113.5:54321", info_from(remote_address: Addrinfo.udp("203.0.113.5", 54_321))[:remote_address]
    assert_equal "[2001:db8::1]:54321", info_from(remote_address: Addrinfo.udp("2001:db8::1", 54_321))[:remote_address]
  end

  # As raiha.connection does, an IPv4 client reached through an IPv6
  # socket is written without ::ffff:.
  def test_info_from_writes_an_ipv4_mapped_address_as_ipv4
    address = Addrinfo.udp("::ffff:203.0.113.5", 54_321)
    assert_equal "203.0.113.5:54321", info_from(remote_address: address)[:remote_address]
  end

  def test_info_from_before_the_values_are_settled
    assert_equal({alpn: nil, quic_version: nil, cipher_suite: nil, remote_address: nil}, info_from)
  end

  private

  def new_connection(qlog_path: "/var/qlog/0a1b.sqlog", flush: -> {})
    HTTP3::Connection.new(qlog_path: qlog_path, flush: flush)
  end

  def info_from(**values)
    HTTP3::Connection.info_from(FakeQUIC.new(**values))
  end
end

# HTTP3::Server::QlogFlushes, which hands Connection#flush_qlog from the
# workers to the thread that drives the connections, without a server.
# wake tells the test that a request has been queued: it is called once
# the request is.
class TestQlogFlushes < Minitest::Test
  QlogFlushes = HTTP3::Server.const_get(:QlogFlushes)

  # A QUIC connection that counts its flushes.
  class FakeConn
    attr_reader :flushes

    def initialize(fail: false)
      @flushes = 0
      @fail = fail
    end

    def flush_qlog
      @flushes += 1
      raise "the flush failed" if @fail
    end
  end

  def setup
    @woken = Thread::Queue.new
    @flushes = QlogFlushes.new(wake: -> { @woken << true })
  end

  def test_serve_flushes_and_answers_the_request
    conn = FakeConn.new
    worker = Thread.new { @flushes.request(conn) }
    @woken.pop
    assert_nil @flushes.serve
    assert worker.join(5), "the request did not return"
    assert_nil worker.value
    assert_equal 1, conn.flushes
  end

  # A request queued when the server stops is answered without a flush.
  def test_stop_answers_a_queued_request
    conn = FakeConn.new
    worker = Thread.new { @flushes.request(conn) }
    @woken.pop
    assert_nil @flushes.stop
    assert worker.join(5), "the request did not return"
    assert_nil worker.value
    assert_equal 0, conn.flushes
  end

  # Once stopped, a request is not queued, and returns at once.
  def test_request_after_stop_returns_at_once
    @flushes.stop
    conn = FakeConn.new
    assert_nil @flushes.request(conn)
    assert_empty @woken
    assert_nil @flushes.serve
    assert_equal 0, conn.flushes
  end

  # A flush that raises leaves no request waiting: its own and those after
  # it are answered.
  def test_serve_answers_every_request_when_a_flush_raises
    failing = FakeConn.new(fail: true)
    other = FakeConn.new
    workers = [failing, other].map do |conn|
      Thread.new { @flushes.request(conn) }.tap { @woken.pop }
    end
    assert_raises(RuntimeError) { @flushes.serve }
    workers.each { |worker| assert worker.join(5), "a request did not return" }
  end
end
