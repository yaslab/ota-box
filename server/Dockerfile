# Build stage: pinned by digest for a reproducible compiler. This stage is
# not shipped, so it does not need security patches; updates arrive as
# Dependabot PRs that bump the digest.
# It is split in two. The deps stage builds only the Swift package
# dependencies: it depends only on the manifest, the lock file and the
# vendored C targets, so CI keeps it in its build cache between runs and a
# change to the App sources does not rebuild the dependencies. App and
# AppTests are stubs there; the real sources replace them in the build
# stage. The flags must match the build below, or the dependencies are
# rebuilt.
FROM swift:6.4-trixie@sha256:c19ad401b9d3c02fa92251dde56db48af06be2fcb91336eb3a5547f18d8130f1 AS deps
WORKDIR /build
COPY Package.swift Package.resolved ./
COPY Sources/CArgon2 Sources/CArgon2
COPY Sources/CInflate Sources/CInflate
RUN mkdir -p Sources/App Tests/AppTests \
    && touch Sources/App/main.swift Tests/AppTests/Stub.swift \
    && swift build -c release --static-swift-stdlib \
    && rm -rf Sources/App Tests

FROM deps AS build
COPY . .
# The standard library is linked statically so the runtime image needs no
# Swift runtime. Linux Swift has no ABI stability guarantee, so a pinned
# build stage next to an unpinned Swift runtime could drift apart; with a
# static stdlib that problem disappears.
RUN swift build -c release --static-swift-stdlib \
    && cp "$(swift build -c release --show-bin-path)/ota-box" /build/ota-box

# Test stage: CI runs the tests by building this target, inside the build
# stage's image, so the compiler is specified in exactly one place. Building
# the image (the last stage) does not build this stage.
FROM build AS test
RUN swift test

# aapt2 stage: APK metadata extraction uses `aapt2 dump badging`
# (docs/design/api/api.md). The binary comes from the aapt2 artifact
# published on Google's Maven repository — that artifact is distributed
# under the Apache License 2.0 (it bundles its NOTICE file, copied into
# the runtime image below), unlike the Android SDK zip, whose license
# agreement does not allow redistribution. The jar is pinned by version
# and SHA-256.
FROM debian:trixie-slim AS aapt2
RUN apt-get update \
    && apt-get install -y --no-install-recommends curl unzip ca-certificates \
    && rm -rf /var/lib/apt/lists/*
ARG AAPT2_VERSION=8.7.3-12006047
ARG AAPT2_JAR_SHA256=028916a040b58f34c9c89984e1bc48f8da6581662014f2b66391860def8b9c36
RUN curl -fsSL -o /tmp/aapt2.jar \
      "https://maven.google.com/com/android/tools/build/aapt2/${AAPT2_VERSION}/aapt2-${AAPT2_VERSION}-linux.jar" \
    && echo "${AAPT2_JAR_SHA256}  /tmp/aapt2.jar" | sha256sum -c - \
    && unzip -o /tmp/aapt2.jar aapt2 NOTICE -d /tmp/aapt2 \
    && chmod +x /tmp/aapt2/aapt2

# Runtime stage: deliberately not pinned. Every build upgrades the Debian
# packages, so security patches land quickly (the weekly rebuild runs with
# no cache, keeping the delay at one week at most). What runs in production
# is tracked by the built image's digest, not by the base image (ADR-0004).
# The server runs as a non-root user (uid 10001); the data directory on the
# host must be owned by this uid (the Ansible app role takes care of it).
# libstdc++6 is listed explicitly: the binary dynamically links libstdc++
# and libgcc_s, and they should not depend on the base image's defaults.
FROM debian:trixie-slim
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends ca-certificates tzdata libstdc++6 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 app \
    && useradd --uid 10001 --gid app --no-create-home app
WORKDIR /app
COPY --from=build /build/ota-box /app/ota-box
COPY --from=aapt2 /tmp/aapt2/aapt2 /usr/local/bin/aapt2
COPY --from=aapt2 /tmp/aapt2/NOTICE /usr/local/share/aapt2/NOTICE
# Default data directory (DATA_DIR=./data, relative to WORKDIR). Production
# compose overrides DATA_DIR=/data and mounts the host volume there.
RUN mkdir -p /app/data && chown 10001:10001 /app/data
ENV HOST=0.0.0.0 PORT=8080
EXPOSE 8080
USER app
CMD ["/app/ota-box"]
