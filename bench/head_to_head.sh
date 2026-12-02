#!/usr/bin/env bash
set -euo pipefail

# Reproducible head-to-head benchmark runner:
#   chirps_axum_dsl vs upstream laravel/laravel-framework-benchmarking-2026 (laravel-rust)
#
# Runs ONE app container at a time against one shared MySQL 8.4 container with isolated DBs,
# enforces identical CPU/memory/DB-pool limits, auto-detects gzip parity (adding a transparent
# no-cache nginx gzip proxy when a target lacks native gzip + Vary: Accept-Encoding), samples
# docker stats for peak CPU% and RSS MiB, and scores k6 samples.json.gz with exact upstream rules.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHIRPS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPOSE_FILE="${CHIRPS_DIR}/docker-compose.head_to_head.yml"
UPSTREAM_REPO="https://github.com/laravel/laravel-framework-benchmarking-2026.git"

PROFILE="steady"
ORDER="ab"
UPSTREAM_DIR="/tmp/laravel-framework-benchmarking-2026"
OUT_DIR=""
APP_CPUS="1"
APP_MEM="4g"
DB_POOL="20"
GZIP_MODE="auto"
TARGETS_CSV="axum-dsl,laravel-rust"
DRY_RUN=0
STATS_PID=""
STACK_ACTIVE=0

usage() {
  cat <<'EOF'
Usage: bash bench/head_to_head.sh [options]

Options:
  --profile steady|ramp|smoke   Benchmark profile (default: steady)
  --order ab|abba               Target execution order (default: ab)
  --upstream-dir DIR            Clone path for upstream repo (default: /tmp/laravel-framework-benchmarking-2026)
  --out-dir DIR                 Results directory (default: results/h2h-<utc>)
  --cpus N                      CPU cap per app container (default: 1)
  --mem SIZE                    Memory cap per app container (default: 4g)
  --db-pool N                   DB connection pool size for both targets (default: 20)
  --gzip-mode auto|direct|proxy Gzip handling (default: auto)
  --targets LIST                Comma-separated targets: axum-dsl,laravel-rust (default: axum-dsl,laravel-rust)
  --dry-run                     Validate config & prereqs and print plan without running Docker
  -h, --help                    Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --profile)
      PROFILE="${2:?missing value for --profile}"
      shift 2
      ;;
    --order)
      ORDER="${2:?missing value for --order}"
      shift 2
      ;;
    --upstream-dir)
      UPSTREAM_DIR="${2:?missing value for --upstream-dir}"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="${2:?missing value for --out-dir}"
      shift 2
      ;;
    --cpus)
      APP_CPUS="${2:?missing value for --cpus}"
      shift 2
      ;;
    --mem)
      APP_MEM="${2:?missing value for --mem}"
      shift 2
      ;;
    --db-pool)
      DB_POOL="${2:?missing value for --db-pool}"
      shift 2
      ;;
    --gzip-mode)
      GZIP_MODE="${2:?missing value for --gzip-mode}"
      shift 2
      ;;
    --targets)
      TARGETS_CSV="${2:?missing value for --targets}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$PROFILE" in
  steady|ramp|smoke) ;;
  *)
    echo "Error: --profile must be steady, ramp, or smoke (got: $PROFILE)" >&2
    exit 2
    ;;
esac

case "$ORDER" in
  ab|abba) ;;
  *)
    echo "Error: --order must be ab or abba (got: $ORDER)" >&2
    exit 2
    ;;
esac

case "$GZIP_MODE" in
  auto|direct|proxy) ;;
  *)
    echo "Error: --gzip-mode must be auto, direct, or proxy (got: $GZIP_MODE)" >&2
    exit 2
    ;;
esac

IFS=',' read -r -a TARGETS <<< "$TARGETS_CSV"
if [ "${#TARGETS[@]}" -eq 0 ]; then
  echo "Error: --targets cannot be empty" >&2
  exit 2
