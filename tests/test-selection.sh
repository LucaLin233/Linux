#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT
mkdir -p "$TEMP_DIR/tests" "$TEMP_DIR/bin"
cp "$ROOT_DIR/tests/run.sh" "$TEMP_DIR/tests/run.sh"
# Only stub suites run here; never invoke production scripts or the real suite.
for name in cloudflare-tunnel linux-setup motd push-worker-registration push setup-exec ssh-security xanmod; do
    printf '#!/usr/bin/env bash\nset -euo pipefail\nprintf "%%s\\n" "%s" >> "$CAPTURE"\n' "test-$name.sh" > "$TEMP_DIR/tests/test-$name.sh"
done
cat > "$TEMP_DIR/bin/git" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
    *"--no-renames -z base...head --"*) [[ "${DIFF_MODE:-pull_request}" == pull_request ]] || exit 91 ;;
    *"--no-renames -z before after --"*) [[ "${DIFF_MODE:-pull_request}" == push ]] || exit 92 ;;
    *) exit 90 ;;
esac
[[ "${DIFF_FAIL:-0}" == 0 ]] || exit 1
cat "$CHANGES"
STUB
chmod +x "$TEMP_DIR/bin/git"
export PATH="$TEMP_DIR/bin:$PATH"
export CAPTURE="$TEMP_DIR/capture" CHANGES="$TEMP_DIR/changes"
export GITHUB_STEP_SUMMARY="$TEMP_DIR/summary"
export TEST_BASE_SHA=base TEST_HEAD_SHA=head DIFF_FAIL=0
unset TEST_SELECTED_SUITES
all=$(printf 'test-%s.sh\n' cloudflare-tunnel linux-setup motd push-worker-registration push setup-exec ssh-security xanmod)
check() {
    local expected=$1 actual
    shift
    : > "$CHANGES"; : > "$CAPTURE"; : > "$GITHUB_STEP_SUMMARY"
    if (( $# )); then printf '%s\0' "$@" > "$CHANGES"; fi
    bash "$TEMP_DIR/tests/run.sh" > "$TEMP_DIR/output" 2>&1
    actual=$(cat "$CAPTURE")
    [[ "$actual" == "$expected" ]] || { cat "$TEMP_DIR/output"; printf 'Unexpected selection: %s\n' "$actual" >&2; exit 1; }
}
plan_check() {
    local event=$1 expected_mode=$2 expected_shards=$3 expected_suites=$4
    shift 4
    : > "$CHANGES"
    if (( $# )); then printf '%s\0' "$@" > "$CHANGES"; fi
    local from=base to=head
    if [[ "$event" == push ]]; then from=before; to=after; fi
    DIFF_MODE=$event bash "$TEMP_DIR/tests/run.sh" plan "$event" "$from" "$to" > "$TEMP_DIR/plan" 2>&1
    grep -Fxq "mode=$expected_mode" "$TEMP_DIR/plan" || { cat "$TEMP_DIR/plan"; exit 1; }
    grep -Fxq "shards=$expected_shards" "$TEMP_DIR/plan" || { cat "$TEMP_DIR/plan"; exit 1; }
    grep -Fxq "suites=$expected_suites" "$TEMP_DIR/plan" || { cat "$TEMP_DIR/plan"; exit 1; }
}
check test-motd.sh tools/setup-motd.sh
check $'test-motd.sh\ntest-xanmod.sh' modules/system-customize.sh
check $'test-push-worker-registration.sh\ntest-push.sh' tools/push.sh
check test-cloudflare-tunnel.sh tools/cloudflare_tunnel.sh
check test-ssh-security.sh modules/ssh-security.sh
check test-linux-setup.sh modules/zsh-setup.sh p10k-config.zsh
check $'test-linux-setup.sh\ntest-setup-exec.sh' linux_setup.sh
check test-xanmod.sh tools/xanmod-install.sh
check $'test-motd.sh\ntest-ssh-security.sh' tools/setup-motd.sh modules/ssh-security.sh
check test-motd.sh tests/test-motd.sh
check "" README.md LICENSE
check "" AGENTS.md
check $'test-push-worker-registration.sh\ntest-push.sh' AGENTS.md tools/push.sh
check ""
check "$all" tests/run.sh
check "$all" .github/workflows/shell-tests.yml
check "$all" tests/test-deleted.sh
check "$all" tools/setup-motd.sh tools/renamed-motd.sh
check "$all" $'unknown file\nwith newline.sh'
DIFF_FAIL=1 check "$all" README.md
TEST_BASE_SHA= TEST_HEAD_SHA= check "$all" README.md
# plan mode: docs/selected/full, both PR and main push endpoints.
all_shards='["motd","push-worker","push","cloudflare","other"]'
all_suites='["test-cloudflare-tunnel.sh","test-linux-setup.sh","test-motd.sh","test-push-worker-registration.sh","test-push.sh","test-setup-exec.sh","test-ssh-security.sh","test-xanmod.sh"]'
plan_check pull_request docs '[]' '[]' README.md LICENSE AGENTS.md
plan_check pull_request selected '["push-worker","push"]' '["test-push-worker-registration.sh","test-push.sh"]' AGENTS.md tools/push.sh
plan_check pull_request selected '["motd","other"]' '["test-motd.sh","test-xanmod.sh"]' modules/system-customize.sh
plan_check pull_request full "$all_shards" "$all_suites" tests/test-deleted.sh
plan_check pull_request full "$all_shards" "$all_suites" tests/nested/test-motd.sh
plan_check pull_request full "$all_shards" "$all_suites" tools/unknown.sh
plan_check pull_request full "$all_shards" "$all_suites"
DIFF_FAIL=1 plan_check pull_request full "$all_shards" "$all_suites" README.md
plan_check push docs '[]' '[]' README.md LICENSE AGENTS.md
plan_check push full "$all_shards" "$all_suites" tools/push.sh
DIFF_FAIL=1 plan_check push full "$all_shards" "$all_suites" README.md
# Explicit plan suites: invalid input fails closed instead of running all suites.
for bad in '' 'not-json' '[]' '["test-motd.sh","test-motd.sh"]' '["../test-motd.sh"]' '["test-missing.sh"]'; do
    : > "$CAPTURE"
    rc=0
    TEST_SELECTED_SUITES=$bad bash "$TEMP_DIR/tests/run.sh" motd > "$TEMP_DIR/output" 2>&1 || rc=$?
    [[ "$rc" == 2 && ! -s "$CAPTURE" ]] || { cat "$TEMP_DIR/output"; printf 'Invalid plan input accepted: %s\n' "$bad" >&2; exit 1; }
done
TEST_HEAD_SHA= check "$all" README.md
# A failed child must keep its own errexit and stop later suites.
printf '#!/usr/bin/env bash\nset -euo pipefail\nfalse\nprintf "unexpected\\n" >> "$CAPTURE"\n' > "$TEMP_DIR/tests/test-cloudflare-tunnel.sh"
: > "$CAPTURE"
DIFF_FAIL=1
rc=0
bash "$TEMP_DIR/tests/run.sh" > "$TEMP_DIR/output" 2>&1 || rc=$?
[[ "$rc" == 1 && ! -s "$CAPTURE" ]] || { cat "$TEMP_DIR/output"; exit 1; }
grep -q "exit=1" "$TEMP_DIR/output"
grep -q "exit 1" "$GITHUB_STEP_SUMMARY"
printf 'All selection fixture tests passed.\n'
