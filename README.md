# chirps_axum_dsl

Standalone companion benchmark app written in pure [`axum_dsl`](https://github.com/rajangdavis/axum_dsl) (`set :rust, :none`, zero custom Rust; requires sibling [`r2r-core`](https://github.com/rajangdavis/r2r-core) and [`r2r-laws`](https://github.com/rajangdavis/r2r-laws)), matching the HTTP API, pagination envelope, gzip compression, and deterministic dataset of [`laravel/laravel-framework-benchmarking-2026`](https://github.com/laravel/laravel-framework-benchmarking-2026).

Uses a single Rails-shaped app root (`config/application.rbst`) that auto-discovers `db/schema.rb` and supports two database modes:

1. **MySQL 8.4 (default — apples-to-apples benchmark mode):** `database :mysql` (`sqlx` 0.8 + `tokio` + `rustls`, configurable pool via `DATABASE_POOL`, default `32`), uncached (`use_layer :front, cache_mb: 0`), compiled against `db/schema.rb` (MySQL InnoDB `utf8mb4` DDL via `SchemaRb.to_ddl(..., dialect: :mysql)`) with reproducible Docker Compose + MySQL 8.4 + k6 harness.
2. **SQLite WAL alternative (2-line comment toggle in `config/application.rbst`):** comment `database :mysql` and uncomment `database :sqlite` + `migrations "db/migrate"` to run locally against a single SQLite file with zero external DB server.

## Endpoints

- `GET /up` — DB-independent `200 OK` healthcheck (`ok`).
- `GET /api/v1/chirps?page=N` — Paginated chirps (50 per page, `ORDER BY chirps.id DESC`) with embedded `author` via a single `INNER JOIN` (zero N+1) and pagination envelope (`data`, `current_page`, `total_pages`, `total_count`, `next_page_url`, `prev_page_url`).
- `GET /api/v1/chirps/:id` — Single chirp with embedded `author`, or `404`.

All JSON responses are gzip-compressed on demand with `Vary: accept-encoding` via `use_layer :front, cache_mb: 0` (response caching disabled so every request hits the database).

## Commands

### Build & Verification (MySQL 8.4 Default)

```sh
make check                 # dsl-check + head-to-head harness syntax & score tests
make dsl-check             # parse & type-check config/application.rbst + db/schema.rb
make build                 # compile debug binary into /tmp/chirps_axum_dsl_target
make build-release         # compile release binary into /tmp/chirps_axum_dsl_target
make schema-check          # verify prepared queries against live DATABASE_URL (set SCHEMA_CHECK_MIGRATE=1 to apply DDL)
make build-mysql-projected # refresh projected vetted Cargo.lock & build MySQL binary with -Dwarnings
make test-score            # run offline Minitest suite for bench/score.rb
make head-to-head-check    # validate bench/head_to_head.sh syntax + bench/score.rb tests
make loc                   # print .rbst + schema + SQL line counts
```

### SQLite WAL Mode (After Uncommenting SQLite in `config/application.rbst`)

```sh
make check-sqlite   # dsl-check + debug build + in-memory schema-check + SQLite E2E + score tests
make seed           # create/seed chirps.sqlite3 (10 authors, 200 chirps)
```

## Reproducible Docker Compose & k6 Benchmark (MySQL 8.4)

Start MySQL 8.4 (auto-seeded via `db/seed_mysql.sql`) and the compiled `chirps` release container:

```sh
docker compose -f docker-compose.mysql.yml up --build -d
```

> **Container binding note:** `axum_dsl` defaults `BIND` to `127.0.0.1` for local safety. Both `Dockerfile` and the Docker Compose stacks explicitly set `BIND=0.0.0.0` so sibling containers (`k6`, `nginx`) can reach port `8098`.

Run the bundled k6 suite (`test/k6_chirps.js`) supporting `smoke`, `steady` (50 RPS), and `ramp` (1→2,000+ RPS):

```sh
SCENARIO=smoke  docker compose -f docker-compose.mysql.yml --profile bench run --rm k6
SCENARIO=steady docker compose -f docker-compose.mysql.yml --profile bench run --rm k6
SCENARIO=ramp   docker compose -f docker-compose.mysql.yml --profile bench run --rm k6
```

## Head-to-Head vs `laravel-rust` (`laravel-framework-benchmarking-2026`)

Run a reproducible, apples-to-apples head-to-head benchmark against upstream [`laravel/laravel-framework-benchmarking-2026`](https://github.com/laravel/laravel-framework-benchmarking-2026) (`laravel-rust/`) using `docker-compose.head_to_head.yml` and `bench/head_to_head.sh`:

```sh
# Validate flags, prerequisites, and run plan without starting Docker:
bash bench/head_to_head.sh --dry-run

# Quick end-to-end smoke check against both targets:
bash bench/head_to_head.sh --profile smoke --order ab

# Full upstream steady (50 RPS, 5m) or ramp (1->2000 RPS, 20m) head-to-head:
bash bench/head_to_head.sh --profile steady --order ab
bash bench/head_to_head.sh --profile ramp   --order abba
```

### Code Size & Footprint Comparison (LOC)

| Target | App + Schema LOC | Hand-Written Rust | Binary (MB) | Image (MB) | Cold Build (s) | Gzip |
|---|---:|---:|---:|---:|---:|---|
| **`chirps_axum_dsl`** *(MySQL 8.4, single file + commented SQLite option)* | **149** *(`config/application.rbst` 129 + `db/schema.rb` 20; `147` in recorded `ramp` run)* | **0** | **5.02** | **135.3** | **66** | native |
| **`laravel-rust`** *(upstream `src/**/*.rs`)* | **108** *(excludes migrations, `Cargo.toml`, and `nginx` gzip sidecar)* | 108 | 31.31 | 171.2 | 107 | nginx-proxy |

- **Verified GCP `c3-standard-8` Head-to-Head (`1 vCPU / 4 GiB`, MySQL 8.4, `DATABASE_POOL=20`):**
  - **`ramp` AB (`1 -> 2,000 RPS`, `20m`, `1,200,598` reqs — [scoreboard](benchmarks/ramp-20261202/scoreboard.md) | [JSON](benchmarks/ramp-20261202/scoreboard.json)):**
    - **`axum-dsl` (native gzip):** `1,990.8` peak 0-fail RPS (maxed `MAX_RPS=2000`, `0` fails / `0` drops), **`0.46 ms` avg / `0.46 ms` p50 / `0.68 ms` p95 (`2.07x` faster)**, **`34.7%` peak CPU (`1.90x` less CPU incl. native gzip)**, **`14.5 MiB` peak RSS**.
    - **`laravel-rust` (nginx gzip-proxy):** `1,991.1` peak 0-fail RPS (`0` fails / `0` drops), `0.95 ms` avg / `0.87 ms` p50 / `1.42 ms` p95, `66.1%` peak CPU *(excl. nginx gzip-proxy)*, `15.4 MiB` peak RSS.
  - **`steady` ABBA (`50 RPS`, `5m`, `axum-dsl`):** `50.2 / 50.0` peak-window RPS, **`0.52–0.63 ms` p50**, **`0.99–1.07 ms` p99**, `0` fails / `0` drops across `29,996` requests, **`14.8–15.0 MiB` peak RSS**, **`5.3–6.1%` CPU**.

### Parity & Scoring Rules

- **Compute & DB parity:** Both targets run ONE container at a time capped to `1 vCPU / 4 GiB RAM` (`--cpus`, `--mem`) with `DB_POOL=20` (`DATABASE_POOL=20` / `DB_MAX_CONNECTIONS=20`) against the same MySQL 8.4 container (`chirps` seeded by `db/seed_mysql.sql`; `chirper_rust` migrated & seeded natively by `chirper-laravel-rust migrate --force`). Both release builds use `lto = "thin"` and `codegen-units = 1` (overrideable via `AXUM_DSL_LTO` / `AXUM_DSL_CODEGEN_UNITS`).
- **Gzip parity (`--gzip-mode auto|direct|proxy`):** Upstream `k6/benchmark.js` requires `Content-Encoding: gzip` and `Vary: Accept-Encoding` on every endpoint. `chirps_axum_dsl` compresses natively (`use_layer :front, cache_mb: 0`). In `auto` mode, if a target does not return gzip + `Vary` natively (such as `laravel-rust`, which relied on Cloudflare edge compression), the harness automatically fronts it with a transparent no-cache `nginx:1.27-alpine` gzip-only proxy (`bench/nginx-gzip.conf`) and records `native` vs `nginx-proxy` in the scoreboard.
- **Exact upstream scoring (`bench/score.rb`):** Scores k6 `samples.json.gz` using the exact 10-second window rules (`phase == "load"` for durations/failures/checks; `dropped_iterations` summed across all phases; `ramp` picks the highest-RPS zero-failure full 10s window; `steady` picks the highest-request full 10s window, earliest on tie, with linear-interpolated `(n - 1) * p / 100` `p50`/`p95`/`p99` over all window durations including failures), plus peak CPU %, peak RSS MiB, binary/image MB, cold build time, and app LOC.

### Hands-Off GCP VM Head-to-Head (`bench/bench_vm.sh`)

Mirroring [`campfire_axum_dsl`](https://github.com/rajangdavis/campfire_axum_dsl)'s `test/bench_vm.sh`, run clean single-tenant `x86_64` Linux head-to-head benchmarks on a temporary GCP `c3-standard-8` VM (SMT off, Ubuntu 24.04 LTS) with automatic provisioning, sync, background `tmux` execution, result fetch, and VM deletion:

```sh
# One-command hands-off runs (uses active `gcloud config get-value project`, or override with BENCH_PROJECT / GCP_PROJECT):
make bench-vm-smoke    # quick smoke check (ab)
make bench-vm-steady   # full 50 RPS steady (abba)
make bench-vm-ramp     # full 1->2000 RPS ramp (abba)

# Or step-by-step via sourced helpers:
source bench/bench_vm.sh
cvm-up && cvm-sync && cvm-run steady abba
cvm-logs      # follow ~/chirps-bench.log
cvm-fetch     # pull results into results/ and print scoreboard.md
cvm-delete    # stop compute & disk billing
```

Or run upstream `k6/benchmark.js` directly against a single running target:

```sh
# Against Docker Compose MySQL stack (listening on 127.0.0.1:8098):
k6 run -e BASE_URL=http://127.0.0.1:8098 /path/to/laravel-framework-benchmarking-2026/k6/benchmark.js

# Or against SQLite WAL baseline:
make build-release
make seed DATABASE_PATH=/tmp/chirps.sqlite3
PORT=8098 DATABASE_PATH=/tmp/chirps.sqlite3 /tmp/chirps_axum_dsl_target/release/chirps &
k6 run -e BASE_URL=http://127.0.0.1:8098 /path/to/laravel-framework-benchmarking-2026/k6/benchmark.js
```

## License

MIT — see [`MIT-LICENSE`](MIT-LICENSE).
