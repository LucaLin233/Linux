#!/usr/bin/env bash
set -euo pipefail
# Inert fixtures only: verify partitioning without running production suites.
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
mkdir -p "$TEMP_DIR/tests" "$TEMP_DIR/bin"
cp "$ROOT_DIR/tests/run.sh" "$TEMP_DIR/tests/run.sh"
export CAPTURE="$TEMP_DIR/capture" GITHUB_STEP_SUMMARY="$TEMP_DIR/summary"
unset TEST_BASE_SHA TEST_HEAD_SHA TEST_SELECTED_SUITES
for name in cloudflare-tunnel motd push push-worker-registration new-suite; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s" >> "$CAPTURE"\n' "test-$name.sh" > "$TEMP_DIR/tests/test-$name.sh"
done
check() {
    local expected=$1
    shift
    : > "$CAPTURE"
    bash "$TEMP_DIR/tests/run.sh" "$@" > "$TEMP_DIR/output" 2>&1
    [[ "$(cat "$CAPTURE")" == "$expected" ]] || { cat "$TEMP_DIR/output"; exit 1; }
}
all=$'test-cloudflare-tunnel.sh\ntest-motd.sh\ntest-new-suite.sh\ntest-push-worker-registration.sh\ntest-push.sh'
check "$all"
check "$all" all
check test-motd.sh motd
check test-push-worker-registration.sh push-worker
check test-push.sh push
check test-cloudflare-tunnel.sh cloudflare
check test-new-suite.sh other
# Every current and future suite belongs to exactly one shard.
: > "$TEMP_DIR/union"
for shard in motd push-worker push cloudflare other; do
    : > "$CAPTURE"
    bash "$TEMP_DIR/tests/run.sh" "$shard" > "$TEMP_DIR/output" 2>&1
    cat "$CAPTURE" >> "$TEMP_DIR/union"
done
[[ "$(LC_ALL=C sort "$TEMP_DIR/union")" == "$all" ]]
for args in invalid extra; do
    : > "$CAPTURE"
    rc=0
    if [[ "$args" == extra ]]; then
        bash "$TEMP_DIR/tests/run.sh" all extra > "$TEMP_DIR/output" 2>&1 || rc=$?
    else
        bash "$TEMP_DIR/tests/run.sh" invalid > "$TEMP_DIR/output" 2>&1 || rc=$?
    fi
    [[ "$rc" == 2 && ! -s "$CAPTURE" ]]
done
# PR selection intersects the shard; unavailable history still covers all shards.
cat > "$TEMP_DIR/bin/git" <<'STUB'
#!/usr/bin/env bash
[[ "${DIFF_FAIL:-0}" == 0 ]] || exit 1
printf 'tools/push.sh\0'
STUB
chmod +x "$TEMP_DIR/bin/git"
ORIGINAL_PATH=$PATH
export PATH="$TEMP_DIR/bin:$PATH" TEST_BASE_SHA=base TEST_HEAD_SHA=head
check '' motd
check '' cloudflare
check '' other
check test-push.sh push
check test-push-worker-registration.sh push-worker
DIFF_FAIL=1 check test-motd.sh motd
DIFF_FAIL=1 check test-new-suite.sh other
# plan output and selected execution agree without a second diff.
plan_output=$(bash "$TEMP_DIR/tests/run.sh" plan pull_request base head 2>/dev/null)
plan_shards=$(printf '%s\n' "$plan_output" | sed -n 's/^shards=//p')
plan_suites=$(printf '%s\n' "$plan_output" | sed -n 's/^suites=//p')
[[ "$plan_shards" == '["push-worker","push"]' ]] || { printf '%s\n' "$plan_output"; exit 1; }
[[ "$plan_suites" == '["test-push-worker-registration.sh","test-push.sh"]' ]] || { printf '%s\n' "$plan_output"; exit 1; }
(
    # shellcheck source=/dev/null
    source "$TEMP_DIR/tests/run.sh"
    legal_suites=(test-cloudflare-tunnel.sh test-push.sh)
    legal_shards=(push cloudflare)
    validate_plan selected legal_suites legal_shards || exit 1
    missing_shard_shards=(push)
    if validate_plan selected legal_suites missing_shard_shards >/dev/null 2>&1; then
        printf 'validate_plan accepted missing shard.\n' >&2
        exit 1
    fi
    fake_full_suites=(test-cloudflare-tunnel.sh)
    fake_full_shards=(cloudflare)
    if validate_plan full fake_full_suites fake_full_shards >/dev/null 2>&1; then
        printf 'validate_plan accepted partial full plan.\n' >&2
        exit 1
    fi
)
: > "$CAPTURE"
DIFF_FAIL=1 TEST_SELECTED_SUITES=$plan_suites bash "$TEMP_DIR/tests/run.sh" push-worker > "$TEMP_DIR/output" 2>&1
[[ "$(cat "$CAPTURE")" == test-push-worker-registration.sh ]] || { cat "$TEMP_DIR/output"; exit 1; }
: > "$CAPTURE"
DIFF_FAIL=1 TEST_SELECTED_SUITES=$plan_suites bash "$TEMP_DIR/tests/run.sh" push > "$TEMP_DIR/output" 2>&1
[[ "$(cat "$CAPTURE")" == test-push.sh ]] || { cat "$TEMP_DIR/output"; exit 1; }
for shard in motd cloudflare other; do
    : > "$CAPTURE"
    rc=0
    DIFF_FAIL=1 TEST_SELECTED_SUITES=$plan_suites bash "$TEMP_DIR/tests/run.sh" "$shard" > "$TEMP_DIR/output" 2>&1 || rc=$?
    [[ "$rc" == 1 && ! -s "$CAPTURE" ]] || { cat "$TEMP_DIR/output"; exit 1; }
done
# Child errexit and failure propagation must survive sharding.
printf '#!/usr/bin/env bash\nset -e\nfalse\nprintf unexpected >> "$CAPTURE"\n' > "$TEMP_DIR/tests/test-push-worker-registration.sh"
: > "$CAPTURE"
rc=0
bash "$TEMP_DIR/tests/run.sh" push-worker > "$TEMP_DIR/output" 2>&1 || rc=$?
[[ "$rc" == 1 && ! -s "$CAPTURE" ]]
grep -q 'exit=1' "$TEMP_DIR/output"
printf 'All shard fixture tests passed.\n'
