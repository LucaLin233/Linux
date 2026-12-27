#!/usr/bin/env bash
set -euo pipefail

readonly ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }

grep -Fq '只读规划' "$ROOT_DIR/README.md" || fail "README omits read-only XanMod planning"
pass "README documents read-only planning before authorization"
grep -Fq 'root:root' "$ROOT_DIR/README.md" || fail "README omits production owner requirements"
pass "README documents production owner requirements"
grep -Fq 'SIGKILL' "$ROOT_DIR/README.md" || fail "README omits unhandleable SIGKILL risk"
pass "README documents SIGKILL limitation"
grep -Fq '不会自动卸载任何内核包' "$ROOT_DIR/README.md" || fail "README omits partial install warning"
pass "README documents no automatic kernel removal"
