# shellcheck shell=bash
# GCP VM helper for the Chirps head-to-head benchmark (bench/head_to_head.sh),
# mirroring campfire_axum_dsl/test/bench_vm.sh so you never need to copy-paste
# commands into tmux. Run from your Mac/Linux shell where gcloud is authenticated.
#
# Source this from your shell:  source bench/bench_vm.sh
#
#   cvm-up                   create the VM (c3-standard-8, SMT off, Ubuntu 24.04 amd64) & install Docker/Ruby/tmux
#   cvm-sync                 pack local axum_dsl, chirps_axum_dsl, r2r-core and r2r-laws, upload to ~/bench
#   cvm-run [PROF] [ORDER]   start head_to_head.sh in background tmux (default PROF=steady, ORDER=abba)
#   cvm-status               show VM state and tail of ~/chirps-bench.log
#   cvm-logs                 follow ~/chirps-bench.log on the VM
#   cvm-wait                 block until the tmux chirps-bench session finishes
#   cvm-fetch                copy results + log back into chirps_axum_dsl/results/ and print scoreboard.md
#   cvm-delete               delete the VM immediately (stops compute & disk billing)
#   cvm-all [PROF] [ORDER]   full hands-off run: up -> sync -> run -> wait -> fetch -> delete
#
# Set BENCH_PROJECT (or GCP_PROJECT) to your Google Cloud project ID.
# Override CHIRPS_PROJECTS, BENCH_VM, BENCH_ZONE, BENCH_MACHINE, BENCH_CPUS,
# BENCH_MEM, BENCH_DB_POOL, or BENCH_GZIP_MODE if they differ.

_cvm_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
CHIRPS_PROJECTS="${CHIRPS_PROJECTS:-$(cd "$_cvm_dir/../.." && pwd)}"
BENCH_VM="${BENCH_VM:-chirps-bench}"
BENCH_PROJECT="${BENCH_PROJECT:-${GCP_PROJECT:-}}"
BENCH_ZONE="${BENCH_ZONE:-us-central1-a}"
BENCH_MACHINE="${BENCH_MACHINE:-c3-standard-8}"
if ! printf "%s" "${BENCH_CPUS:-}" | grep -Eq "^[0-9]+([.][0-9]+)?$"; then
  BENCH_CPUS="1"
fi
BENCH_MEM="${BENCH_MEM:-4g}"
BENCH_DB_POOL="${BENCH_DB_POOL:-20}"
BENCH_GZIP_MODE="${BENCH_GZIP_MODE:-auto}"
BENCH_TARGETS="${BENCH_TARGETS:-axum-dsl,laravel-rust}"

_cvm_project() {
  local project="${BENCH_PROJECT:-${GCP_PROJECT:-}}"
  if [ -z "$project" ]; then
    project="$(gcloud config get-value project 2>/dev/null || true)"
    [ "$project" = "(unset)" ] && project=""
  fi
  if [ -z "$project" ]; then
    echo "cvm: set BENCH_PROJECT / GCP_PROJECT or run: gcloud config set project <id>" >&2
    return 1
  fi
  printf '%s' "$project"
}

_cvm_gc() {
  local project
  project="$(_cvm_project)" || return 1
  gcloud --project "$project" "$@"
}
_cvm_ssh() { _cvm_gc compute ssh "$BENCH_VM" --zone "$BENCH_ZONE" --command "$1"; }
_cvm_state() { _cvm_gc compute instances describe "$BENCH_VM" --zone "$BENCH_ZONE" --format="value(status)" 2>/dev/null || echo MISSING; }

