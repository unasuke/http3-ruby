# frozen_string_literal: true

require "mkmf"
require "mini_portile2"

# nghttp3 is downloaded and built at install time and linked statically, so
# installing needs no system package and always gets this version.
# The const getters such as nghttp3_conn_is_stream_writable2 need 1.16.0 or
# later. nghttp3 depends on nothing but libc, so its version does not have
# to follow the quic gem's ngtcp2.
NGHTTP3_VERSION = "1.19.0"
NGHTTP3_SHA256 = "0dc9a55d38ca04c282524bfecdc5e31d393a4bb430200263dd06a87801a150af"

# mini_portile2 downloads and installs into ports/ at the root of the
# package, as sqlite3-ruby and the quic gem do, rather than under the build
# directory: there it would be in tmp/, which rake clobber removes, and CI
# could not keep it. nghttp3 already installed there is not built again
# (cook always would), so a change to how it is built needs a new version
# or ports/ removed.
PORTS_DIR = File.expand_path(File.join(__dir__, "..", "..", "ports"))

nghttp3 = MiniPortile.new("nghttp3", NGHTTP3_VERSION)
nghttp3.target = PORTS_DIR
nghttp3.files = [{
  url: "https://github.com/ngtcp2/nghttp3/releases/download/v#{NGHTTP3_VERSION}/nghttp3-#{NGHTTP3_VERSION}.tar.gz",
  sha256: NGHTTP3_SHA256
}]
# The release tarball ships configure, so no autotools are needed.
nghttp3.configure_options = [
  "--enable-lib-only",
  "--disable-shared",
  "--with-pic"
]
nghttp3.cook unless File.exist?(nghttp3.path)

nghttp3.mkmf_config(static: "nghttp3")
# Without it, nghttp3.h declares the functions for a shared library.
append_cflags("-DNGHTTP3_STATICLIB")

abort "nghttp3/nghttp3.h not found" unless have_header("nghttp3/nghttp3.h")
abort "libnghttp3 not linkable" unless have_func("nghttp3_version", "nghttp3/nghttp3.h")

# The bytes for nghttp3's rand callback: getrandom(2) where there is one
# (Linux, FreeBSD), else arc4random_buf(3) (OpenBSD, macOS). The choice goes
# in a macro of its own: ruby/config.h may already define HAVE_GETRANDOM and
# HAVE_ARC4RANDOM_BUF, from what Ruby's own build found.
if have_func("getrandom", "sys/random.h")
  append_cppflags("-DHTTP3_RAND_GETRANDOM")
elsif !have_func("arc4random_buf", "stdlib.h")
  abort "neither getrandom nor arc4random_buf found"
end

# The quic gem's C function table, through which HTTP3::Session drives a
# QUIC connection. The header ships in the quic gem; the table itself is
# looked up at load time with rb_ext_resolve_symbol (Ruby 3.3 or later).
require "quic/ext_include"
append_cppflags("-I#{QUIC::EXT_INCLUDE_DIR}")
abort "quic/ext.h not found (the quic gem 0.0.10 or later provides it)" unless have_header("quic/ext.h")
abort "quic/ext.h lacks recv_stop_sending (the quic gem 0.0.10 or later provides it)" unless
  have_struct_member("quic_ext_stream_handler", "recv_stop_sending", "quic/ext.h")
abort "rb_ext_resolve_symbol not found (Ruby 3.3 or later is required)" unless
  have_func("rb_ext_resolve_symbol", "ruby.h")

# Makes all symbols private by default to avoid unintended conflict
# with other gems. To explicitly export symbols you can use RUBY_FUNC_EXPORTED
# selectively, or entirely remove this flag.
append_cflags("-fvisibility=hidden")
append_ldflags("-Wl,--exclude-libs,ALL") # Unexport symbols from the static nghttp3

create_makefile("http3/http3")
