#!/usr/bin/env bash
set -euo pipefail

export PORT="${PORT:-8080}"

if [[ -z "${LILA_DOMAIN:-}" ]]; then
  if [[ -n "${RENDER_EXTERNAL_HOSTNAME:-}" ]]; then
    export LILA_DOMAIN="$RENDER_EXTERNAL_HOSTNAME"
  else
    export LILA_DOMAIN="localhost:$PORT"
  fi
fi

if [[ -z "${LILA_URL:-}" ]]; then
  if [[ -n "${RENDER_EXTERNAL_URL:-}" ]]; then
    export LILA_URL="$RENDER_EXTERNAL_URL"
  elif [[ -n "${RENDER_EXTERNAL_HOSTNAME:-}" ]]; then
    export LILA_URL="https://$LILA_DOMAIN"
  else
    export LILA_URL="http://$LILA_DOMAIN"
  fi
fi

export LILA_SITE_NAME="${LILA_SITE_NAME:-Lichess}"
export ENABLE_STOCKFISH_AI="${ENABLE_STOCKFISH_AI:-true}"
export MONGO_DBPATH="${MONGO_DBPATH:-/data/db}"

if [[ -z "${MONGODB_URI:-}" ]]; then
  export USE_LOCAL_MONGO="true"
  mkdir -p "$MONGO_DBPATH"
  if [[ ! -f "$MONGO_DBPATH/WiredTiger.wt" && -d /opt/seeded-db ]]; then
    echo "[entrypoint] Seeding MongoDB data directory at $MONGO_DBPATH..."
    cp -a /opt/seeded-db/. "$MONGO_DBPATH/"
  fi
  export MONGODB_URI="mongodb://127.0.0.1:27017/lichess?appName=lila"
else
  export USE_LOCAL_MONGO="false"
fi

if [[ -z "${REDIS_URI:-}" ]]; then
  export USE_LOCAL_REDIS="true"
  export REDIS_URI="redis://127.0.0.1:6379"
else
  export USE_LOCAL_REDIS="false"
fi

detect_mem_mb() {
  local raw=""
  if [[ -r /sys/fs/cgroup/memory.max ]]; then
    raw=$(cat /sys/fs/cgroup/memory.max)
  elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
    raw=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi
  if [[ "$raw" =~ ^[0-9]+$ ]] && (( raw < 1000000000000 )); then
    echo $(( raw / 1024 / 1024 ))
  else
    awk '/MemTotal:/ { printf "%d\n", $2 / 1024 }' /proc/meminfo
  fi
}

MEM_MB=$(detect_mem_mb)
export MALLOC_ARENA_MAX=2

if [[ -z "${MONGO_CACHE_SIZE:-}" ]]; then
  if (( MEM_MB <= 700 )); then
    export MONGO_CACHE_SIZE="32M"
  elif (( MEM_MB <= 1500 )); then
    export MONGO_CACHE_SIZE="128M"
  else
    export MONGO_CACHE_SIZE="256M"
  fi
fi

if (( MEM_MB <= 700 )); then
  export LOW_MEM_AI="${LOW_MEM_AI:-true}"
else
  export LOW_MEM_AI="${LOW_MEM_AI:-false}"
fi

if [[ -z "${LILA_JAVA_OPTS:-}" ]]; then
  if (( MEM_MB >= 3500 )); then
    export LILA_JAVA_OPTS="-Xms512m -Xmx2048m -Xss512k"
  elif (( MEM_MB >= 1500 )); then
    export LILA_JAVA_OPTS="-XX:+UseSerialGC -Xms256m -Xmx1024m -Xss256k"
  else
    # 512 MB free-tier single-JVM profile (lila + lila-ws combined)
    if [[ "$USE_LOCAL_MONGO" == "true" ]]; then
      export LILA_JAVA_OPTS="-XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xms48m -Xmx128m -Xss224k -XX:MinHeapFreeRatio=5 -XX:MaxHeapFreeRatio=15 -XX:MaxDirectMemorySize=16m -XX:ReservedCodeCacheSize=32m -XX:CompressedClassSpaceSize=32m -Dio.netty.allocator.maxOrder=3 -Dio.netty.allocator.numHeapArenas=1 -Dio.netty.allocator.numDirectArenas=1"
    else
      export LILA_JAVA_OPTS="-XX:+UseSerialGC -XX:TieredStopAtLevel=1 -Xms48m -Xmx144m -Xss224k -XX:MinHeapFreeRatio=5 -XX:MaxHeapFreeRatio=15 -XX:MaxDirectMemorySize=20m -XX:ReservedCodeCacheSize=36m -XX:CompressedClassSpaceSize=32m -Dio.netty.allocator.maxOrder=3 -Dio.netty.allocator.numHeapArenas=1 -Dio.netty.allocator.numDirectArenas=1"
    fi
  fi