cvm-up() {
  case "$(_cvm_state)" in
    MISSING)
      _cvm_gc compute instances create "$BENCH_VM" --zone "$BENCH_ZONE" \
        --machine-type "$BENCH_MACHINE" --threads-per-core=1 \
        --image-family ubuntu-2404-lts-amd64 --image-project ubuntu-os-cloud \
        --boot-disk-size 60GB --boot-disk-type pd-balanced >/dev/null || return 1
      echo "cvm: created $BENCH_VM ($BENCH_MACHINE, SMT off, Ubuntu 24.04 amd64)"
      ;;
    TERMINATED | STOPPED | SUSPENDED)
      _cvm_gc compute instances start "$BENCH_VM" --zone "$BENCH_ZONE" >/dev/null || return 1
      echo "cvm: started $BENCH_VM"
      ;;
    *) echo "cvm: $BENCH_VM is $(_cvm_state)" ;;
  esac
  local i
  for i in $(seq 1 30); do _cvm_ssh true >/dev/null 2>&1 && break; sleep 5; done
  _cvm_ssh true >/dev/null 2>&1 || { echo "cvm: $BENCH_VM does not answer ssh"; return 1; }
  echo "cvm: $BENCH_VM is reachable; ensuring Docker, Ruby, git, and tmux..."
  _cvm_ssh 'set -euo pipefail
    if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
      sudo apt-get update -qq
      sudo apt-get install -yq ca-certificates curl gnupg git ruby-full tmux
      sudo install -m 0755 -d /etc/apt/keyrings
      if [ ! -f /etc/apt/keyrings/docker.asc ]; then
        sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        sudo chmod a+r /etc/apt/keyrings/docker.asc
      fi
      . /etc/os-release
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
      sudo apt-get update -qq
      sudo apt-get install -yq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    else
      for bin in git ruby tmux curl; do
        if ! command -v "$bin" >/dev/null 2>&1; then
          sudo apt-get update -qq
          sudo apt-get install -yq git ruby-full tmux curl
          break
        fi
      done
    fi
    sudo systemctl enable --now docker >/dev/null 2>&1 || true
    sudo usermod -aG docker "$USER" || true
  ' || return 1
  echo "cvm: $BENCH_VM is ready"
}

cvm-sync() {
  if _cvm_ssh 'tmux has-session -t chirps-bench 2>/dev/null'; then
    echo "cvm: benchmark is currently running; wait or stop chirps-bench before cvm-sync" >&2
    return 1
  fi
  local tarball
  tarball=$(mktemp "${TMPDIR:-/tmp}/chirps-bench-sync.XXXXXX.tgz")
  COPYFILE_DISABLE=1 tar -C "$CHIRPS_PROJECTS" \
    --exclude='*/target' --exclude='*/build' --exclude='*.gem' \
    --exclude='chirps_axum_dsl/results' --exclude='*/.git' \
    -czf "$tarball" axum_dsl chirps_axum_dsl r2r-core r2r-laws && \
    _cvm_gc compute scp "$tarball" "$BENCH_VM:~/chirps-local.tgz" --zone "$BENCH_ZONE" >/dev/null
  local rc=$?
  rm -f "$tarball"
  [ $rc = 0 ] || return $rc
  _cvm_ssh 'set -e
    mkdir -p ~/bench
    rm -rf ~/bench/axum_dsl ~/bench/chirps_axum_dsl ~/bench/r2r-core ~/bench/r2r-laws
    tar -xzf ~/chirps-local.tgz -C ~/bench
    (cd ~/bench/chirps_axum_dsl && git init -q && git config user.email local@bench && git config user.name local && git add -A && git commit -qm local)' && \
    echo "cvm: synced local tree to $BENCH_VM:~/bench"
}

cvm-run() {
  local profile="${1:-steady}"
  local order="${2:-abba}"
  _cvm_ssh 'tmux has-session -t chirps-bench 2>/dev/null' && { echo "cvm: benchmark already running; see cvm-status"; return 1; }
  local stamp
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local run_name="vm-${profile}-${order}-${stamp}"
  cat <<EOF | _cvm_ssh 'cat > ~/run-chirps-bench.sh && chmod +x ~/run-chirps-bench.sh && tmux new -d -s chirps-bench "sg docker -c \"bash ~/run-chirps-bench.sh\""' || return 1
#!/usr/bin/env bash
set -uo pipefail
rm -f ~/chirps-bench.exit
OUT_DIR="\$HOME/chirps-results/${run_name}"
printf "%s\n" "\${OUT_DIR}" > ~/chirps-bench-latest.txt
cd ~/bench/chirps_axum_dsl
bash bench/head_to_head.sh --profile "${profile}" --order "${order}" --cpus "${BENCH_CPUS}" --mem "${BENCH_MEM}" --db-pool "${BENCH_DB_POOL}" --gzip-mode "${BENCH_GZIP_MODE}" --targets "${BENCH_TARGETS}" --out-dir "\${OUT_DIR}" 2>&1 | tee ~/chirps-bench.log
rc=\${PIPESTATUS[0]}
echo "\$rc" > ~/chirps-bench.exit
exit "\$rc"
EOF
  echo "cvm: started (profile=$profile, order=$order, cpus=$BENCH_CPUS, mem=$BENCH_MEM, pool=$BENCH_DB_POOL, targets=$BENCH_TARGETS); follow with cvm-status or cvm-logs"
}

