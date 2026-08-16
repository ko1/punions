#!/bin/sh
# Build every native extension for one ruby, into build/<abi>/.
#
#   tools/build_exts.sh                # default ruby
#   tools/build_exts.sh /path/to/ruby
#
# Both are optional in different senses: without puma's parser nothing runs at
# all, while without ws_mask the WebSocket layer falls back to a pure-Ruby
# unmask (correct, ~58x slower on a typical Cable message).
set -eu
RUBY=${1:-ruby}
DIR=$(cd "$(dirname "$0")" && pwd)
"$DIR/build_puma_ext.sh" "$RUBY"
"$DIR/build_ws_mask.sh" "$RUBY"
