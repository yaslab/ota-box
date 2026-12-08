# Dev Container base image. This must be the same image (tag and digest)
# as the build stage of server/Dockerfile, so development uses exactly
# the Swift that CI builds and tests with. CI checks that the two FROM
# lines match (devcontainer-check in .github/workflows/ci.yml).
# Dependabot is configured to bump the Swift image in both Dockerfiles
# in a single pull request (see .github/dependabot.yml); the CI check
# is the safety net if that does not happen.
FROM docker.io/library/swift:6.4-trixie@sha256:c19ad401b9d3c02fa92251dde56db48af06be2fcb91336eb3a5547f18d8130f1

# Tools that CI also uses but that are not in the Swift image:
# shellcheck and sqlite3 for the shell script tests. git and Node.js
# come from Dev Container Features (see devcontainer.json).
RUN apt-get update \
    && apt-get install -y --no-install-recommends shellcheck sqlite3 \
    && rm -rf /var/lib/apt/lists/*
