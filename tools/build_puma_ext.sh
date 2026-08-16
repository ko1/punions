#!/bin/sh
# Build puma's C extension (HTTP parser + MiniSSL) for a given ruby.
#
#   tools/build_puma_ext.sh                       # default ruby
#   tools/build_puma_ext.sh /path/to/ruby         # e.g. the M:N build under test
#
# Output lands in build/<abi>/, the shared per-ABI directory both servers add
# to $LOAD_PATH.
#
# The result goes to build/<abi>/puma/puma_http11.so rather than into puma/lib,
# so several rubies can be compared without rebuilding between runs. lib/pumany.rb
# and bench/bench.rb pick the directory matching the running ruby.
set -eu

RUBY=${1:-ruby}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
EXT="$ROOT/puma/ext/puma_http11"

ABI=$("$RUBY" -rrbconfig -e 'print "#{RUBY_ENGINE}-#{RbConfig::CONFIG["ruby_version"]}"')
DEST="$ROOT/build/$ABI/puma"
mkdir -p "$DEST"

cd "$EXT"
[ -f Makefile ] && make clean >/dev/null 2>&1 || true
"$RUBY" extconf.rb
make
cp puma_http11.so "$DEST/"
make clean >/dev/null 2>&1 || true

"$RUBY" -I"$ROOT/build/$ABI" -I"$ROOT/puma/lib" \
  -e 'require "puma"; puts "ok: puma #{Puma::Const::PUMA_VERSION}, ssl=#{Puma::HAS_SSL} -> build/#{ARGV[0]}"' "$ABI"
