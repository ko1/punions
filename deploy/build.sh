#!/bin/sh
# Stage the build context (the ruby tree and the repo) and build the image.
# Run from deploy/.
set -eu
cd "$(dirname "$0")"

rm -rf context
mkdir -p context/app
# libruby-static.a (129MB) is link-time only; extensions on Linux resolve
# libruby symbols at load, so the builder never needs it either.
rsync -a --exclude libruby-static.a /home/ko1/ruby/install/mnfixrel/ context/ruby/
# The repo, minus what the image has no use for: git metadata, the per-ABI
# build output (the image builds its own), and saved MiniDB snapshots.
rsync -a --exclude '.git*' --exclude 'build/' --exclude 'examples/ws/data/' \
      --exclude 'deploy/context/' ../ context/app/
cp Dockerfile context/

docker build -t punicorn-playground context
echo "built: punicorn-playground"