fi
for t in "${TARGETS[@]}"; do
  case "$t" in
    axum-dsl|laravel-rust) ;;
    *)
      echo "Error: unsupported target '$t' (expected axum-dsl or laravel-rust)" >&2
      exit 2
      ;;
  esac
done

if [ -z "$OUT_DIR" ]; then
  UTC_STAMP="$(date -u +"%Y%m%dT%H%M%SZ")"
  OUT_DIR="${CHIRPS_DIR}/results/h2h-${UTC_STAMP}"
elif [[ "$OUT_DIR" != /* ]]; then
  OUT_DIR="${PWD}/${OUT_DIR}"
fi

# Expand run schedule according to --order
SCHEDULE=()
for t in "${TARGETS[@]}"; do
  SCHEDULE+=("$t")
done
if [ "$ORDER" = "abba" ]; then
  for (( i=${#TARGETS[@]}-1; i>=0; i-- )); do
    SCHEDULE+=("${TARGETS[$i]}")
  done
fi

compose() {
  docker compose -f "$COMPOSE_FILE" "$@"
}

stop_stats_sampler() {
  if [ -n "$STATS_PID" ]; then
    kill "$STATS_PID" >/dev/null 2>&1 || true
    wait "$STATS_PID" >/dev/null 2>&1 || true
    STATS_PID=""
  fi
}

cleanup() {
  stop_stats_sampler
  if [ "$STACK_ACTIVE" -eq 1 ]; then
    compose --profile axum-dsl --profile laravel-rust --profile gzip-proxy --profile bench down --remove-orphans >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

check_prereq() {
  local cmd="$1"
  if command -v "$cmd" >/dev/null 2>&1; then
    echo "ok"
  else
    echo "missing"
  fi
}

if [ "$DRY_RUN" -eq 1 ]; then
  K6_SCRIPT_DISPLAY="${UPSTREAM_DIR}/k6/benchmark.js"
  if [ "$PROFILE" = "smoke" ]; then
    K6_SCRIPT_DISPLAY="${CHIRPS_DIR}/test/k6_chirps.js"
  fi
  echo "=== Head-to-Head Benchmark Plan (DRY RUN) ==="
  echo "Compose file : ${COMPOSE_FILE}"
  echo "Profile      : ${PROFILE}"
  echo "Order        : ${ORDER}"
  echo "Schedule     : ${SCHEDULE[*]}"
  echo "Limits       : cpus=${APP_CPUS}, mem=${APP_MEM}, db_pool=${DB_POOL}"
  echo "Gzip mode    : ${GZIP_MODE}"
  echo "Upstream dir : ${UPSTREAM_DIR}"
  echo "k6 script    : ${K6_SCRIPT_DISPLAY}"
  echo "Out dir      : ${OUT_DIR}"
  echo "Prereqs      : docker=$(check_prereq docker) ruby=$(check_prereq ruby) git=$(check_prereq git) curl=$(check_prereq curl)"
  exit 0
fi

for req in docker ruby git curl; do
  if ! command -v "$req" >/dev/null 2>&1; then
    echo "Error: required command '$req' not found in PATH" >&2
    exit 1
  fi
done
if ! docker compose version >/dev/null 2>&1; then
  echo "Error: 'docker compose' plugin is required" >&2
  exit 1
fi

if [ ! -d "${UPSTREAM_DIR}/.git" ]; then
  echo "==> Cloning upstream repo into ${UPSTREAM_DIR}"
  git clone --depth 1 "$UPSTREAM_REPO" "$UPSTREAM_DIR"
fi

cd "$CHIRPS_DIR"
mkdir -p "$OUT_DIR"

export APP_CPUS APP_MEM DB_POOL UPSTREAM_DIR CHIRPS_DIR

CHIRPS_COMMIT="$(git -C "$CHIRPS_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
UPSTREAM_COMMIT="$(git -C "$UPSTREAM_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")"

target_loc() {
  local target="$1"
  if [ "$target" = "axum-dsl" ]; then
    cat "${CHIRPS_DIR}/config/application.rbst" "${CHIRPS_DIR}/db/schema.rb" | wc -l | tr -d ' '
  else
    find "${UPSTREAM_DIR}/laravel-rust/src" -type f -name '*.rs' -print0 | xargs -0 cat | wc -l | tr -d ' '
  fi
}

target_binary_path() {
  if [ "$1" = "axum-dsl" ]; then
    echo "/usr/local/bin/chirps"
  else
    echo "/usr/local/bin/chirper-laravel-rust"
  fi
}

target_image() {
  if [ "$1" = "axum-dsl" ]; then
    echo "chirps-h2h-axum-dsl:bench"
  else
    echo "chirps-h2h-laravel-rust:bench"
  fi
}

target_host_port() {
  if [ "$1" = "axum-dsl" ]; then
    echo "${AXUM_DSL_PORT:-8098}"
  else
    echo "${LARAVEL_RUST_PORT:-8098}"
  fi
}

target_commit() {
  if [ "$1" = "axum-dsl" ]; then
    echo "$CHIRPS_COMMIT"
  else
    echo "$UPSTREAM_COMMIT"
  fi
}

# Bash 3.2-compatible key/value helpers (macOS /bin/bash lacks `declare -A`).
metric_key() {
  printf '%s_%s' "$1" "${2//-/_}"
}

metric_get() {
  local var="$(metric_key "$1" "$2")"
  printf '%s' "${!var:-}"
}

metric_set() {
  local var="$(metric_key "$1" "$2")"
  printf -v "$var" '%s' "$3"
}

for t in "${TARGETS[@]}"; do
  if [ -n "$(metric_get BUILD_TIME_S "$t")" ]; then
    continue
  fi
  echo "==> Building image for ${t}"
  t0="$(date +%s)"
  compose --profile "$t" build "$t"
  t1="$(date +%s)"
  metric_set BUILD_TIME_S "$t" "$((t1 - t0))"

  img_id="$(target_image "$t")"
  img_bytes="$(docker image inspect --format '{{.Size}}' "$img_id")"
  metric_set IMAGE_MB "$t" "$(ruby -e 'puts format("%.2f", ARGV[0].to_f / (1024.0 * 1024.0))' "$img_bytes")"

  bin_path="$(target_binary_path "$t")"
  bin_bytes="$(docker run --rm --entrypoint sh "$img_id" -c "stat -c %s '${bin_path}'")"
  metric_set BINARY_MB "$t" "$(ruby -e 'puts format("%.2f", ARGV[0].to_f / (1024.0 * 1024.0))' "$bin_bytes")"

  metric_set APP_LOC "$t" "$(target_loc "$t")"
done

echo "==> Starting shared MySQL 8.4 instance"
STACK_ACTIVE=1
compose up -d --wait mysql

probe_native_gzip() {
  local port="$1"
  local host_hdr="${2:-}"
  local headers
  if [ -n "$host_hdr" ]; then
    headers="$(curl -sS --max-time 5 -D - -o /dev/null -H "Host: ${host_hdr}" -H 'Accept-Encoding: gzip' "http://127.0.0.1:${port}/api/v1/chirps?page=1" | tr -d '\r')"
  else
    headers="$(curl -sS --max-time 5 -D - -o /dev/null -H 'Accept-Encoding: gzip' "http://127.0.0.1:${port}/api/v1/chirps?page=1" | tr -d '\r')"
  fi
  if printf '%s\n' "$headers" | grep -qi '^content-encoding:.*gzip' \
     && printf '%s\n' "$headers" | grep -qi '^vary:.*accept-encoding'; then
    return 0
  fi
  return 1
}

parse_peak_stats() {
  local stats_file="$1"
  ruby -rjson -e '
    max_cpu = 0.0
    max_rss = 0.0
    if File.exist?(ARGV[0])
      File.readlines(ARGV[0]).each do |line|
        cpu_s, mem_s = line.strip.split("|", 2)
        next unless cpu_s && mem_s
        cpu = cpu_s.delete("%").to_f
        max_cpu = cpu if cpu > max_cpu
        used = mem_s.split("/").first.to_s.strip
        if used =~ /\A([0-9.]+)\s*([A-Za-z]+)\z/
          num = Regexp.last_match(1).to_f
          unit = Regexp.last_match(2)
          mib = case unit
                when "B" then num / 1_048_576.0
                when "KiB" then num / 1024.0
                when "MiB" then num
                when "GiB" then num * 1024.0
                when "kB", "KB" then (num * 1000.0) / 1_048_576.0
                when "MB" then (num * 1_000_000.0) / 1_048_576.0
                when "GB" then (num * 1_000_000_000.0) / 1_048_576.0
                else 0.0
                end
          max_rss = mib if mib > max_rss
        end
      end
    end
    puts "#{format("%.2f", max_cpu)} #{format("%.2f", max_rss)}"
  ' "$stats_file"
}

SCORE_RUN_ARGS=()

for target in "${SCHEDULE[@]}"; do
  prev_count="$(metric_get TARGET_RUN_COUNT "$target")"
  count="$(( ${prev_count:-0} + 1 ))"
  metric_set TARGET_RUN_COUNT "$target" "$count"
  if [ "$ORDER" = "abba" ]; then
    run_label="${target}-${count}"
  else
    run_label="${target}"
  fi
  run_dir="${OUT_DIR}/${run_label}"
  mkdir -p "$run_dir"

  echo "==> Running ${run_label} (profile=${PROFILE}, cpus=${APP_CPUS}, mem=${APP_MEM}, pool=${DB_POOL})"
  compose --profile axum-dsl --profile laravel-rust --profile gzip-proxy stop axum-dsl laravel-rust gzip-proxy >/dev/null 2>&1 || true
  compose --profile axum-dsl --profile laravel-rust --profile gzip-proxy rm -f axum-dsl laravel-rust gzip-proxy >/dev/null 2>&1 || true

  # Start target with LARAVEL_APP_URL aligned to k6 origin (laravel-rust enforces Host == APP_URL, returning 400 on mismatch).
  initial_app_url="http://${target}:8098"
  if [ "$target" = "laravel-rust" ] && [ "$GZIP_MODE" != "direct" ]; then
    initial_app_url="http://gzip-proxy:8099"
  fi
  LARAVEL_APP_URL="$initial_app_url" compose --profile "$target" up -d --wait "$target"

  gzip_via_proxy="false"
  if [ "$GZIP_MODE" = "proxy" ]; then
    gzip_via_proxy="true"
  elif [ "$GZIP_MODE" = "auto" ]; then
    if ! probe_native_gzip "$(target_host_port "$target")" "${initial_app_url#*://}"; then
      gzip_via_proxy="true"
    fi
  fi

  if [ "$gzip_via_proxy" = "true" ]; then
    echo "    gzip: enabling transparent nginx gzip-proxy for ${target}"
    PROXY_TARGET_HOST="$target" PROXY_TARGET_PORT="8098" compose --profile gzip-proxy up -d --wait gzip-proxy
    k6_base_url="http://gzip-proxy:8099"
  else
    echo "    gzip: native (${target})"
    k6_base_url="http://${target}:8098"
    if [ "$target" = "laravel-rust" ] && [ "$initial_app_url" != "$k6_base_url" ]; then
      LARAVEL_APP_URL="$k6_base_url" compose --profile "$target" up -d --force-recreate --wait "$target"
    fi
  fi

  cid="$(compose --profile "$target" ps -q "$target")"
  stats_file="${run_dir}/stats.log"
  : > "$stats_file"
  (
    while true; do
      docker stats --no-stream --format '{{.CPUPerc}}|{{.MemUsage}}' "$cid" >> "$stats_file" 2>/dev/null || true
      sleep 1
    done
  ) &
  STATS_PID="$!"

  date -u +"%Y-%m-%dT%H:%M:%SZ" > "${run_dir}/start-utc.txt"

  if [ "$PROFILE" = "smoke" ]; then
    k6_script="${CHIRPS_DIR}/test/k6_chirps.js"
    k6_profile="steady"
    k6_scenario="smoke"
  else
    k6_script="${UPSTREAM_DIR}/k6/benchmark.js"
    k6_profile="$PROFILE"
    k6_scenario="$PROFILE"
  fi

  set +e
  BASE_URL="$k6_base_url" \
  PROFILE="$k6_profile" \
  SCENARIO="$k6_scenario" \
  K6_SCRIPT_HOST="$k6_script" \
  RESULTS_DIR_HOST="$run_dir" \
    compose --profile bench run --rm --user "$(id -u):$(id -g)" k6
  k6_exit="$?"
  set -e

  stop_stats_sampler
  read -r peak_cpu peak_rss <<< "$(parse_peak_stats "$stats_file")"

  compose --profile "$target" --profile gzip-proxy stop "$target" gzip-proxy >/dev/null 2>&1 || true
  compose --profile "$target" --profile gzip-proxy rm -f "$target" gzip-proxy >/dev/null 2>&1 || true

  ruby -rjson -e '
    meta = {
      "target" => ARGV[0],
      "profile" => ARGV[1],
      "cpus" => ARGV[2].to_f,
      "mem_limit" => ARGV[3],
      "db_pool" => ARGV[4].to_i,
      "gzip_via_proxy" => (ARGV[5] == "true"),
      "peak_cpu_pct" => ARGV[6].to_f,
      "peak_rss_mib" => ARGV[7].to_f,
      "cold_build_s" => ARGV[8].to_f,
      "image_mb" => ARGV[9].to_f,
      "binary_mb" => ARGV[10].to_f,
      "app_loc" => ARGV[11].to_i,
      "git_commit" => ARGV[12],
      "k6_exit_code" => ARGV[13].to_i
    }
    File.write(ARGV[14], JSON.pretty_generate(meta) + "\n")
  ' \
    "$target" "$PROFILE" "$APP_CPUS" "$APP_MEM" "$DB_POOL" \
    "$gzip_via_proxy" "$peak_cpu" "$peak_rss" \
    "$(metric_get BUILD_TIME_S "$target")" "$(metric_get IMAGE_MB "$target")" "$(metric_get BINARY_MB "$target")" \
    "$(metric_get APP_LOC "$target")" "$(target_commit "$target")" "$k6_exit" \
    "${run_dir}/meta.json"

  SCORE_RUN_ARGS+=(--run "${run_label}=${run_dir}")
done

SCORE_PROFILE="$PROFILE"
SCORE_EXTRA_ARGS=()
if [ "$PROFILE" = "smoke" ]; then
  SCORE_PROFILE="steady"
  SCORE_EXTRA_ARGS=(--quick)
fi

ruby "${CHIRPS_DIR}/bench/score.rb" \
  --profile "$SCORE_PROFILE" \
  ${SCORE_EXTRA_ARGS[@]+"${SCORE_EXTRA_ARGS[@]}"} \
  --format markdown \
  "${SCORE_RUN_ARGS[@]}" > "${OUT_DIR}/scoreboard.md"

ruby "${CHIRPS_DIR}/bench/score.rb" \
  --profile "$SCORE_PROFILE" \
  ${SCORE_EXTRA_ARGS[@]+"${SCORE_EXTRA_ARGS[@]}"} \
  --format json \
  "${SCORE_RUN_ARGS[@]}" > "${OUT_DIR}/scoreboard.json"

echo ""
cat "${OUT_DIR}/scoreboard.md"
echo "Results written to:"
echo "  ${OUT_DIR}/scoreboard.md"
echo "  ${OUT_DIR}/scoreboard.json"
