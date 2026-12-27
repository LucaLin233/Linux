#!/usr/bin/env bash
set -euo pipefail

readonly ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
declare -ar SHARD_ORDER=(motd push-worker push cloudflare other)

declare -a cleanup_files=()
cleanup_files_on_exit() {
    local file
    for file in "${cleanup_files[@]}"; do
        rm -f -- "$file"
    done
}

shard_of_suite() {
    case "$1" in
        test-motd.sh) printf 'motd' ;;
        test-push-worker-registration.sh) printf 'push-worker' ;;
        test-push.sh) printf 'push' ;;
        test-cloudflare-tunnel.sh) printf 'cloudflare' ;;
        *) printf 'other' ;;
    esac
}

is_doc_path() {
    case "$1" in
        README.md|LICENSE|AGENTS.md) return 0 ;;
    esac
    return 1
}

# Map one changed path into suites; sets full=true for any unsafe or unknown path.
select_changed_path() {
    local path=$1 name
    if is_doc_path "$path"; then
        return 0
    fi
    case "$path" in
        tools/setup-motd.sh) selected[test-motd.sh]=1 ;;
        modules/system-customize.sh) selected[test-motd.sh]=1; selected[test-xanmod.sh]=1 ;;
        tools/xanmod-install.sh) selected[test-xanmod.sh]=1 ;;
        tools/push.sh) selected[test-push.sh]=1; selected[test-push-worker-registration.sh]=1 ;;
        tools/cloudflare_tunnel.sh) selected[test-cloudflare-tunnel.sh]=1 ;;
        modules/ssh-security.sh) selected[test-ssh-security.sh]=1 ;;
        modules/system-optimize.sh) selected[test-system-optimize.sh]=1 ;;
        linux_setup.sh) selected[test-linux-setup.sh]=1; selected[test-setup-exec.sh]=1 ;;
        modules/zsh-setup.sh|p10k-config.zsh) selected[test-linux-setup.sh]=1 ;;
        tests/test-*.sh)
            if [[ "$path" == tests/*/* || ! -f "$ROOT_DIR/$path" ]]; then
                full=true
            else
                name=${path#tests/}
                selected["$name"]=1
            fi ;;
        *) full=true ;;
    esac
}

enumerate_suites() {
    local LC_ALL=C
    local -n out_suites=$1
    local test_file
    out_suites=()
    for test_file in "$ROOT_DIR"/tests/test-*.sh; do
        [[ -f "$test_file" ]] || continue
        out_suites+=("$(basename "$test_file")")
    done
}

validate_plan() {
    local mode=$1
    local -n suites_ref=$2 shards_ref=$3
    local -a actual_suites=() expected_shards=()
    local -A seen_suites=() used_shards=()
    local suite shard i

    case "$mode" in
        docs)
            if (( ${#suites_ref[@]} != 0 || ${#shards_ref[@]} != 0 )); then
                printf 'Invalid plan: docs mode must have empty suites and shards.\n' >&2
                return 1
            fi
            return 0
            ;;
        selected|full) ;;
        *)
            printf 'Invalid plan mode: %s\n' "$mode" >&2
            return 1
            ;;
    esac

    enumerate_suites actual_suites
    if (( ${#actual_suites[@]} == 0 )); then
        printf 'Invalid plan: no suites found in checkout.\n' >&2
        return 1
    fi
    if (( ${#suites_ref[@]} == 0 )); then
        printf 'Invalid plan: %s mode requires suites.\n' "$mode" >&2
        return 1
    fi
    for suite in "${suites_ref[@]}"; do
        case "$suite" in
            test-*.sh) ;;
            *)
                printf 'Invalid plan: invalid suite name: %s\n' "$suite" >&2
                return 1
                ;;
        esac
        if [[ "$suite" == */* || ! -f "$ROOT_DIR/tests/$suite" ]]; then
            printf 'Invalid plan: unknown suite: %s\n' "$suite" >&2
            return 1
        fi
        if [[ -n "${seen_suites[$suite]:-}" ]]; then
            printf 'Invalid plan: duplicate suite: %s\n' "$suite" >&2
            return 1
        fi
        seen_suites["$suite"]=1
        shard=$(shard_of_suite "$suite")
        if [[ -z "$shard" ]]; then
            printf 'Invalid plan: suite has no shard: %s\n' "$suite" >&2
            return 1
        fi
        used_shards["$shard"]=1
    done

    if [[ "$mode" == full ]]; then
        if (( ${#suites_ref[@]} != ${#actual_suites[@]} )); then
            printf 'Invalid plan: full mode must include every suite.\n' >&2
            return 1
        fi
        for suite in "${actual_suites[@]}"; do
            if [[ -z "${seen_suites[$suite]:-}" ]]; then
                printf 'Invalid plan: full mode missing suite: %s\n' "$suite" >&2
                return 1
            fi
        done
    fi

    for shard in "${SHARD_ORDER[@]}"; do
        if [[ -n "${used_shards[$shard]:-}" ]]; then
            expected_shards+=("$shard")
        fi
    done
    if (( ${#shards_ref[@]} != ${#expected_shards[@]} )); then
        printf 'Invalid plan: shards do not match suites.\n' >&2
        return 1
    fi
    for i in "${!expected_shards[@]}"; do
        if [[ "${shards_ref[$i]}" != "${expected_shards[$i]}" ]]; then
            printf 'Invalid plan: shards do not match suites.\n' >&2
            return 1
        fi
    done
    return 0
}

plan_suites() {
    local event=$1 from_sha=$2 to_sha=$3
    local mode=full changes changed_count=0 non_doc_changed=false diff_ok=false
    local -A selected=()
    local full=true
    local path test_file test_name shard_name
    local -a all_suites=() chosen_suites=() plan_shards=()

    if [[ "$event" == pull_request || "$event" == push ]]; then
        if [[ -n "$from_sha" && -n "$to_sha" ]]; then
            changes=$(mktemp)
            cleanup_files+=("$changes")
            if [[ "$event" == pull_request ]]; then
                if git -C "$ROOT_DIR" diff --name-only --no-renames -z "$from_sha...$to_sha" -- > "$changes"; then
                    diff_ok=true
                fi
            else
                if git -C "$ROOT_DIR" diff --name-only --no-renames -z "$from_sha" "$to_sha" -- > "$changes"; then
                    diff_ok=true
                fi
            fi
            if [[ "$diff_ok" == true ]]; then
                if [[ "$event" == pull_request ]]; then
                    full=false
                fi
                while IFS= read -r -d '' path; do
                    changed_count=$((changed_count + 1))
                    if ! is_doc_path "$path"; then
                        non_doc_changed=true
                    fi
                    if [[ "$event" == pull_request ]]; then
                        select_changed_path "$path"
                    fi
                done < "$changes"
                if [[ "$event" == push ]]; then
                    if (( changed_count > 0 )) && [[ "$non_doc_changed" == false ]]; then
                        mode=docs
                    fi
                elif (( changed_count > 0 )) && [[ "$full" != true ]]; then
                    if [[ "$non_doc_changed" == false ]]; then
                        mode=docs
                    else
                        mode=selected
                    fi
                fi
            else
                printf 'Plan diff unavailable; using full.\n' >&2
            fi
        else
            printf 'Plan refs missing; using full.\n' >&2
        fi
    else
        printf 'Plan event missing or unsupported; using full.\n' >&2
    fi

    if [[ "$mode" == selected ]] && (( ${#selected[@]} == 0 )); then
        mode=full
    fi

    enumerate_suites all_suites

    if [[ "$mode" == full ]]; then
        chosen_suites=("${all_suites[@]}")
    elif [[ "$mode" == selected ]]; then
        local -A chosen=()
        for test_name in "${all_suites[@]}"; do
            if [[ -n "${selected[$test_name]:-}" ]]; then
                chosen["$test_name"]=1
            fi
        done
        for test_name in "${!selected[@]}"; do
            if [[ -z "${chosen[$test_name]:-}" ]]; then
                printf 'Planned suite missing from checkout: %s; using full.\n' "$test_name" >&2
                mode=full
                chosen_suites=("${all_suites[@]}")
                break
            fi
        done
        if [[ "$mode" == selected ]]; then
            for test_name in "${all_suites[@]}"; do
                if [[ -n "${chosen[$test_name]:-}" ]]; then
                    chosen_suites+=("$test_name")
                fi
            done
            if (( ${#chosen_suites[@]} == 0 )); then
                mode=full
                chosen_suites=("${all_suites[@]}")
            fi
        fi
    fi

    local -A used_shards=()
    for test_name in "${chosen_suites[@]:-}"; do
        [[ -n "$test_name" ]] || continue
        used_shards["$(shard_of_suite "$test_name")"]=1
    done
    for shard_name in "${SHARD_ORDER[@]}"; do
        if [[ -n "${used_shards[$shard_name]:-}" ]]; then
            plan_shards+=("$shard_name")
        fi
    done

    if ! validate_plan "$mode" chosen_suites plan_shards; then
        exit 2
    fi

    if ! command -v jq >/dev/null 2>&1; then
        printf 'jq is required for plan output.\n' >&2
        exit 2
    fi
    local shards_json suites_json
    if (( ${#plan_shards[@]} > 0 )); then
        shards_json=$(jq -cn --args '$ARGS.positional' "${plan_shards[@]}")
    else
        shards_json='[]'
    fi
    if (( ${#chosen_suites[@]} > 0 )); then
        suites_json=$(jq -cn --args '$ARGS.positional' "${chosen_suites[@]}")
    else
        suites_json='[]'
    fi
    printf 'mode=%s\n' "$mode"
    printf 'shards=%s\n' "$shards_json"
    printf 'suites=%s\n' "$suites_json"
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

trap cleanup_files_on_exit EXIT

if [[ "${1:-}" == plan ]]; then
    if (( $# > 4 )); then
        printf 'Usage: tests/run.sh plan [pull_request|push] [from-sha] [to-sha]\n' >&2
        exit 2
    fi
    plan_suites "${2:-}" "${3:-}" "${4:-}"
    exit 0
fi

# Positional, not exported: nested selection fixtures must still run all suites.
shard=${1:-all}
if (( $# > 1 )); then
    printf 'Usage: tests/run.sh [all|motd|push-worker|push|cloudflare|other]\n' >&2
    exit 2
fi
case "$shard" in
    all|motd|push-worker|push|cloudflare|other) ;;
    *) printf 'Invalid test shard: %s\n' "$shard" >&2; exit 2 ;;
esac

declare -A selected=()
full=true
planned_selection=false
if [[ -n "${TEST_SELECTED_SUITES+x}" ]]; then
    planned_selection=true
    full=false
    if [[ -z "${TEST_SELECTED_SUITES//[[:space:]]/}" ]]; then
        printf 'TEST_SELECTED_SUITES is empty; refusing to run.\n' >&2
        exit 2
    fi
    if ! command -v jq >/dev/null 2>&1; then
        printf 'jq is required for TEST_SELECTED_SUITES.\n' >&2
        exit 2
    fi
    if ! jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and length > 0) and ((unique | length) == length)' \
        <<< "$TEST_SELECTED_SUITES" >/dev/null 2>&1; then
        printf 'TEST_SELECTED_SUITES must be a non-empty, duplicate-free JSON string array.\n' >&2
        exit 2
    fi
    suites_file=$(mktemp)
    cleanup_files+=("$suites_file")
    jq -j '.[] | . + "\u0000"' <<< "$TEST_SELECTED_SUITES" > "$suites_file"
    while IFS= read -r -d '' suite_name; do
        if [[ "$suite_name" != test-*.sh || "$suite_name" == */* || ! -f "$ROOT_DIR/tests/$suite_name" ]]; then
            printf 'TEST_SELECTED_SUITES contains an invalid or missing suite: %s\n' "$suite_name" >&2
            exit 2
        fi
        selected["$suite_name"]=1
    done < "$suites_file"
    unset TEST_SELECTED_SUITES
elif [[ -n "${TEST_BASE_SHA:-}" && -n "${TEST_HEAD_SHA:-}" ]]; then
    changes=$(mktemp)
    cleanup_files+=("$changes")
    if git -C "$ROOT_DIR" diff --name-only --no-renames -z "$TEST_BASE_SHA...$TEST_HEAD_SHA" -- > "$changes"; then
        full=false
        while IFS= read -r -d '' path; do
            select_changed_path "$path"
        done < "$changes"
    else
        printf 'Selection unavailable; running all suites.\n' >&2
    fi
fi
printf 'Test selection: full=%s\n' "$full"

plan=()
all_suites=()
enumerate_suites all_suites
for test_name in "${all_suites[@]}"; do
    test_file="$ROOT_DIR/tests/$test_name"
    if [[ "$full" != true && -z "${selected[${test_name}]:-}" ]]; then
        printf 'SKIP: %s (unaffected by PR diff)\n' "$test_name"
        continue
    fi
    # One suite per heavy family so CI can schedule them independently; every
    # other suite shares `other`.
    suite_shard=$(shard_of_suite "$test_name")
    if [[ "$shard" != all && "$shard" != "$suite_shard" ]]; then
        printf 'SKIP: %s (assigned to %s shard)\n' "$test_name" "$suite_shard"
        continue
    fi
    plan+=("$test_file")
done

if [[ "$planned_selection" == true && "$full" != true && ${#plan[@]} -eq 0 ]]; then
    printf 'No planned suites belong to shard %s.\n' "$shard" >&2
    exit 1
fi

run_suite() {
    local test_file=$1 test_name started status elapsed
    test_name=$(basename "$test_file")
    started=$SECONDS
    printf '\n==> %s\n' "$test_name"
    # Keep the child shell standalone: an if/|| wrapper can change errexit behavior.
    # Nested fixtures re-enter this script, so neither setting may leak to them.
    set +e
    bash "$test_file"
    status=$?
    set -e
    elapsed=$((SECONDS - started))
    printf 'TIMING: %s elapsed=%ss exit=%s\n' "$test_name" "$elapsed" "$status"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        printf -- '- `%s`: %ss, exit %s\n' "$test_name" "$elapsed" "$status" >> "$GITHUB_STEP_SUMMARY"
    fi
    return "$status"
}

for test_file in "${plan[@]:-}"; do
    [[ -n "$test_file" ]] || continue
    run_suite "$test_file" || exit "$?"
done

printf '\nAll selected shell tests passed.\n'
