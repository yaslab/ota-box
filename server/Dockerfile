# Build stage: Swift 6.4 on Debian 13 (trixie), per ADR-0008.
# Base images are pinned by digest; updates arrive as Dependabot PRs.
FROM swift:6.4-trixie@sha256:c19ad401b9d3c02fa92251dde56db48af06be2fcb91336eb3a5547f18d8130f1 AS build
WORKDIR /build
COPY . .
RUN swift build -c release \
    && cp "$(swift build -c release --show-bin-path)/ota-box" /build/ota-box

# Runtime stage: slim variant of the same base.
FROM swift:6.4-trixie-slim@sha256:61a6bc8d70edbdfcc37c11985cbc59fb12241ca078dcc9132e23ac3dcf79d161
# The server runs as a non-root user (uid 10001). The data directory on the
# host must be owned by this uid (the Ansible app role takes care of it).
RUN groupadd --gid 10001 app && useradd --uid 10001 --gid app --no-create-home app
WORKDIR /app
COPY --from=build /build/ota-box /app/ota-box
ENV HOST=0.0.0.0 PORT=8080
EXPOSE 8080
USER app
CMD ["/app/ota-box"]
