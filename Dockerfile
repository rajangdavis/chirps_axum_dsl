# Multi-stage release build for chirps_axum_dsl (MySQL 8.4 mode).
# Build from the parent workspace directory so sibling r2r-core/, r2r-laws/, and
# axum_dsl/ are available to emit the pure-DSL crate:
#   docker build -f chirps_axum_dsl/Dockerfile -t chirps-axum-dsl:mysql .
# Or via Docker Compose:
#   docker compose -f chirps_axum_dsl/docker-compose.mysql.yml up --build

FROM ruby:3.4-slim-bookworm AS emit
WORKDIR /src
COPY r2r-core ./r2r-core
COPY r2r-laws ./r2r-laws
COPY axum_dsl ./axum_dsl
COPY chirps_axum_dsl ./chirps_axum_dsl
# Emit the crate in the Ruby stage without invoking cargo (Lockfile.pin runs cargo metadata),
# copy the vetted Cargo.lock, and trim it in the Rust builder stage before --locked build.
RUN ruby axum_dsl/exe/axum_dsl chirps_axum_dsl/config/application.rbst -o /out \
    && cp axum_dsl/lib/axum_dsl/vetted/Cargo.lock /out/Cargo.lock

FROM rust:1-bookworm AS builder
WORKDIR /out
COPY --from=emit /out ./
ARG CARGO_PROFILE_RELEASE_LTO=
ARG CARGO_PROFILE_RELEASE_CODEGEN_UNITS=
ENV RUSTFLAGS="-Dwarnings"
RUN if [ -z "${CARGO_PROFILE_RELEASE_LTO:-}" ]; then unset CARGO_PROFILE_RELEASE_LTO; fi \
    && if [ -z "${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-}" ]; then unset CARGO_PROFILE_RELEASE_CODEGEN_UNITS; fi \
    && cargo metadata --format-version 1 --manifest-path /out/Cargo.toml > /dev/null \
    && cargo build --release --locked

FROM debian:bookworm-slim AS runtime
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --no-create-home chirps
COPY --from=builder /out/target/release/chirps /usr/local/bin/chirps
USER chirps
ENV BIND=0.0.0.0
ENV PORT=8098
EXPOSE 8098
HEALTHCHECK --interval=5s --timeout=3s --start-period=5s --retries=10 \
    CMD curl -fsS "http://127.0.0.1:${PORT:-8098}/up" || exit 1
ENTRYPOINT ["/usr/local/bin/chirps"]
