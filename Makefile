# Chirps benchmark companion app in pure axum_dsl (SQLite WAL baseline & MySQL 8.4).
# The compiler is the sibling project ../axum_dsl.

.PHONY: check check-sqlite dsl-check build build-release schema-check e2e seed loc test-score head-to-head-check \
        dsl-check-mysql build-mysql build-mysql-release schema-check-mysql build-mysql-projected \
        bench-vm-up bench-vm-sync bench-vm-run bench-vm-status bench-vm-logs bench-vm-wait \
        bench-vm-fetch bench-vm-delete bench-vm-all bench-vm-smoke bench-vm-steady bench-vm-ramp

AXUM_DSL ?= ruby ../axum_dsl/exe/axum_dsl
OUT ?= /tmp/chirps_axum_dsl_out
OUT_MYSQL ?= /tmp/chirps_axum_dsl_mysql_out
DATABASE_PATH ?= chirps.sqlite3

export CARGO_TARGET_DIR := $(if $(AXUM_TARGET_DIR),$(AXUM_TARGET_DIR),/tmp/chirps_axum_dsl_target)
RUSTFLAGS ?= -Dwarnings
export RUSTFLAGS

dsl-check:
	$(AXUM_DSL) check config/application.rbst

build:
	$(AXUM_DSL) build config/application.rbst -o $(OUT)

build-release:
	$(AXUM_DSL) build config/application.rbst -o $(OUT) --release

schema-check:
	$(AXUM_DSL) schema-check config/application.rbst -o $(OUT)

seed:
	python3 -c 'import glob, sqlite3, sys; conn = sqlite3.connect(sys.argv[1]); [conn.executescript(open(p, encoding="utf-8").read()) for p in sorted(glob.glob("db/migrate/*.sql")) + ["db/seed.sql"]]; conn.close()' "$(DATABASE_PATH)"

e2e:
	bash test/e2e.sh $(OUT)

test-score:
	ruby test/test_score.rb

head-to-head-check:
	bash -n bench/head_to_head.sh && bash -n bench/bench_vm.sh && bash bench/head_to_head.sh --dry-run >/dev/null && ruby -ryaml -e 'YAML.load_file("docker-compose.mysql.yml"); YAML.load_file("docker-compose.head_to_head.yml")' && ruby test/test_score.rb

check: dsl-check head-to-head-check test-score

check-sqlite: dsl-check build schema-check e2e test-score

# Backwards-compatible aliases pointing at the single consolidated config/application.rbst (MySQL default)
dsl-check-mysql: dsl-check

build-mysql:
	$(AXUM_DSL) build config/application.rbst -o $(OUT_MYSQL)

build-mysql-release:
	$(AXUM_DSL) build config/application.rbst -o $(OUT_MYSQL) --release

schema-check-mysql:
	$(AXUM_DSL) schema-check config/application.rbst -o $(OUT_MYSQL)

build-mysql-projected:
	ruby ../axum_dsl/bin/vet_lock
	$(MAKE) build-mysql

loc:
	@wc -l config/application.rbst db/schema.rb db/migrate/*.sql db/seed.sql db/seed_mysql.sql

# GCP VM head-to-head helpers (mirrors campfire_axum_dsl/test/bench_vm.sh; requires authenticated gcloud).
BENCH_VM_SH := $(CURDIR)/bench/bench_vm.sh
BENCH_PROFILE ?= steady
BENCH_ORDER ?= abba

bench-vm-up:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-up'

bench-vm-sync:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-sync'

bench-vm-run:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-run "$(BENCH_PROFILE)" "$(BENCH_ORDER)"'

bench-vm-status:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-status'

bench-vm-logs:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-logs'

bench-vm-wait:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-wait'

bench-vm-fetch:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-fetch'

bench-vm-delete:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-delete'

bench-vm-all:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-all "$(BENCH_PROFILE)" "$(BENCH_ORDER)"'

bench-vm-smoke:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-all smoke ab'

bench-vm-steady:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-all steady abba'

bench-vm-ramp:
	@bash -c 'source "$(BENCH_VM_SH)"; cvm-all ramp abba'
