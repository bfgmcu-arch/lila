# syntax=docker/dockerfile:1

################################################################################
# 1. Frontend assets build (Node 24 + pnpm 12)
################################################################################
FROM node:24-trixie-slim AS ui-builder

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && npm install -g pnpm@12.9.0

WORKDIR /lila
ENV CI=1
ENV NODE_OPTIONS="--max-old-space-size=1024"

COPY package.json pnpm-lock.yaml pnpm-workspace.yaml .node-version ./
COPY bin/package.json ./bin/
COPY ui ./ui
COPY public ./public
COPY translation ./translation

ARG RENDER_GIT_COMMIT=render
RUN pnpm install --frozen-lockfile

RUN ([ -d .git ] || (git init -q && git config user.email build@local && git config user.name build && git add .node-version && git commit -qm "${RENDER_GIT_COMMIT}")) \
    && ./ui/build -p

################################################################################
# 2. Shared JDK 21 + sbt builder base
################################################################################
FROM eclipse-temurin:21-jdk-jammy AS sbt-base

ARG SBT_VERSION=2.1.2
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl git ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL "https://github.com/sbt/sbt/releases/download/v${SBT_VERSION}/sbt-${SBT_VERSION}.tgz" \
       | tar -xz -C /usr/local \
    && ln -s /usr/local/sbt/bin/sbt /usr/local/bin/sbt

################################################################################
# 3. WebSocket server (lila-ws) build
################################################################################
FROM sbt-base AS ws-builder

RUN git clone --depth 1 https://github.com/lichess-org/lila-ws.git /lila-ws
WORKDIR /lila-ws

RUN printf '%s\n' \
      '-J-Xms128m' \
      '-J-Xmx768m' \
      '-J-Xss2m' \
      '-J-XX:+UseSerialGC' \
      '-J-XX:ActiveProcessorCount=2' \
      '-Dsbt.banner=false' > .sbtopts \
    && sbt 'set ThisBuild / semanticdbEnabled := false; stage'

################################################################################
# 4. Pre-seeded MongoDB snapshot (puzzles, sample games, indexes)
################################################################################
FROM mongo:7-jammy AS db-seeder

RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && git clone --depth 1 https://github.com/lichess-org/lila-db-seed.git /lila-db-seed

COPY bin/mongodb/indexes.js /tmp/indexes.js

RUN mkdir -p /seeded /var/log/mongodb \
    && mongod --fork --logpath /var/log/mongodb/seed.log --dbpath /seeded --wiredTigerCacheSizeGB 0.25 \
    && mongorestore --quiet --db lichess /lila-db-seed/dump/lichess \
    && mongosh --quiet lichess /tmp/indexes.js \
    && mongod --shutdown --dbpath /seeded \
    && rm -rf /lila-db-seed /tmp/indexes.js /var/log/mongodb/seed.log

################################################################################
# 5. Main lila Scala server build
################################################################################
FROM sbt-base AS lila-builder

ARG RENDER_GIT_COMMIT=render
WORKDIR /lila

COPY build.sbt .sbtopts.default lila.sh ./
COPY project ./project

RUN printf '%s\n' \
       '-J-Xms256m' \
       '-J-Xmx1024m' \
       '-J-Xss2m' \
       '-J-XX:+UseG1GC' \
       '-J-XX:ActiveProcessorCount=2' \
       '-Dsbt.banner=false' > .sbtopts \
    && sbt -Depoll=true update

COPY conf ./conf
COPY translation ./translation
COPY modules ./modules

RUN --mount=type=bind,from=ws-builder,source=/lila-ws/LICENSE,target=/tmp/.ws-done \
    --mount=type=bind,from=ui-builder,source=/lila/.node-version,target=/tmp/.ui-done \
    --mount=type=bind,from=db-seeder,source=/seeded/WiredTiger.wt,target=/tmp/.db-done \
    printf '%s\n' \
       '-J-Xms512m' \
       '-J-Xmx3072m' \
       '-J-Xss2m' \
       '-J-XX:+UseG1GC' \
       '-J-XX:ActiveProcessorCount=2' \
       '-Dsbt.banner=false' > .sbtopts \
    && cp conf/application.conf.default conf/application.conf \
    && printf 'app.version.commit = "%s"\napp.version.date = "%s"\n' \
       "${RENDER_GIT_COMMIT}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > conf/version.conf \
    && sbt -Depoll=true 'set ThisBuild / semanticdbEnabled := false; api/compile'

