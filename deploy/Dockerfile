# Punicorn playground image, two stages:
#
#   build:  compiler + ruby headers; installs gems, builds puma's parser
#   final:  no toolchain -- the stripped ruby tree and the app, nothing else
#
# The ruby is the custom mnfix build, shipped as the tested binary tree at the
# SAME path it was built with (a ruby install bakes its prefix into rbconfig).
# Its only runtime links are libz/libgmp/libcrypt, all present in the base
# image, so the final stage needs no apt at all.
FROM ubuntu:24.04 AS build

# Without a UTF-8 locale, ruby's default external encoding is US-ASCII and the
# rackup files (which contain Japanese) fail to load.
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential ca-certificates && \
    rm -rf /var/lib/apt/lists/*

COPY ruby/ /home/ko1/ruby/install/mnfixrel/
ENV PATH=/home/ko1/ruby/install/mnfixrel/bin:$PATH

# rack: the real Rack::Builder (the vendored fallback breaks frozen string
# literals). ractor-tvar: the shutdown flag.
RUN gem install --no-document rack ractor-tvar

COPY app/ /app/
# MiniSSL is not built: Caddy terminates TLS in front.
RUN PUMA_DISABLE_SSL=1 /app/tools/build_puma_ext.sh /home/ko1/ruby/install/mnfixrel/bin/ruby
# WebSocket unmasking is 61% of the per-message path in pure Ruby; this makes
# it ~1%. Optional at runtime, but there is a compiler in this stage anyway.
RUN /app/tools/build_ws_mask.sh /home/ko1/ruby/install/mnfixrel/bin/ruby

# Slim the tree now that nothing else will be compiled: headers, gem source
# caches, and debug symbols go; the binary itself is ~2/3 symbols.
RUN cd /home/ko1/ruby/install/mnfixrel && \
    rm -rf include share/ri share/doc lib/pkgconfig lib/ruby/gems/*/cache && \
    strip bin/ruby && \
    find lib -name '*.so' -exec strip --strip-unneeded {} +

FROM ubuntu:24.04
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    PATH=/home/ko1/ruby/install/mnfixrel/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
COPY --from=build /home/ko1/ruby/install/mnfixrel /home/ko1/ruby/install/mnfixrel
COPY --from=build /app /app

WORKDIR /app
# MiniDB snapshots live here; mount a volume to keep them across releases.
VOLUME /app/examples/ws/data

EXPOSE 9292
STOPSIGNAL SIGTERM
CMD ["ruby", "punicorn/bin/punicorn", "--cable", "-c", "2000", "-p", "9292", "examples/ws/demos.ru"]
