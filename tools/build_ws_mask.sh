#!/bin/sh
# Build the WebSocket unmask extension, mirroring tools/build_puma_ext.sh.
#
#   tools/build_ws_mask.sh                # default ruby
#   tools/build_ws_mask.sh /path/to/ruby
#
# Output goes to build/<abi>/ws_mask.so, the same per-ABI directory as puma's
# parser, so both servers find it through the $LOAD_PATH entry they already add.
#
# Optional: without it the WebSocket layer falls back to pure Ruby, which is
# functionally identical and about 58x slower on a typical Cable message.
set -eu

RUBY=${1:-ruby}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
EXT="$ROOT/ws-mask"

ABI=$("$RUBY" -rrbconfig -e 'print "#{RUBY_ENGINE}-#{RbConfig::CONFIG["ruby_version"]}"')
DEST="$ROOT/build/$ABI"
mkdir -p "$DEST"

cd "$EXT"
[ -f Makefile ] && make clean >/dev/null 2>&1 || true
"$RUBY" extconf.rb >/dev/null
make
cp ws_mask.so "$DEST/"
make clean >/dev/null 2>&1 || true

"$RUBY" -I"$DEST" -e 'require "ws_mask"
  k = [1, 2, 3, 4].pack("C*")
  s = "hello world".b
  m = s.bytes.each_with_index.map { |b, i| b ^ k.getbyte(i & 3) }.pack("C*")
  raise "broken" unless WSMask.unmask(m, k) == s
  puts "ok: ws_mask -> build/#{ARGV[0]}"' "$ABI"
