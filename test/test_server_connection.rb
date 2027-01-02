# frozen_string_literal: true

require "test_helper"
require "json"

# env["http3.connection"], with the server in a child process. The
# application answers with what it found, a Hash dumped with Marshal; it
# tells the test of its progress through a pipe, a line an event, and
# /flush-after-release waits for a byte on another pipe.
class TestServerConnection < Minitest::Test
  include TestCertificates
  include TestPostQuantum
  include TestServerProcess

  # The options of the tests that need more than the defaults.
  OPTIONS = {
    "test_without_qlog_dir_there_is_no_qlog" => {qlog_dir: nil},
    "test_qlog_stops_at_qlog_max_bytes" => {qlog_max_bytes: 4_096},
    # Two TERMs sent at once may arrive as one, and the drain would then
    # wait for a response the test no longer reads.
    "test_flush_qlog_while_stopping_returns" => {shutdown_timeout: 1}
  }.freeze

  # The bytes of a server's X25519MLKEM768 key share; an X25519 one has 32.
  X25519MLKEM768_KEY_SHARE = 1_120

  def setup
    @dir = Dir.mktmpdir("http3-connection-")
    @log_path = File.join(@dir, "server.log")
    @qlog_dir = File.join(@dir, "qlog")
    Dir.mkdir(@qlog_dir)
    @clients = []
    @events = +""
    @release_r, @release_w = IO.pipe
    @events_r, @events_w = IO.pipe
    release_r = @release_r
    events_w = @events_w
    options = {qlog_dir: @qlog_dir}.merge(OPTIONS.fetch(name, {}))
    @pid, @port = start_server(
      log_path: @log_path,
      certificate_path: credentials.certificate_path, private_key_path: credentials.private_key_path,
      **options
    ) do
      # In the child.
      build_app(release_r, events_w)
    end
    @release_r.close
    @events_w.close
  end

  # The pipe is closed first, so that an application still waiting on it
  # goes on.
  def teardown
    @clients.each(&:close)
    @release_w.close
    stop_server(@pid) if @pid
    @events_r.close
    FileUtils.remove_entry(@dir)
  end

  def test_requests_of_a_connection_share_the_handle
    client = connect
    first = answer(client, "/handle")
    second = answer(client, "/handle")
    assert_equal first[:object_id], second[:object_id]
    assert_equal first[:key], second[:key]
    assert_match(/\A\h{32}\z/, first[:key])

    other = answer(connect, "/handle")
    refute_equal first[:key], other[:key]
  end

  def test_info
    client = connect
    info = answer(client, "/handle")[:info]
    assert_equal "h3", info[:alpn]
    assert_equal HTTP3::Connection::QUIC_VERSIONS.fetch(client.quic.negotiated_version), info[:quic_version]
    # The server prefers its own order, whose first suite this is.
    assert_equal "TLS_AES_128_GCM_SHA256", info[:cipher_suite]
    assert_equal "127.0.0.1:#{client.local_port}", info[:remote_address]
  end

  # The client offers nothing else. Its ClientHello takes two datagrams.
  def test_post_quantum_key_exchange
    require_x25519mlkem768
    assert_operator server_hello_bytes(:x25519mlkem768), :>, X25519MLKEM768_KEY_SHARE
  end

  # A ClientHello in one datagram. Where OpenSSL has X25519MLKEM768, the
  # other tests' clients offer it, and their ClientHello takes two.
  def test_classic_key_exchange
    assert_operator server_hello_bytes(:x25519), :<, X25519MLKEM768_KEY_SHARE
  end

  # The client sends a key share for X25519 only, and the server, which
  # prefers X25519MLKEM768, asks for one for that. Had it not asked, the
  # handshake would have ended with X25519.
  def test_key_exchange_after_a_hello_retry_request
    require_x25519mlkem768
    assert_operator server_hello_bytes(:x25519, :x25519mlkem768), :>, X25519MLKEM768_KEY_SHARE
  end

  # flush_qlog on a worker writes out what the qlog had buffered, whole
  # records that read as JSON-SEQ up to the last "\n".
  def test_flush_qlog_from_a_worker
    found = answer(connect, "/flush")
    assert_nil found[:result]
    assert_equal File.join(File.realpath(@qlog_dir), File.basename(found[:path])), File.realpath(found[:path])
    # Something was always buffered: a record that did not fit in the
    # buffer is buffered once the buffer is written out.
    assert_operator found[:after], :>, found[:before]

    content = read_qlog(found[:path])
    assert_operator content.bytesize, :>=, found[:after]
    records = content.split("\x1e").reject(&:empty?)
    records.each { |record| assert record.end_with?("\n"), "a record does not end with a newline" }
    records = records.map { |record| JSON.parse(record) }
    assert_equal "application/qlog+json-seq", records.first["serialization_format"]
  end

  def test_without_qlog_dir_there_is_no_qlog
    found = answer(connect, "/flush")
    assert_nil found[:path]
    assert_nil found[:result]
  end

  # Without the limit the qlog would be past 9,000 bytes by the first
  # flush, so it has stopped by then; the connection goes on.
  def test_qlog_stops_at_qlog_max_bytes
    client = connect
    size = answer(client, "/flush")[:after]
    assert_includes 1..4_096, size
    5.times { assert_equal size, answer(client, "/flush")[:after] }
  end

  # A handle the application keeps after its connection closed: no qlog
  # path, flush_qlog does nothing, info stays. The server lets go of the
  # connection once its closing period is over, so the test asks again
  # until then.
  def test_handle_after_its_connection_closed
    client = connect
    key = answer(client, "/keep")[:key]
    client.close
    @clients.delete(client)

    other = connect
    deadline = now + 10
    kept = answer(other, "/kept")
    until kept[:qlog_path].nil?
      flunk "the kept handle still has its qlog path after 10 seconds" if now > deadline

      sleep 0.05
      kept = answer(other, "/kept")
    end
    assert_equal key, kept[:key]
    assert_nil kept[:result]
    assert_equal "h3", kept[:info][:alpn]
    assert_equal "#<HTTP3::Connection key=#{key} closed>", kept[:inspect]
  end

  # A client that comes from a new port, as after a NAT rebinding: info has
  # the new address from the next request on, and the handle is the same.
  # The first request also lets the rest of the handshake (NEW_CONNECTION_ID
  # and so on) go through before the rebinding.
  def test_info_follows_a_migration
    client = connect
    before = answer(client, "/handle")
    assert_equal "127.0.0.1:#{client.local_port}", before[:info][:remote_address]

    port = client.rebind
    after = answer(client, "/handle")
    assert_equal "127.0.0.1:#{port}", after[:info][:remote_address]
    assert_equal before[:object_id], after[:object_id]
    assert_equal before[:key], after[:key]
  end

  # A worker that calls flush_qlog while the server stops gets back at
  # once, however the server has got on: the loop flushes it at the end of
  # a turn, stop_workers answers it, or it is not queued at all. Which of
  # them happens is not settled here; QlogFlushes's own tests take each.
  def test_flush_qlog_while_stopping_returns
    client = connect
    client.request(:get, "/flush-after-release")
    client.pump_until do
      read_events
      @events.include?("waiting\n")
    end
    Process.kill("TERM", @pid)
    Process.kill("TERM", @pid)
    @release_w.write("x")
    status = wait_server(@pid, timeout: 10)
    @pid = nil
    assert_predicate status, :success?
    read_events
    assert_includes @events, "flushed\n"
    refute_match(/workers_still_running/, File.read(@log_path))
  end

  private

  def build_app(release_r, events_w)
    events_w.sync = true
    kept = nil
    lambda do |env|
      connection = env["http3.connection"]
      found = case env["PATH_INFO"]
      when "/handle"
        {object_id: connection.object_id, key: connection.key, info: connection.info}
      when "/flush"
        path = connection.qlog_path
        before = path && File.size(path)
        result = connection.flush_qlog
        {path: path, before: before, after: path && File.size(path), result: result}
      when "/keep"
        kept = connection
        {key: connection.key}
      when "/kept"
        {key: kept.key, qlog_path: kept.qlog_path, result: kept.flush_qlog, info: kept.info, inspect: kept.inspect}
      when "/flush-after-release"
        events_w.write("waiting\n")
        release_r.read(1)
        connection.flush_qlog
        events_w.write("flushed\n")
        {}
      end
      [200, {}, [Marshal.dump(found)]]
    end
  end

  # settings are QUIC::Settings fields of the client.
  def connect(**settings)
    H3TestClient::QuicTransport.connect(@port, ca_file: credentials.ca_file, **settings)
      .tap { |client| @clients << client }
  end

  # Have the server answer a client that offers key_exchanges, in this
  # order, and return how many bytes of TLS the server sent in Initial
  # packets: its ServerHello, which has its key share, and the
  # HelloRetryRequest before it if it sent one (under 100 bytes).
  def server_hello_bytes(*key_exchanges)
    client = connect(key_exchanges: key_exchanges)
    info = answer(client, "/handle")[:info]
    assert_equal "h3", info[:alpn]
    assert_equal "TLS_AES_128_GCM_SHA256", info[:cipher_suite]

    records = read_qlog(answer(client, "/flush")[:path]).split("\x1e").reject(&:empty?).map { |record| JSON.parse(record) }
    sent = records.select { |record| record["name"] == "quic:packet_sent" }.map { |record| record["data"] }
    initial = sent.select { |packet| packet["header"]["packet_type"] == "initial" }
    crypto = initial.flat_map { |packet| packet["frames"] }.select { |frame| frame["frame_type"] == "crypto" }
    crypto.map { |frame| frame["offset"] + frame["raw"]["length"] }.max
  end

  # The qlog at path, up to the end of its last whole record.
  def read_qlog(path)
    content = File.binread(path)
    content.byteslice(0, content.rindex("\n") + 1)
  end

  # What the application found for path, on client.
  def answer(client, path)
    id = client.request(:get, path)
    client.pump_until { client.response(id).finished? }
    response = client.response(id)
    assert_equal 200, response.status, path
    Marshal.load(response.body) # rubocop:disable Security/MarshalLoad
  end

  def read_events
    loop do
      chunk = @events_r.read_nonblock(65_536, exception: false)
      break unless chunk.is_a?(String)

      @events << chunk
    end
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
