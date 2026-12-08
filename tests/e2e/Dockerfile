# Real Atuin on Linux, isolated from the host. Used only by tests/e2e.sh.
FROM debian:trixie-slim
ARG ATUIN_VERSION=18.26.0
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git luajit \
 && arch="$(uname -m)" \
 && curl -fsSL "https://github.com/atuinsh/atuin/releases/download/v${ATUIN_VERSION}/atuin-${arch}-unknown-linux-gnu.tar.gz" \
    | tar -xz --strip-components=1 -C /usr/local/bin "atuin-${arch}-unknown-linux-gnu/atuin" \
 && apt-get purge -y curl && rm -rf /var/lib/apt/lists/* \
 && useradd -m tester
USER tester
ENV HOME=/home/tester
WORKDIR /repo
CMD ["luajit", "tests/e2e/run.lua"]
