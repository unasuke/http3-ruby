# http3-ruby

[![CI](https://github.com/unasuke/http3-ruby/actions/workflows/main.yml/badge.svg?branch=main)](https://github.com/unasuke/http3-ruby/actions/workflows/main.yml)
[![interop](https://github.com/unasuke/http3-ruby/actions/workflows/interop.yml/badge.svg?branch=main)](https://github.com/unasuke/http3-ruby/actions/workflows/interop.yml)

`http3` serves Rack 3 applications over HTTP/3. It runs QUIC through the
[quic gem](https://github.com/unasuke/quic-ruby) and HTTP/3 through
[nghttp3](https://github.com/ngtcp2/nghttp3), which it builds from source and
links in statically. The nghttp3 bindings are also there to use directly, as
`HTTP3::Nghttp3`.

It is not suited for production yet:

- The application runs on `threads:` worker threads. A worker stays with a
  request until its response body has been generated, so an `each` or
  streaming body keeps the thread for as long as it goes on: no more than
  `threads:` long-lived responses, such as server-sent events, are sent at
  once. A response whose client stops reading is aborted after
  `response_timeout:`, and the write its body waits in, or its next one,
  raises `HTTP3::StreamClosed`, which ends the body and frees the thread;
  one that its client keeps reading, however slowly, keeps the thread. Once
  every worker is taken, other requests wait, and get 503 after
  `request_timeout:`.
- The workers share Ruby's GVL with the thread that drives every connection,
  so an application busy on the CPU delays packet handling. Ruby 3.4 and
  later can shorten that with `RUBY_THREAD_TIMESLICE`.
- A request whose client goes away is not interrupted: the application runs
  to its end.
- CI runs it on Ruby 3.4, 4.0 and 4.1. It is checked against curl and the
  clients of quic-interop-runner, over links with no loss or delay, and has
  not been run under load or over lossy networks.

## Installation

Linux only, tested on Ruby 3.4, 4.0 and 4.1. Like the quic gem, installing
builds C code, so it needs a C compiler, pkg-config and the OpenSSL
development package (`build-essential pkg-config libssl-dev` on Debian and
Ubuntu).

With OpenSSL 3.5 or later, both when the quic gem is built and when it runs,
the server also accepts the post-quantum key exchange X25519MLKEM768. There
is nothing to set. A client that offers it but sends a key share only for
another key exchange is asked for one with a HelloRetryRequest, which costs a
round trip.

```bash
bundle add http3
```

or, without Bundler:

```bash
gem install http3
```

## Usage

There is no `rackup` handler or command; start the server from a script:

```ruby
# server.rb
require "http3"
require "rack"

app = Rack::Builder.parse_file("config.ru")

HTTP3::Server.new(
  app: app,
  bind: "192.0.2.1:443",
  certificate_path: "/etc/tls/fullchain.pem",
  private_key_path: "/etc/tls/privkey.pem"
).run
```

`bind` is one address, `"host:port"` or `"[2001:db8::1]:443"`. It has to name
the address to serve: `0.0.0.0` and `[::]` are refused. The certificate file
is a PEM chain, leaf first, and the key a PEM key without passphrase.

Other options, with their defaults:

| Option | Default | |
| --- | --- | --- |
| `max_connections:` | `1024` | Connections at once; more are refused with CONNECTION_REFUSED |
| `threads:` | `3` | Worker threads that call the application |
| `max_request_body:` | `1_048_576` | Bytes of request body; more gets 413 |
| `max_field_section_size:` | `65_536` | Bytes of request headers (RFC 9114 §4.2.2); a request with more gets no response, its stream reset with H3_EXCESSIVE_LOAD |
| `max_connection_request_buffer:` | `4_194_304` | Bytes of memory a connection's requests may hold until the application is done with them (headers counted as RFC 9114 §4.2.2 does, and bodies up to `request_body_buffer_size:`); more gets 503 |
| `max_total_request_buffer:` | `67_108_864` | The same over all connections; more gets 503 |
| `request_body_buffer_size:` | `65_536` | Bytes of a request body kept in memory; a longer body goes to a temporary file, all of it |
| `max_connection_request_spool:` | `16_777_216` | Bytes of request bodies a connection may hold in temporary files; more gets 503 |
| `max_total_request_spool:` | `1_073_741_824` | The same over all connections |
| `max_connection_request_spool_files:` | `16` | Request bodies a connection may hold in temporary files at once; more gets 503 |
| `max_total_request_spool_files:` | `256` | The same over all connections |
| `send_buffer_size:` | `65_536` | Bytes of a response body queued but unsent per stream |
| `max_connection_send_buffer:` | `1_048_576` | Bytes of array, `each` and streaming response bodies a connection may have queued but unsent; more waits |
| `max_total_send_buffer:` | `67_108_864` | The same over all connections |
| `request_timeout:` | `30` | Seconds a request may take to come in full, counted from its headers (later gets 408), and then to wait for a worker (later gets 503). `nil` for no limit |
| `response_timeout:` | `10` | Seconds a response may stall, waiting on its client with nothing it sent acknowledged, before its stream is aborted (H3_REQUEST_CANCELLED). Not a limit on the whole response, which goes on for as long as its client keeps reading. Less than `request_timeout:`; `nil` for no limit |
| `refusal_log_interval:` | `60` | Seconds between the `requests_refused` and `responses_timed_out` log lines, which count the requests answered without the application (400, 408, 413, 501, 503) and the responses aborted after `response_timeout:` |
| `shutdown_timeout:` | `30` | Seconds a graceful stop waits for the requests under way |
| `qlog_dir:` | `nil` | Directory for one qlog file per connection |
| `qlog_max_bytes:` | That of `settings:` (64 MiB) | Bytes of one qlog file; past it, the connection goes on without qlog. `nil` for no limit |
| `transport_params:` | `QUIC::TransportParams.default` | QUIC transport parameters |
| `settings:` | `QUIC::Settings.default` | QUIC settings (the ALPN is always `h3`) |
| `logger:` | `Logger.new($stderr)` | Where failures are logged |

A request body over `request_body_buffer_size:` is written to an unnamed
file in `Dir.tmpdir` (`TMPDIR`, or `/tmp`), on the thread that drives every
connection. Where `/tmp` is a tmpfs, as on Debian 13 and Fedora, that file
is in memory; set `TMPDIR` to a directory on disk. A body still has to
arrive within `request_timeout:`, so raise it together with
`max_request_body:`.

Unlike `request_timeout:`, `response_timeout:` does not bound how long a
response takes: server-sent events or a large download go on for as long
as the client keeps reading them. It bounds how long a response may stall.
It counts, for each response, from the last time its client acknowledged
some of it or widened its flow control window, while some of it waits to
be sent; a response with nothing to send, such as server-sent events
between events, never times out. A QUIC client widens its window in steps,
so one that reads slowly, such as a video player, or pauses may have its
response aborted, and browsers then ask for the rest with a Range request;
for such clients, raise `response_timeout:`, and `request_timeout:` above
it. While another response on the same connection is being read, those
waiting their turn behind it do not time out.

`max_connection_request_buffer:` has to be at least `max_field_section_size:`
plus `max_request_body:`, or `request_body_buffer_size:` if that is smaller;
`max_total_request_buffer:` at least `max_connection_request_buffer:`; when
a body may go to a file, `max_connection_request_spool:` at least
`max_request_body:`; `max_total_request_spool:` at least
`max_connection_request_spool:`; and `max_total_request_spool_files:` at
least `max_connection_request_spool_files:`. That way a request within the
limits never gets 503 from an idle server; otherwise `HTTP3::Server.new`
raises `ArgumentError`. It does too unless `response_timeout:` is less than
`request_timeout:` (when neither is `nil`), so that the workers clients
that stop reading keep are freed before the requests waiting for them get
503. When a body may go to a file, `HTTP3::Server.new` also makes one in
`Dir.tmpdir`, and raises what that raises.

A request gets 413 or 503 as soon as it passes a limit, without waiting for
the rest of it, and the server reads no more of it (STOP_SENDING with
H3_NO_ERROR). The 503 has neither headers nor body. One whose headers or
trailers are over `max_field_section_size:` gets no response: nghttp3 resets
its stream with H3_EXCESSIVE_LOAD, and the connection goes on. These are not
logged.

A request whose client asks for no more of its response (STOP_SENDING)
before a worker takes it never reaches the application, and the server
reads no more of it.

A request gets 400, without the application seeing it, when its scheme is
not `http` or `https`, its path has a fragment, its authority is not `host`
or `host:port`, or its `:authority` and `host` field differ. `CONNECT` gets
501: the server opens no tunnels.

Response bodies may be files (`to_path`, sent 16 KiB at a time as the
connection takes them), arrays, anything with `each`, or streaming bodies
(`call`). A streaming body is called with a stream whose `read` reads the
request body, received in full; the body ends when `call` returns, so
writing to the stream from another thread afterwards is not supported. Its
stream is aborted (H3_INTERNAL_ERROR) once what it writes goes past
`content-length` or ends short of it, and `write` raises
`HTTP3::StreamClosed` (an `IOError`) once the client has reset the stream
or asked for no more of it (STOP_SENDING), or the response has been aborted
after `response_timeout:`.
These get 500: a status outside 200..599; response headers whose names are not lowercase tokens or whose
values contain NUL, CR or LF; a `content-length` given more than once, not a
number, or not the length of a file or array body; and an array body with a
chunk that is not a String. A body read with `each` is counted as it is
sent, and its stream is aborted (H3_INTERNAL_ERROR) once it goes past
`content-length` or ends short of it. The `content-length` of a 204 is
dropped.

### Signals

- `SIGTERM` or `SIGINT` stops gracefully: every client gets GOAWAY, new
  connections are refused, and the server waits up to `shutdown_timeout`
  seconds for the requests under way before closing every connection. A
  second signal stops the wait.
- `SIGHUP` reads the certificate and key again; new connections use them,
  existing ones keep theirs. If they cannot be loaded, the server keeps the
  old ones and logs `tls_reload_failed`.

### Logging and qlog

Only failures are logged, one line each: the event, then `key=value` pairs.
Query strings and header values never appear. There is no access log; add
`Rack::CommonLogger` to your `config.ru` for one:

```ruby
use Rack::CommonLogger
run MyApp
```

`qlog_dir:` writes `<qlog_dir>/<connection ID>.sqlog` for every connection,
for tools such as [qvis](https://qvis.quictools.info/).

`qlog_max_bytes:` caps each file, at 64 MiB unless given here or in
`settings:`; `nil` is no limit. The record that would take a file past it is
dropped with every one after it, so the file ends with the last whole
record, and the connection goes on without qlog. Anything but `nil` or an
Integer from 1 to 2**63 - 1 makes `run`, not `HTTP3::Server.new`, raise
`ArgumentError`.

### Rack env

`env["http3.connection"]` is the request's connection, an
`HTTP3::Connection`, the same object for every request of a connection:

| Method | Returns |
| --- | --- |
| `key` | A random String of its own, 32 hex digits; nothing that goes over the wire |
| `flush_qlog` | `nil`, once the connection's qlog so far is in its file, or what there is of it if the qlog has stopped (at the `qlog_max_bytes` limit, or a failed write); does nothing without a qlog, or once the connection has closed |
| `qlog_path` | The absolute path of the connection's qlog file; `nil` without `qlog_dir:`, and once the connection has closed |
| `info` | `{alpn:, quic_version:, cipher_suite:, remote_address:}`, such as `{alpn: "h3", quic_version: 1, cipher_suite: "TLS_AES_128_GCM_SHA256", remote_address: "203.0.113.5:54321"}`, read anew each time a request of the connection is handed to the application, so that requests under way at once all see the latest, and kept as it last was once the connection has closed; `remote_address` is the client's address on the connection's current path, which a client that moves changes |

The qlog is written in whole records, but buffered, and the connection
writes on while the application reads, so flush it first and keep what was
read up to the last `"\n"`:

```ruby
connection = env["http3.connection"]
connection.flush_qlog
if (path = connection.qlog_path)
  qlog = File.binread(path)
  qlog = qlog[0, (qlog.rindex("\n") || -1) + 1] # whole records only
end
```

Read it with `File.read` or the like, not `mmap`: a failed write can make the
file shorter.

### Browsers

Browsers find HTTP/3 through an `Alt-Svc` header on an HTTP/1.1 or HTTP/2
response from the same host, so a TCP server there has to send

```
alt-svc: h3=":443"
```

That is configured in that server (nginx, Puma, ...), not in this gem.

### HTTP3::Nghttp3

The bindings keep nghttp3's rules for its callers, so that a wrong call
raises instead of crashing the process or reaching freed memory:

- A callback (a `Callbacks` block or a body block) runs while nghttp3 is in
  the middle of a call. Inside the callbacks of `read_stream`, it may call
  `submit_*`, `resume_stream`, `block_stream`, `unblock_stream`,
  `submit_shutdown_notice`, `shutdown`, `set_max_client_streams_bidi` and
  `stream_writable?` on the same connection. `close`, `read_stream`,
  `writev_stream` and the rest raise `InvalidStateError` there, and inside
  any other callback every call into nghttp3 does.
- Once nghttp3 reports a connection error, only `#close` can be called; the
  rest raise `InvalidStateError`.
- `NV_FLAG_NO_COPY_NAME` and `NV_FLAG_NO_COPY_VALUE` are ignored: names and
  values are always copied.
- Stream ids are checked for their range and kind, and calls for the role
  and state of the connection, raising `ArgumentError` and
  `InvalidStateError` instead of tripping nghttp3's assertions.
- A `QPACK::Decoder` decodes at most `MAX_STREAMS` (2000) streams at once.

The signatures in `sig/` describe each method.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then,
run `bundle exec rake` to build the extension, run the tests and lint. You can
also run `bin/console` for an interactive prompt.

`test/interop/` holds the checks against other HTTP/3 implementations (curl,
h3i, quic-interop-runner, browsers); see its README.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/unasuke/http3-ruby. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [code of conduct](https://github.com/unasuke/http3-ruby/blob/main/CODE_OF_CONDUCT.md).

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT). The licenses of the nghttp3 code built into it are in `LICENSE-DEPENDENCIES.txt`.

## Code of Conduct

Everyone interacting in the http3-ruby project's codebases, issue trackers, chat rooms and mailing lists is expected to follow the [code of conduct](https://github.com/unasuke/http3-ruby/blob/main/CODE_OF_CONDUCT.md).
