# frozen_string_literal: true

require "securerandom"

module HTTP3
  # One QUIC connection, as a Rack application sees it in
  # env["http3.connection"]: every request of a connection gets the same
  # object. It has the same methods as raiha's raiha.connection:
  #
  #   connection = env["http3.connection"]
  #   connection.key        # => "3f2a9c1e5b7d4e8a9c217d4e5f6a8b90"
  #   connection.flush_qlog # writes out the qlog records buffered so far
  #   connection.qlog_path  # => "/var/qlog/0a1b....sqlog", or nil
  #   connection.info       # => {alpn: "h3", quic_version: 1, ...}
  #
  # The Server makes one when it takes a connection, and calls #update_info
  # and #mark_closed; the application calls neither. A test of an
  # application may make one with .new.
  class Connection
    # The QUIC versions as the quic gem names them, and as numbers.
    QUIC_VERSIONS = {v1: 0x00000001, v2: 0x6b3343cf}.freeze

    # #info until the Server first reads the connection.
    UNKNOWN_INFO = {alpn: nil, quic_version: nil, cipher_suite: nil, remote_address: nil}.freeze
    private_constant :UNKNOWN_INFO

    class << self
      # The Hash #info returns, read from quic_conn, a QUIC::Connection, on
      # the thread that drives it: :alpn (String, such as "h3"),
      # :quic_version (Integer, such as 0x00000001), :cipher_suite (its IANA
      # name, such as "TLS_AES_128_GCM_SHA256") and :remote_address (the
      # peer on the connection's current path, "203.0.113.5:54321" or
      # "[2001:db8::1]:54321"; an IPv4-mapped address is written as IPv4).
      # :alpn, :quic_version and :cipher_suite are nil until settled, and
      # :quic_version also for a version not in QUIC_VERSIONS; a connection
      # always has a peer. Frozen.
      def info_from(quic_conn)
        {
          alpn: quic_conn.alpn_protocol,
          quic_version: QUIC_VERSIONS[quic_conn.negotiated_version],
          cipher_suite: quic_conn.cipher_suite,
          remote_address: format_address(quic_conn.remote_address)
        }.freeze
      end

      private

      # Addrinfo#ipv6_to_ipv4 drops the port, so it is put back.
      def format_address(address)
        return nil if address.nil?
        return "#{address.ipv6_to_ipv4.ip_address}:#{address.ip_port}" if address.ipv6_v4mapped?

        address.inspect_sockaddr
      end
    end

    # A random String of its own, 32 hex digits (128 bits) from
    # SecureRandom, frozen; not anything that goes over the wire, such as a
    # connection ID. Random rather than counted, so that the key of one
    # connection does not tell those of the others: an application that
    # hands it to its client does not let it guess another's.
    attr_reader :key

    # The latest info the Server read (see .info_from): it reads the
    # connection each time it hands a request to a worker, so a new path
    # shows from the next request on. The same frozen Hash until then, and
    # the last one once the connection has closed.
    attr_reader :info

    # qlog_path is the connection's qlog file, or nil without one. flush is
    # called, with no arguments, to write out the connection's qlog; it
    # returns once that is done. The Server makes these.
    def initialize(qlog_path:, flush:)
      @key = SecureRandom.hex(16).freeze
      @qlog_path = qlog_path
      @flush = flush
      @info = UNKNOWN_INFO
      @closed = false
    end

    # The absolute path of the connection's qlog file; nil without one, and
    # once the connection has closed. A reader takes what it read up to the
    # last "\n" (an empty file, or one without "\n", is empty): records are
    # written whole, but a write may be under way while it reads.
    def qlog_path
      @closed ? nil : @qlog_path
    end

    # Write out the connection's qlog so far, on the thread that drives the
    # connection, and wait for it. Once the qlog has stopped, at the
    # qlog_max_bytes limit or a failed write, there is nothing more to
    # write. Does nothing without a qlog, and once the connection has
    # closed. Returns nil.
    def flush_qlog
      flush = @flush
      flush.call if flush && @qlog_path
      nil
    end

    # Called by the Server, not the application: info becomes #info,
    # frozen.
    def update_info(info)
      @info = info.frozen? ? info : info.dup.freeze
      nil
    end

    # Called by the Server, not the application, once the connection has
    # closed. Lets go of flush, which holds the QUIC connection, so that a
    # handle the application keeps does not keep the connection.
    def mark_closed
      @closed = true
      @flush = nil
      nil
    end

    # Only the key: an error page that shows the env shows no qlog path or
    # address.
    def inspect
      "#<#{self.class} key=#{@key}#{" closed" if @closed}>"
    end
  end
end
