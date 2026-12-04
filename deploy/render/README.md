# Running Lila on Render (Free Tier Optimized)

This repository includes a memory-optimized Render deployment setup ([render.yaml](../../render.yaml), [Dockerfile](../../Dockerfile), and `deploy/render/`), tuned to fit within Render's **Free Tier (512 MB RAM)** as well as larger plans.

## Free-Tier Optimizations

- **Nginx (`nginx-light`) + gzip + direct static asset serving** (~4 MB RSS): replaces heavier proxies, compresses responses, and serves `/assets/*` directly from disk with `Cross-Origin-Embedder-Policy: require-corp` so the JVM handles zero static file I/O.
- **Zero-overhead bash process supervisor** (< 2 MB RSS): replaces Python `supervisord`.
- **JVM memory profile (auto-enabled when container RAM <= 700 MB)**:
  - `lila`: `-XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xms64m -Xmx180m -Xss256k -XX:MaxDirectMemorySize=24m -XX:ReservedCodeCacheSize=40m`
  - `lila-ws`: `-XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xms24m -Xmx64m -Xss256k -XX:MaxDirectMemorySize=16m -XX:ReservedCodeCacheSize=24m`
  - Tuned Pekko/ReactiveMongo/Netty thread pools (`parallelism-max = 4`, `netty.threads = 2`) and Kamon metrics disabled.
- **Embedded MongoDB & Redis memory caps**:
  - WiredTiger cache capped at `48M` on 512 MB containers (with pre-seeded puzzles & indexes).
  - Redis capped at `32mb` (`allkeys-lru`, persistence disabled).
- **Lightweight UCI AI engine bridge** (`fishnet_ai.py`): powers **Play against computer** (levels 1–8) instead of running a third JVM (`lila-fishnet`). Uses **Fruit 2.1** (~10 MB RSS) / **Glaurung 2.2** (~38 MB RSS for Chess960) on 512 MB free-tier containers and **Stockfish** on larger plans, plus **Fairy-Stockfish** for variants.

## Deploying to Render

1. Push this repository to GitHub.
2. In the Render Dashboard, choose **New → Blueprint** and select the repository (defaults to `plan: free` in `render.yaml`).
3. Wait for the initial Docker build and service boot (Nginx serves an auto-reloading startup page until `lila` is ready).
4. Open `https://<service>.onrender.com` and start playing:
   - **Play against computer** (`/setup/ai`)
   - **Play with a friend** (`/setup/friend`)
   - **Create lobby game** (`/?any#hook`)
   - **Puzzles** (`/training`)
   - **Sign up** (`/signup` — email confirmation and Turnstile are disabled by default)

## Recommended for Free Tier: External Free MongoDB Atlas (`MONGODB_URI`)

Render Free Tier containers have 512 MB RAM, ephemeral storage, and spin down after 15 minutes of inactivity. Setting `MONGODB_URI` to a **free MongoDB Atlas M0 cluster** is strongly recommended because it:

1. Offloads `mongod` completely from the 512 MB container (saving ~80–120 MB RAM headroom).
2. Preserves user accounts, ratings, and game history across sleep/wake and redeploys.

If you set `MONGODB_URI`, optionally set `SEED_EXTERNAL_DB=true` on the first deploy to apply `bin/mongodb/indexes.js`.

## Environment Variables

| Variable              | Default                         | Description                                                              |
| --------------------- | ------------------------------- | ------------------------------------------------------------------------ |
| `PORT`                | `8080`                          | Port Nginx listens on (Render sets this automatically, e.g. `10000`).    |
| `LILA_DOMAIN`         | `$RENDER_EXTERNAL_HOSTNAME`     | Public hostname used by Lila domain checks and WebSockets.               |
| `LILA_URL`            | `$RENDER_EXTERNAL_URL`          | Public base URL (`https://...`) used for cookies and CSRF origin checks. |
| `LILA_SITE_NAME`      | `Lichess`                       | Display name in page titles.                                             |
| `MONGODB_URI`         | _(embedded MongoDB)_            | Optional external MongoDB connection URI (saves ~80–120 MB RAM).         |
| `REDIS_URI`           | _(embedded Redis)_              | Optional external Redis/Valkey connection URI.                           |
| `ENABLE_STOCKFISH_AI` | `true`                          | Enables local Stockfish/Fairy-Stockfish AI worker.                       |
| `MONGO_CACHE_SIZE`    | _(auto: `48M` on 512MB)_        | Embedded MongoDB WiredTiger cache size.                                  |
| `LILA_JAVA_OPTS`      | _(auto-sized to container RAM)_ | Override JVM options for `lila`.                                         |
| `LILA_WS_JAVA_OPTS`   | _(auto-sized to container RAM)_ | Override JVM options for `lila-ws`.                                      |
| `LILA_RATELIMIT`      | `false`                         | Rate limiting (disabled by default behind Render's shared proxy).        |
