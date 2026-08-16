# Deploying the playground

For a conference in Europe: a Hetzner Cloud box (Falkenstein/Nuremberg — <30 ms
from anywhere in Europe) or any EU-region VM with Docker. The audience connects
over their own cellular if the venue Wi-Fi is hostile, which venue Wi-Fi is.

## What this kit is

The server runs a **custom ruby** (the mnfix 4.1.0dev build), so no PaaS stock
Ruby will do. The image ships the tested binary tree at its baked-in prefix,
installs `rack` + `ractor-tvar`, builds puma's parser extension, and runs
`demos.ru`. Caddy in front terminates TLS — `wss://` is non-negotiable for a
public demo (HTTPS-first browsers, mixed networks), and every demo page already
picks ws/wss by page protocol.

## Steps

```sh
# on the dev box (this machine): build and export the image
cd punicorn/deploy
./build.sh
docker save punicorn-playground | zstd > punicorn-playground.tar.zst

# on the server (Ubuntu 24.04 + docker):
zstdcat punicorn-playground.tar.zst | docker load
# copy compose.yaml + Caddyfile over, then:
CADDY_DOMAIN=demo.example.eu docker compose up -d
```

Point the domain's A record at the box before `up`; Caddy fetches the
certificate on first request. That's the whole deployment.

Local smoke test without TLS:

```sh
docker run --rm -p 127.0.0.1:9393:9292 punicorn-playground
curl http://127.0.0.1:9393/
```

## Operational notes

- `-c 2000` caps concurrent connections (kernel backlog holds the rest); raise
  it if the conference is bigger than expected. Hundreds of connections are far
  below anything measured to be a problem.
- `stop_grace_period: 20s` exceeds the server's `shutdown_timeout` (15 s), so a
  `docker compose down` drains connections gracefully and MiniDB flushes its
  snapshot (polls, arena all-time records, the fireworks counter survive).
- MiniDB data lives in the `playground-data` volume, not the image.
- The fractal demo is the only CPU-hungry one, and deliberately: cores used ≈
  people zooming at once. Pick 8 dedicated vCPUs if you want that show
  (Hetzner CCX33-class); everything else runs on 2.
- Latency check from the venue: `/arena` is the most latency-sensitive demo
  (20 Hz input loop). Under ~50 ms it feels tight; the rest are fine at 100+.
- Testing from Japan against an EU box will make arena feel floaty (~250 ms).
  That is geography, not a bug.