cvm-status() {
  local state
  state=$(_cvm_state)
  echo "cvm: $BENCH_VM is $state"
  [ "$state" = RUNNING ] || return 0
  _cvm_ssh 'if tmux has-session -t chirps-bench 2>/dev/null; then echo "running:"; tail -n 15 ~/chirps-bench.log 2>/dev/null
    else echo "idle (exit=$(cat ~/chirps-bench.exit 2>/dev/null || echo unknown)); tail of ~/chirps-bench.log:"; tail -n 15 ~/chirps-bench.log 2>/dev/null; fi'
}

cvm-logs() {
  _cvm_ssh 'tail -n 200 -f ~/chirps-bench.log'
}

cvm-wait() {
  while _cvm_ssh 'tmux has-session -t chirps-bench 2>/dev/null'; do sleep 10; done
  local rc
  rc=$(_cvm_ssh 'cat ~/chirps-bench.exit 2>/dev/null || echo 1')
  echo "cvm: tmux chirps-bench session finished (exit=${rc})"
  [ "$rc" = "0" ]
}

cvm-fetch() {
  local dest="$CHIRPS_PROJECTS/chirps_axum_dsl/results"
  local tarball="$CHIRPS_PROJECTS/chirps-bench-results.tar.gz"
  mkdir -p "$dest"
  _cvm_ssh 'set -e
    latest="$(cat ~/chirps-bench-latest.txt 2>/dev/null || true)"
    if [ -n "$latest" ] && [ -d "$latest" ]; then
      cp -f ~/chirps-bench.log "$latest/chirps-bench.log" 2>/dev/null || true
      name="$(basename "$latest")"
      tar -czf ~/chirps-results.tar.gz -C "$(dirname "$latest")" "$name"
    else
      mkdir -p ~/chirps-results/log-only
      cp -f ~/chirps-bench.log ~/chirps-results/log-only/chirps-bench.log 2>/dev/null || true
      tar -czf ~/chirps-results.tar.gz -C ~/chirps-results log-only
    fi' && \
    _cvm_gc compute scp "$BENCH_VM:~/chirps-results.tar.gz" "$tarball" --zone "$BENCH_ZONE" >/dev/null && \
    tar -xzf "$tarball" -C "$dest" && \
    rm -f "$tarball" && \
    echo "cvm: fetched into $dest"
  local latest_md
  latest_md="$(ls -t "$dest"/*/scoreboard.md 2>/dev/null | head -n 1 || true)"
  if [ -n "$latest_md" ]; then
    echo ""
    echo "=== ${latest_md} ==="
    cat "$latest_md"
  fi
}

cvm-delete() {
  _cvm_gc compute instances delete "$BENCH_VM" --zone "$BENCH_ZONE" --quiet >/dev/null && \
    echo "cvm: deleted $BENCH_VM"
}

cvm-all() {
  local profile="${1:-steady}"
  local order="${2:-abba}"
  cvm-up || return 1
  local rc=0
  if cvm-sync && cvm-run "$profile" "$order"; then
    cvm-wait || rc=$?
    cvm-fetch || true
  else
    rc=$?
  fi
  local del_rc=0
  cvm-delete || del_rc=$?
  [ "$rc" -ne 0 ] && return "$rc"
  return "$del_rc"
}
