# Build context: repository root (needs ../proto).
#   docker build -f xds_server/Dockerfile -t envex/xds_server:dev .
FROM rust:1.100-slim-trixie AS build
RUN apt-get update && apt-get install -y --no-install-recommends protobuf-compiler && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY proto proto
COPY xds_server xds_server
WORKDIR /src/xds_server
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/xds_server/target \
    cargo build --release --locked && cp target/release/envex-xds /envex-xds

FROM debian:trixie-slim
COPY --from=build /envex-xds /usr/local/bin/envex-xds
# Where the last applied snapshot is kept (a volume; owned by the runtime user).
RUN mkdir -p /var/lib/envex-xds && chown 65532:65532 /var/lib/envex-xds && chmod 700 /var/lib/envex-xds
USER 65532:65532
EXPOSE 18000 18001
ENV ENVEX_ADS_ADDR=0.0.0.0:18000 ENVEX_CONTROL_ADDR=0.0.0.0:18001
ENTRYPOINT ["/usr/local/bin/envex-xds"]