COPY app ./app

RUN sbt -Depoll=true 'set ThisBuild / semanticdbEnabled := false; stage'

################################################################################
# 5b. Single-JVM launcher (lila + lila-ws) build
################################################################################
FROM sbt-base AS combined-builder

COPY --from=lila-builder /lila/target/universal/stage/lib /tmp/lila-lib
COPY --from=ws-builder /lila-ws/target /tmp/ws-target
COPY deploy/render/LilaCombined.java /tmp/LilaCombined.java

RUN WS_LIB=$(ls -d /tmp/ws-target/universal/stage/lib /tmp/ws-target/out/jvm/*/lila-ws/universal/stage/lib 2>/dev/null | head -n 1) \
    && mkdir -p /tmp/combined-classes /out \
    && javac -cp "/tmp/lila-lib/*:$WS_LIB/*" -d /tmp/combined-classes /tmp/LilaCombined.java \
    && jar cf /out/lila-combined.jar -C /tmp/combined-classes .

################################################################################
# 6. Final runtime image (lightweight nginx-light + JRE 21 + MongoDB + Redis)
################################################################################
FROM mongo:7-jammy

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       ca-certificates \
       fairy-stockfish \
       fruit \
       glaurung \
       nginx-light \
       python3 \
       python3-redis \
       redis-server \
       stockfish \
    && rm -rf /var/lib/apt/lists/*

ENV JAVA_HOME=/opt/java/openjdk
COPY --from=eclipse-temurin:21-jre-jammy $JAVA_HOME $JAVA_HOME
ENV PATH="${JAVA_HOME}/bin:${PATH}"
ENV LANG=C.UTF-8

COPY --from=lila-builder /lila/target/universal/stage /lila/target/universal/stage
COPY bin/mongodb/indexes.js /lila/bin/mongodb/indexes.js
COPY --from=ui-builder /lila/public /lila/target/universal/stage/public
COPY --from=ws-builder /lila-ws/target /tmp/lila-ws-target
COPY --from=combined-builder /out/lila-combined.jar /lila/target/universal/stage/lib/lila-combined.jar
COPY --from=db-seeder /seeded /opt/seeded-db

COPY deploy/render/lila.conf /lila/target/universal/stage/conf/render.conf
COPY deploy/render/logback.xml /opt/render/logback.xml
COPY deploy/render/nginx.conf.template /opt/render/nginx.conf.template
COPY deploy/render/fishnet_ai.py /opt/render/fishnet_ai.py
COPY deploy/render/entrypoint.sh /opt/render/entrypoint.sh
COPY deploy/render/502.html /opt/render-static/502.html

# Merge unique lila-ws JARs into lila's lib dir for single-JVM execution
RUN WS_LIB=$(ls -d /tmp/lila-ws-target/universal/stage/lib /tmp/lila-ws-target/out/jvm/*/lila-ws/universal/stage/lib 2>/dev/null | head -n 1) \
    && LILA_LIB=/lila/target/universal/stage/lib \
    && cp "$WS_LIB"/org.lichess.lila-ws-*.jar "$LILA_LIB"/ \
    && cp "$WS_LIB"/com.typesafe.scala-logging.*.jar "$LILA_LIB"/ \
    && for jar in netty-codec-base netty-codec-compression netty-codec-http netty-handler; do \
         rm -f "$LILA_LIB"/io.netty."$jar"-*.jar && cp "$WS_LIB"/io.netty."$jar"-*.jar "$LILA_LIB"/; \
       done \
    && rm -rf /tmp/lila-ws-target \
    && chmod +x /opt/render/entrypoint.sh /opt/render/fishnet_ai.py \
    && rm -f /lila/target/universal/stage/conf/application.conf

ENV PORT=8080
EXPOSE 8080

ENTRYPOINT ["/opt/render/entrypoint.sh"]
