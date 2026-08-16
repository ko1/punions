#!/bin/sh
# Stage the build context (the ruby tree and both checkouts) and build the
# image. Run from deploy/.
set -eu
cd "$(dirname "$0")"

rm -rf context
mkdir -p context/pumany context/punicorn
# libruby-static.a (129MB) is link-time only; extensions on Linux resolve
# libruby symbols at load, so the builder never needs it either.
rsync -a --exclude libruby-static.a /home/ko1/ruby/install/mnfixrel/ context/ruby/
cp -a ../../pumany/puma ../../pumany/tools context/pumany/
for d in bin lib examples test README.md; do
  cp -a "../$d" context/punicorn/
done
rm -rf context/punicorn/examples/data   # snapshots stay out of the image
cp Dockerfile context/

docker build -t punicorn-playground context
echo "built: punicorn-playground"
