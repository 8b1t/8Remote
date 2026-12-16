FROM rust:1.85-bookworm AS build
WORKDIR /app
COPY Cargo.toml Cargo.lock ./
COPY .cargo/config.toml ./.cargo/config.toml
COPY crates/core ./crates/core
COPY crates/relay ./crates/relay
COPY vendor ./vendor
RUN cargo build --offline --locked --release -p eightremote-relay

FROM debian:bookworm-slim
COPY --from=build /app/target/release/eightremote-relay /usr/local/bin/eightremote-relay
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/eightremote-relay"]