fi

# Render Nginx config with runtime PORT / LILA_DOMAIN / LILA_URL
python3 - <<'PY'
import os
from pathlib import Path

tpl = Path("/opt/render/nginx.conf.template").read_text()
rendered = (
    tpl.replace("__PORT__", os.environ["PORT"])
       .replace("__LILA_DOMAIN__", os.environ["LILA_DOMAIN"])
       .replace("__LILA_URL__", os.environ["LILA_URL"])
)
Path("/tmp/nginx.conf").write_text(rendered)
PY

cat > /tmp/mongod.conf <<EOF
net:
  bindIp: 127.0.0.1
  port: 27017
storage:
  dbPath: ${MONGO_DBPATH}
  wiredTiger:
    engineConfig:
      configString: cache_size=${MONGO_CACHE_SIZE}
systemLog:
  quiet: true
EOF

wait_deps() {
  python3 - <<'PY'
import os, socket, time, urllib.parse

def wait_tcp(uri, default_port):
    u = urllib.parse.urlparse(uri)
    host = u.hostname or "127.0.0.1"
    port = u.port or default_port
    for _ in range(120):
        try:
            with socket.create_connection((host, port), timeout=1):
                return
        except OSError:
            time.sleep(0.5)

if os.environ.get("USE_LOCAL_MONGO") == "true":
    wait_tcp("mongodb://127.0.0.1:27017", 27017)
if os.environ.get("USE_LOCAL_REDIS") == "true":
    wait_tcp("redis://127.0.0.1:6379", 6379)
PY
  if [[ "${USE_LOCAL_MONGO:-false}" == "true" ]]; then
    until mongosh --quiet --eval "db.runCommand({ ping: 1 }).ok" "mongodb://127.0.0.1:27017/lichess" >/dev/null 2>&1; do
      sleep 0.5
    done
  fi
}

start_lila_combined() {
  wait_deps
  if [[ "${SEED_EXTERNAL_DB:-false}" == "true" ]]; then
    echo "[lila] Ensuring MongoDB indexes on external database..."
    mongosh --quiet "$MONGODB_URI" /lila/bin/mongodb/indexes.js || true
  fi
  export JAVA_OPTS="$LILA_JAVA_OPTS"
  /lila/target/universal/stage/bin/lila \
    -main lila.render.LilaCombined \
    -Dconfig.file=/lila/target/universal/stage/conf/render.conf \
    -Dlogger.file=/opt/render/logback.xml \
    -Dlogback.configurationFile=/opt/render/logback.xml \
    -Dreactivemongo.api.bson.document.strict=false
}

PIDS=()
STOPPING=0

shutdown_all() {
  STOPPING=1
  for pid in "${PIDS[@]:-}"; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  wait || true
  exit 0
}
trap shutdown_all SIGTERM SIGINT

supervise() {
  local name="$1"
  shift
  (
    while [[ "$STOPPING" -eq 0 ]]; do
      "$@" || true
      [[ "$STOPPING" -eq 0 ]] || break
      echo "[supervisor] $name exited; restarting in 2s..." >&2
      sleep 2
    done
  ) &
  PIDS+=($!)
}

echo "[entrypoint] Starting Lila (single-JVM) on port=$PORT domain=$LILA_DOMAIN url=$LILA_URL mem=${MEM_MB}MB (local_mongo=$USE_LOCAL_MONGO cache=$MONGO_CACHE_SIZE local_redis=$USE_LOCAL_REDIS ai=$ENABLE_STOCKFISH_AI)"

supervise nginx nginx -c /tmp/nginx.conf -g "daemon off;"

if [[ "$USE_LOCAL_REDIS" == "true" ]]; then
  supervise redis redis-server --bind 127.0.0.1 --port 6379 --save "" --appendonly no --maxmemory 24mb --maxmemory-policy allkeys-lru
fi

if [[ "$USE_LOCAL_MONGO" == "true" ]]; then
  supervise mongo mongod --config /tmp/mongod.conf
fi

if [[ "$ENABLE_STOCKFISH_AI" == "true" ]]; then
  supervise fishnet-ai python3 /opt/render/fishnet_ai.py
fi

supervise lila start_lila_combined

wait
