#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.."&&pwd);
readonly ROOT_DIR
# 颜色断言必须与宿主环境无关：固定终端能力，无色分支单独显式测试。
unset NO_COLOR
export TERM=xterm-256color
TEST_DIR=$(mktemp -d);
readonly TEST_DIR
fail(){ echo "FAIL: $*" >&2;
exit 1;
};
pass(){ echo "PASS: $*";
};
assert_eq(){ [[ "$1" == "$2" ]]||fail "$3: $1 != $2";
pass "$3";
};
assert_fail(){ local l="$1";
shift;
if "$@";
then fail "$l";
fi;
pass "$l";
}
extract_payload(){ awk '/install -m 0755 \/dev\/stdin .*<<.SCRIPT./{c=1;next}c&&$0=="SCRIPT"{exit}c{print}' "$1";
}
load_motd() {
    . "$ROOT_DIR/tools/setup-motd.sh"
}

create_fixture(){ local r="$1" e
 e="$r/e";
e+="tc";
mkdir -m700 "$r" "$e" "$e/update-motd.d" "$r/lock";
printf original>"$e/motd";
chmod 640 "$e/motd";
printf issue>"$e/issue";
chmod 644 "$e/issue";
printf old>"$e/update-motd.d/00-custom-welcome";
chmod 700 "$e/update-motd.d/00-custom-welcome";
printf uname>"$e/update-motd.d/10-uname";
chmod 754 "$e/update-motd.d/10-uname";
}
export_paths(){ local r="$1" e
 e="$r/e";
e+="tc";
export MOTD_TEST_MODE=1 MOTD_ETC_ROOT="$e" MOTD_STATE_DIR="$r/state" MOTD_LOCK_FILE="$r/lock/motd.lock" MOTD_TRANSACTION_PARENT="$r/state/transactions";
}
target_hash(){ local r="$1" e p
 e="$r/e";
e+="tc";
for p in "$e/motd" "$e/issue" "$e/issue.net" "$e/update-motd.d/00-custom-welcome" "$e/update-motd.d/10-uname" "$e/update-motd.d/50-motd-news";
do if [[ -L "$p" ]];
then echo "L|$p|$(readlink "$p")";
elif [[ -f "$p" ]];
then echo "F|$p|$(stat -c %u:%g:%a "$p")|$(sha256sum "$p"|awk '{print $1}')";
elif [[ ! -e "$p" ]];
then echo "A|$p";
else echo "O|$p|$(stat -c %F "$p")";
fi;
done;
}
create_legacy(){ printf legacy>"$MOTD_ETC_ROOT/motd.initial-backup";
: >"$MOTD_ETC_ROOT/issue.initial-absent";
printf net>"$MOTD_ETC_ROOT/issue.net.initial-backup";
: >"$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome.initial-unknown";
printf uname>"$MOTD_ETC_ROOT/update-motd.d/10-uname.initial-backup";
: >"$MOTD_ETC_ROOT/update-motd.d/50-motd-news.initial-absent";
}
cat >"$TEST_DIR/sig.sh"<<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
trap - HUP INT TERM
. "$1";
hit=false
send(){ [[ $hit == false ]]||return;
hit=true;
kill -"$SIGNAL_NAME" "$BASHPID";
}
motd_snapshot_capture_hook(){ [[ $PHASE == snapshot-building&&$1 == issue ]]&&send;
return 0;
}
motd_transaction_phase_hook(){ [[ $PHASE == snapshot-commit&&$1 == snapshot-commit ]]&&send;
return 0;
}
motd_snapshot_commit_hook(){ [[ $PHASE == snapshot-publish&&$1 == initial&&$3 == pointer ]]&&send;
return 0;
}
motd_target_commit_hook(){ case "$PHASE:$1:$2" in install-first:install:motd|install-middle:install:issue_net|restore-first:restore:motd|restore-middle:restore:issue_net)send;;
esac;
return 0;
}
case $PHASE in restore-*)motd_run_locked_operation restore previous;;
*)motd_run_locked_operation install;;
esac
CHILD
chmod 700 "$TEST_DIR/sig.sh"
state_fingerprint() {
    local root="$1" path
    [[ -d "$root" ]] || { printf 'absent\n'; return; }
    while IFS= read -r path; do
        if [[ -L "$path" ]]; then printf 'L|%s|%s\n' "${path#$root/}" "$(readlink "$path")"
        elif [[ -f "$path" ]]; then printf 'F|%s|%s|%s\n' "${path#$root/}" "$(stat -c %u:%g:%a "$path")" "$(sha256sum "$path" | awk '{print $1}')"
        elif [[ -d "$path" ]]; then printf 'D|%s|%s\n' "${path#$root/}" "$(stat -c %u:%g:%a "$path")"
        fi
    done < <(find "$root" -mindepth 1 -print | sort)
}

generation_count() {
    local directory="$1"
    [[ -d "$directory" ]] || { printf '0\n'; return; }
    find "$directory" -mindepth 1 -maxdepth 1 -type d ! -name '.*.stage' | wc -l
}

assert_no_motd_residue() {
    local root="$1" residue
    residue=$(find "$root" -name '.linux-setup-motd.*' -o -name '.*.pointer.*' -o -name '.pending.*' -o -name '.*.stage' 2>/dev/null)
    [[ -z "$residue" ]] || fail "unexpected MOTD residue: $residue"
    if [[ -d "$root/state/transactions" ]]; then [[ -z "$(find "$root/state/transactions" -mindepth 1 -print -quit)" ]] || fail "transaction residue remains"; fi
}

create_complete_legacy_scope() {
    local scope="$1" prefix
    cp -a "$MOTD_ETC_ROOT/motd" "$MOTD_ETC_ROOT/motd.${scope}-backup"
    cp -a "$MOTD_ETC_ROOT/issue" "$MOTD_ETC_ROOT/issue.${scope}-backup"
    : > "$MOTD_ETC_ROOT/issue.net.${scope}-absent"; chmod 0600 "$MOTD_ETC_ROOT/issue.net.${scope}-absent"
    cp -a "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome" "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome.${scope}-backup"
    cp -a "$MOTD_ETC_ROOT/update-motd.d/10-uname" "$MOTD_ETC_ROOT/update-motd.d/10-uname.${scope}-backup"
    : > "$MOTD_ETC_ROOT/update-motd.d/50-motd-news.${scope}-absent"; chmod 0600 "$MOTD_ETC_ROOT/update-motd.d/50-motd-news.${scope}-absent"
}
cat > "$TEST_DIR/pointer-signal-child.sh" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
trap - HUP INT TERM
. "$1"
motd_snapshot_commit_hook() {
    if [[ "$1" == previous && "$3" == pointer ]]; then kill -"$SIGNAL_NAME" "$BASHPID"; fi
}
motd_run_locked_operation install
CHILD
chmod 0700 "$TEST_DIR/pointer-signal-child.sh"
cat > "$TEST_DIR/kill-pending-child.sh" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
. "$1"
motd_transaction_phase_hook() { [[ "$1" == pending-active ]] && kill -KILL "$BASHPID"; return 0; }
motd_run_locked_operation install
CHILD
cat > "$TEST_DIR/kill-previous-pointer-child.sh" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
. "$1"
motd_snapshot_commit_hook() { [[ "$1" == previous && "$3" == pointer ]] && kill -KILL "$BASHPID"; return 0; }
motd_run_locked_operation install
CHILD
chmod 0700 "$TEST_DIR/kill-pending-child.sh" "$TEST_DIR/kill-previous-pointer-child.sh"
cat > "$TEST_DIR/sigkill-child.sh" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
. "$1"
motd_transaction_phase_hook() {
    [[ "$1" == "$KILL_PHASE" ]] && kill -KILL "$BASHPID"
    return 0
}
motd_run_locked_operation install
CHILD
chmod 0700 "$TEST_DIR/sigkill-child.sh"
cat > "$TEST_DIR/building-signal-child.sh" <<'CHILD'
#!/usr/bin/env bash
set -euo pipefail
trap - HUP INT TERM
. "$1"
send_building_signal() { kill -"$SIGNAL_NAME" "$BASHPID"; }
motd_transaction_phase_hook() {
    case "$FAIL_PHASE:$1" in
        transaction-snapshot-building:transaction-snapshot-building|snapshot-commit:snapshot-commit|transaction-final-move:transaction-final-move) send_building_signal ;;
    esac
    return 0
}
motd_snapshot_capture_hook() {
    [[ "$MOTD_TRANSACTION_LIFECYCLE" == building ]] || return 0
    case "$FAIL_PHASE:$1" in capture-motd:motd|capture-issue_net:issue_net|capture-motd_news:motd_news) send_building_signal ;; esac
    return 0
}
motd_run_locked_operation install
CHILD
chmod 0700 "$TEST_DIR/building-signal-child.sh"
run_rollback_damage_cases() {
    local rollback_impl=$1 rollback_damage root
    for rollback_damage in motd-content issue-mode custom-inode absent-regular absent-symlink absent-fifo symlink-target; do
    (
        root="$TEST_DIR/rollback-final-$rollback_impl-$rollback_damage"; create_fixture "$root"; export_paths "$root"
        if [[ "$rollback_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
        motd_run_locked_operation install
        case "$rollback_damage" in
            motd-content) printf 'pre-run-motd\n' > "$MOTD_ETC_ROOT/motd" ;;
            issue-mode) chmod 0600 "$MOTD_ETC_ROOT/issue" ;;
            custom-inode) printf 'pre-run-custom\n' > "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"; chmod 0700 "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome" ;;
            absent-regular|absent-symlink|absent-fifo) rm -f "$MOTD_ETC_ROOT/update-motd.d/50-motd-news" ;;
            symlink-target) rm -f "$MOTD_ETC_ROOT/update-motd.d/10-uname"; ln -s "$root/original-link" "$MOTD_ETC_ROOT/update-motd.d/10-uname" ;;
        esac
        before=$(target_hash "$root")
        before_pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"
        motd_target_commit_hook() { [[ "$2" != issue_net ]]; }
        motd_rollback_hook() {
            local id="$1" path target
            [[ "$id" == motd_news ]] || return 0
            case "$rollback_damage" in
                motd-content) printf 'rollback-corrupt\n' > "$MOTD_ETC_ROOT/motd" ;;
                issue-mode) chmod 0777 "$MOTD_ETC_ROOT/issue" ;;
                custom-inode)
                    path="$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"
                    cp "$path" "${path}.replacement"; chmod 0700 "${path}.replacement"; mv -Tf "${path}.replacement" "$path"
                    ;;
                absent-regular|absent-symlink|absent-fifo)
                    ROLLBACK_RECREATE_TARGET="$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
                    rm() {
                        local status
                        command rm "$@"; status=$?; unset -f rm
                        case "$rollback_damage" in
                            absent-regular) printf recreated > "$ROLLBACK_RECREATE_TARGET"; chmod 0755 "$ROLLBACK_RECREATE_TARGET" ;;
                            absent-symlink) ln -s "$root/recreated-link" "$ROLLBACK_RECREATE_TARGET" ;;
                            absent-fifo) mkfifo "$ROLLBACK_RECREATE_TARGET" ;;
                        esac
                        return "$status"
                    }
                    ;;
                symlink-target) rm -f "$MOTD_ETC_ROOT/update-motd.d/10-uname"; ln -s "$root/changed-link" "$MOTD_ETC_ROOT/update-motd.d/10-uname" ;;
            esac
            return 0
        }
        assert_fail "$rollback_impl rollback final group rejects $rollback_damage" motd_run_locked_operation install
        [[ -e "$MOTD_STATE_DIR/pending" ]] || fail "$rollback_impl rollback $rollback_damage lost pending"
        transaction=$(cat "$MOTD_STATE_DIR/pending")
        journal="$MOTD_TRANSACTION_PARENT/$transaction/journal"
        grep -Fxq 'phase=active' "$journal" || fail "$rollback_impl rollback $rollback_damage journal not active"
        [[ -d "$MOTD_TRANSACTION_PARENT/$transaction/rollback" ]] || fail "$rollback_impl rollback $rollback_damage lost rollback snapshot"
        pass "$rollback_impl rollback $rollback_damage preserves active recovery evidence"
        motd_target_commit_hook() { :; }; motd_rollback_hook() { :; }
        motd_take_lock; motd_reconcile_state; motd_release_lock
        assert_eq "$before" "$(target_hash "$root")" "$rollback_impl rollback $rollback_damage retry restores targets"
        assert_eq "$before_pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "$rollback_impl rollback $rollback_damage retry restores pointers"
        [[ ! -e "$MOTD_STATE_DIR/pending" && -z "$(find "$MOTD_TRANSACTION_PARENT" -mindepth 1 -print -quit)" ]] || fail "$rollback_impl rollback $rollback_damage retry left journal"
        assert_no_motd_residue "$root"; assert_eq 2 "$(generation_count "$MOTD_STATE_DIR/generations")" "$rollback_impl rollback $rollback_damage retry keeps bounded generations"
        motd_take_lock; motd_release_lock
    )
    done
}

extract_payload "$ROOT_DIR/tools/setup-motd.sh">"$TEST_DIR/t";
extract_payload "$ROOT_DIR/modules/system-customize.sh">"$TEST_DIR/m";
cmp -s "$TEST_DIR/t" "$TEST_DIR/m"||fail payload;
pass "MOTD payloads stay identical";
assert_eq 1e1a2987751cbaa3fca0697e20f5bb9c16dad13fb28a61bf1540807fc67ac2b8 "$(sha256sum "$TEST_DIR/t"|awk '{print $1}')" "payload hash"
# 固定版式断言按显式 80 列跑，避免宿主长主机名/云内核在 40 列兜底里自然折行后误失败。
payload_output=$(COLUMNS=80 bash "$TEST_DIR/t" | sed -E $'s/\033\\[[0-9;]*m//g' | sed 's/[[:space:]]*$//');
payload_lines=$(printf '%s\n' "$payload_output" | sed '/^$/d');
assert_eq "┃ 欢迎登录 $(hostname)" "$(printf '%s\n' "$payload_lines" | sed -n '1p')" "payload welcome line";
assert_eq '┃ 今天想做点什么？' "$(printf '%s\n' "$payload_lines" | sed -n '2p')" "payload prompt line";
assert_eq "$(printf '━%.0s' {1..38})" "$(printf '%s\n' "$payload_lines" | sed -n '3p')" "payload hero divider";
assert_eq '系统,运行,CPU,负载,内存,根盘,内核' "$(printf '%s\n' "$payload_lines" | sed -n '4,10p' | awk '{printf "%s%s", sep, $1; sep=","}')" "payload info order";
assert_eq 10 "$(printf '%s\n' "$payload_lines" | wc -l)" "payload panel line count";
! COLUMNS=80 bash "$TEST_DIR/t" | grep -qF $'\033[48;' || fail "payload must not paint a background";
raw_title=$(COLUMNS=80 bash "$TEST_DIR/t" | sed '/^$/d' | sed -n '1p');
[[ "$raw_title" == *$'\033[0m' ]] || fail "payload title must end with a full reset";
[[ "$raw_title" != *$'\033[39m' ]] || fail "payload title must not end with foreground-only reset";
pass "payload uses no background fill";
# 进度条位于百分号后的一段空白之后；用字面量与 Bash 参数扩展取条，
# 不用 sed/[[ =~ ]] 的 Unicode 字符类——C locale 下它们按字节处理会错判。
bar_text(){ local rest; [[ "$1" == *%* ]] || return 0; rest=${1##*%}; rest=${rest#"${rest%%[! ]*}"}; printf '%s' "$rest"; }
bar_bytes(){ printf '%s' "$1" | LC_ALL=C wc -c; }
bar_cells(){ local bar n; bar=$(bar_text "$1"); n=$(bar_bytes "$bar"); printf '%s' $((n / 3)); }
bar_filled(){ local bar n track; bar=$(bar_text "$1"); n=$(bar_bytes "$bar"); track=$(bar_bytes "${bar//█/}"); printf '%s' $(((n - track) / 3)); }
bar_valid(){ local bar rest; bar=$(bar_text "$1"); rest=${bar//█/}; rest=${rest//━/}; [[ -z "$rest" ]] && (( $(bar_bytes "$bar") % 3 == 0 )); }
mem_line=$(printf '%s\n' "$payload_lines" | sed -n '8p');
disk_line=$(printf '%s\n' "$payload_lines" | sed -n '9p');
assert_eq 6 "$(bar_cells "$mem_line")" "memory bar has 6 cells";
assert_eq 6 "$(bar_cells "$disk_line")" "disk bar has 6 cells";
# 实时宿主占用率不确定：0/6 与 6/6 都是合法端点，这里只验格数与字符集；
# 精确填充与起止顺序放在下方稳定夹具（内存 50%、根盘 75%）及其他固定占用夹具里断言。
for bar_line in "$mem_line" "$disk_line"; do
    bar_valid "$bar_line" || fail "bar must contain only the block/heavy glyphs";
    [[ "$bar_line" != *'─'* ]] || fail "bar must not keep the thin track";
done
[[ "$mem_line" == *%*' '* ]] || fail "memory bar follows percent";
[[ "$disk_line" == *%*' '* ]] || fail "disk bar follows percent";
for plain_line in 4 5 6 7 10; do
    assert_eq 0 "$(bar_cells "$(printf '%s\n' "$payload_lines" | sed -n "${plain_line}p")")" "no bar on line $plain_line";
done
! printf '%s\n' "$payload_lines" | sed -n '4p' | grep -q '●' || fail "system line must not keep the green dot";
assert_eq " 内核  $(uname -r)（$(uname -m)）" "$(printf '%s\n' "$payload_lines" | sed -n '10p')" "payload kernel arch";
pass "payload bars limited to memory and root disk";
# 定稿配色：主机名/系统版本/内核版本用深浅终端共用的三条固定 RGB，其余字段
# 继续用默认前景（39）或基本 ANSI 主题索引，由客户端主题决定明暗。
theme_raw=$(COLUMNS=80 bash "$TEST_DIR/t" | sed '/^$/d');
# 用计数断言而不是 `grep -q` 管道：`-q` 提前关闭管道可能触发 SIGPIPE，让禁用项静默通过。
assert_eq 3 "$(printf '%s\n' "$theme_raw" | grep -oF $'\033[38;2;' | wc -l || true)" "only the three pinned fields may use fixed RGB";
assert_eq 0 "$(printf '%s\n' "$theme_raw" | grep -cE $'\033\[(9[0-7]|10[0-7])m' || true)" "payload must not use bright colour indices";
assert_eq 0 "$(printf '%s\n' "$theme_raw" | grep -cE $'\033\[38;5;' || true)" "payload must not use 256-colour foregrounds";
hero_raw=$(printf '%s\n' "$theme_raw" | sed -n '1p');
[[ "$hero_raw" == *$'\033[38;2;8;96;196m'*"$(hostname)"* ]] || fail "hostname must use the shared fixed #0860C4";
[[ "$hero_raw" == *$'\033[39m欢迎登录 '* ]] || fail "welcome text must inherit the default foreground";
system_raw=$(printf '%s\n' "$theme_raw" | sed -n '4p');
[[ "$system_raw" == *$'\033[38;2;179;38;117m'*$'\033[1m'* ]] || fail "system version must be bold fixed #B32675";
[[ "$system_raw" != *'●'* ]] || fail "system line must not carry the status dot";
[[ "$system_raw" == *$'\033[39m系统'* ]] || fail "labels must inherit the default foreground";
load_raw=$(printf '%s\n' "$theme_raw" | sed -n '7p');
[[ "$load_raw" == *$'\033[36m'* ]] || fail "load must keep theme cyan";
kernel_raw_check=$(printf '%s\n' "$theme_raw" | sed -n '10p');
[[ "$kernel_raw_check" == *$'\033[38;2;150;80;0m'*$'\033[1m'*"$(uname -r)"* ]] || fail "kernel must be bold fixed #965000";
[[ "$kernel_raw_check" == *$'\033[22m'*$'\033[39m（'* ]] || fail "architecture must inherit the default foreground and leave the bold run";
hero_rule_raw=$(printf '%s\n' "$theme_raw" | sed -n '3p');
[[ "$hero_rule_raw" == $'\033[39m'* ]] || fail "hero divider must inherit the default foreground";
grep -qF 'GREEN="${ESC}[32m"' "$TEST_DIR/t" || fail "healthy memory/disk colour must use theme green";
grep -qF 'TRACK="${ESC}[39m"' "$TEST_DIR/t" || fail "progress track must inherit the default foreground";
pass "payload pins only hostname, system and kernel to the shared fixed colours"
mkdir "$TEST_DIR/bin-accent"
cat >"$TEST_DIR/bin-accent/motd-fixture"<<'FIXTURE'
#!/usr/bin/env bash
awk() {
    if [[ "${!#}" == /proc/uptime ]]; then
        printf '%s\n' '90061.00 0.00 0.00' | command awk "${@:1:$#-1}"
    else
        command awk "$@"
    fi
}
. "$1" ""
FIXTURE
chmod 0700 "$TEST_DIR/bin-accent/motd-fixture";
uptime_out=$(COLUMNS=80 bash "$TEST_DIR/bin-accent/motd-fixture" "$TEST_DIR/t");
uptime_raw=$(printf '%s\n' "$uptime_out" | sed '/^$/d' | sed -n '5p');
payload_lines_stable=$(printf '%s\n' "$uptime_out" | sed -E $'s/\033\[[0-9;]*m//g' | sed 's/[[:space:]]*$//' | sed '/^$/d');
[[ "$uptime_raw" == *$'\033[32m'*$'\033[1m1'* ]] || fail "uptime numbers must be bold theme green";
[[ "$uptime_raw" == *$'\033[22m'*$'\033[39m 天'* ]] || fail "uptime units must leave bold and inherit the default foreground";
assert_eq ' 运行  1 天 1 小时' "$(printf '%s\n' "$payload_lines_stable" | sed -n '5p')" "uptime text stays byte-identical";
pass "payload accent-colours uptime numbers only"
mkdir "$TEST_DIR/bin-vm" "$TEST_DIR/bin-physical"
cat >"$TEST_DIR/bin-vm/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  Example EPYC' 'CPU(s):  8' 'Thread(s) per core:  1' 'Core(s) per socket:  8' 'Socket(s):  1' 'Hypervisor vendor:  KVM'
LSCPU
cat >"$TEST_DIR/bin-physical/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  Example EPYC' 'CPU(s):  32' 'Thread(s) per core:  2' 'Core(s) per socket:  8' 'Socket(s):  2'
LSCPU
chmod 0700 "$TEST_DIR/bin-vm/lscpu" "$TEST_DIR/bin-physical/lscpu";
cpu_line(){ COLUMNS=80 PATH="$1:$PATH" bash "$TEST_DIR/t"|sed -E $'s/\033\\[[0-9;]*m//g'|sed 's/[[:space:]]*$//'|sed '/^$/d'|sed -n '6p'; }
assert_eq ' CPU   Example EPYC（8 vCPU）' "$(cpu_line "$TEST_DIR/bin-vm")" "payload vm cpu label";
assert_eq ' CPU   Example EPYC（16 核 32 线程）' "$(cpu_line "$TEST_DIR/bin-physical")" "payload physical cpu label";
cpu_raw=$(COLUMNS=80 PATH="$TEST_DIR/bin-vm:$PATH" bash "$TEST_DIR/t" | sed '/^$/d' | sed -n '6p');
[[ "$cpu_raw" == *$'\033[33mExample EPYC'* ]] || fail "cpu model must use theme yellow";
[[ "$cpu_raw" == *$'\033[39m（8 vCPU）'* ]] || fail "cpu count must inherit the default foreground";
kernel_raw=$(COLUMNS=80 bash "$TEST_DIR/t" | sed '/^$/d' | sed -n '10p');
[[ "$kernel_raw" == *$'\033[39m（'* ]] || fail "architecture must inherit the default foreground";
pass "payload cpu and architecture colors"

# 独立宽度判据：直接用 coreutils 在 UTF-8 locale 下的 wc -L 计算显示列宽，
# 不复刻载荷内部基于 LC_ALL=C 字节的算法，避免同一缺陷两边一起错。
widest_line(){
    local out="$1" line max=0 w;
    while IFS= read -r line; do
        line=$(printf '%s' "$line"|sed -E $'s/\033\[[0-9;]*m//g');
        w=$(printf '%s\n' "$line"|LC_ALL=C.UTF-8 wc -L);
        w=${w//[[:space:]]/};
        [[ -n "$w" ]] || w=0;
        ((w>max))&&max=$w;
    done < <(printf '%s\n' "$out");
    printf '%s' "$max";
}
join_text(){ printf '%s' "$1"|sed -E $'s/\033\\[[0-9;]*m//g'|tr -d '[:space:]'; }

mkdir "$TEST_DIR/bin-narrow"
cat >"$TEST_DIR/bin-narrow/hostname"<<'HOST'
#!/usr/bin/env bash
printf '%s\n' 'hkpkb-edge-node-singapore-01.internal.example.net'
HOST
cat >"$TEST_DIR/bin-narrow/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  AMD EPYC 9654 96-Core Processor' 'CPU(s):  192' 'Thread(s) per core:  2' 'Core(s) per socket:  96' 'Socket(s):  1' 'Hypervisor vendor:  KVM'
LSCPU
chmod 0700 "$TEST_DIR/bin-narrow/hostname" "$TEST_DIR/bin-narrow/lscpu"

for cols in 32 40 80; do
    narrow_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-narrow:$PATH" bash "$TEST_DIR/t");
    width=$(widest_line "$narrow_out");
    (( width <= cols )) || fail "payload line exceeds $cols columns: $width";
    pass "payload fits $cols columns with long hostname and CPU model";
    joined=$(join_text "$narrow_out");
    [[ "$joined" == *"hkpkb-edge-node-singapore-01.internal.example.net"* ]] || fail "long hostname lost at $cols columns";
    [[ "$joined" == *"192vCPU"* ]] || fail "virtual cpu count lost at $cols columns";
    [[ "$joined" == *"欢迎登录"* ]] || fail "welcome text lost at $cols columns";
    [[ "$joined" == *"今天想做点什么？"* ]] || fail "welcome prompt lost at $cols columns";
    pass "payload keeps every field at $cols columns";
done

# 物理机夹具：lscpu 明确给出自洽拓扑且无 Hypervisor vendor，
# 断言只依赖这份模拟输出，不受宿主 /proc/cpuinfo 的虚拟化标记影响。
mkdir "$TEST_DIR/bin-physical-wide"
cat >"$TEST_DIR/bin-physical-wide/hostname"<<'HOST'
#!/usr/bin/env bash
printf '%s\n' 'usnc-prod-edge-node-hkg-01.internal.example.com'
HOST
cat >"$TEST_DIR/bin-physical-wide/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  Intel(R) Xeon(R) Platinum 8488C' 'CPU(s):  192' 'Thread(s) per core:  2' 'Core(s) per socket:  96' 'Socket(s):  1'
LSCPU
chmod 0700 "$TEST_DIR/bin-physical-wide/hostname" "$TEST_DIR/bin-physical-wide/lscpu";
physical_out=$(COLUMNS=32 PATH="$TEST_DIR/bin-physical-wide:$PATH" bash "$TEST_DIR/t");
[[ "$(join_text "$physical_out")" == *"96核192线程"* ]] || fail "physical core/thread label lost at 32 columns";
[[ "$(join_text "$physical_out")" == *"usnc-prod-edge-node-hkg-01.internal.example.com"* ]] || fail "long hostname lost at 32 columns";
pass "payload keeps physical core and thread semantics at 32 columns"

# 真实 32 列 PTY 回归：没有 COLUMNS，payload 的 stdout 是终端。
# 宽度必须在命令替换外判定，否则 motd_columns 在 $(...) 里只看到管道，
# 会错误退回 40 列；旧版在这里输出 38 列，32 列终端会折行。
# payload 自己的 stderr 在 script 子命令内重定向到文件；外层 2> 只抓 wrapper
# 的 stderr。两者分开断言，确保只看 fd 1 的实现能通过、改用 fd 2 的变异会失败。
pty_out="$TEST_DIR/pty-out" pty_child_err="$TEST_DIR/pty-child-err" pty_wrapper_err="$TEST_DIR/pty-wrapper-err"
env -u COLUMNS TERM=xterm-256color script -qec "stty cols 32 rows 24; exec bash '$TEST_DIR/t' 2>'$pty_child_err'" /dev/null >"$pty_out" 2>"$pty_wrapper_err" || fail "32-column PTY run failed";
[[ ! -s "$pty_child_err" ]] || fail "32-column PTY payload wrote to stderr: $(cat "$pty_child_err")";
[[ ! -s "$pty_wrapper_err" ]] || fail "32-column PTY wrapper wrote to stderr: $(cat "$pty_wrapper_err")";
pty_text=$(tr -d '\r' <"$pty_out");
pty_width=$(widest_line "$pty_text");
(( pty_width > 0 && pty_width <= 32 )) || fail "32-column PTY output is $pty_width columns wide";
pty_joined=$(join_text "$pty_text");
[[ "$pty_joined" == *"欢迎登录"* ]] || fail "32-column PTY lost the welcome line";
[[ "$pty_joined" == *"CPU"* ]] || fail "32-column PTY lost the CPU line";
pass "payload autodetects 32 columns from a real PTY without COLUMNS ($pty_width)"

# NO_COLOR 断言必须比较同一份输入：运行时间、负载、内存和根盘每次都会变，
# 直接对两次实时取样做整体字符串相等会随宿主波动误报。这里用一个最薄的包装脚本，
# 只把 /proc/uptime、/proc/loadavg、/proc/meminfo 和 df 换成固定值，其余命令照常，
# 再让带色与无色两次运行读同一夹具。断言仍是去除 ANSI 后的整体逐字节相等，
# 文字、列对齐和执行顺序的任何回归都会命中。
mkdir "$TEST_DIR/bin-stable"
cat >"$TEST_DIR/bin-stable/motd-fixture"<<'FIXTURE'
#!/usr/bin/env bash
awk() {
    case "${!#}" in
        /proc/uptime) printf '%s\n' '86400.42 0.00 0.00' | command awk "${@:1:$#-1}" ;;
        /proc/loadavg) printf '%s\n' '0.13 0.27 0.41 2/456 7890' | command awk "${@:1:$#-1}" ;;
        /proc/meminfo) printf '%s\n' 'MemTotal: 32768000 kB' 'MemAvailable: 16384000 kB' | command awk "${@:1:$#-1}" ;;
        *) command awk "$@" ;;
    esac
}
df() {
    if [[ "$1" == -Ph ]]; then
        printf '%s\n' 'Filesystem Size Used Avail Use% Mounted on' '/dev/vda1 100G 75G 25G 75% /'
    else
        printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' '/dev/vda1 104857600 78643200 26214400 75% /'
    fi
}
. "$1" ""
FIXTURE
chmod 0700 "$TEST_DIR/bin-stable/motd-fixture";
plain_out=$(env NO_COLOR=1 COLUMNS=80 bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t");
colored_out=$(COLUMNS=80 bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t");
colored_text=$(printf '%s' "$colored_out"|sed -E $'s/\033\[[0-9;]*m//g');
[[ "$plain_out" != *$'\033'* ]] || fail "NO_COLOR output still contains escape sequences";
[[ "$colored_out" == *$'\033'* ]] || fail "colored run lost escape sequences";
# 只钉一个动态字段，确认两次运行确实读到了夹具而不是宿主实时值。
[[ "$colored_text" == *'0.13 / 0.27 / 0.41'* ]] || fail "stable fixture inputs were not applied";
[[ "$plain_out" == "$colored_text" ]] || fail "NO_COLOR text differs from colored text";
# 稳定夹具：内存恰 50% → 3 格填充，根盘 75% → 5 格填充。
# 按精确字符断言填充段在前、轨道段在后，粗细与填充比例都不会被颜色或空白掩盖。
stable_lines=$(printf '%s\n' "$plain_out" | sed '/^$/d');
stable_mem=$(printf '%s\n' "$stable_lines" | sed -n '8p');
stable_disk=$(printf '%s\n' "$stable_lines" | sed -n '9p');
assert_eq '███━━━' "$(bar_text "$stable_mem")" "stable fixture memory bar is 3 filled then 3 track";
assert_eq '█████━' "$(bar_text "$stable_disk")" "stable fixture disk bar is 5 filled then 1 track";
assert_eq 3 "$(bar_filled "$stable_mem")" "stable fixture memory bar fills 3 of 6";
assert_eq 5 "$(bar_filled "$stable_disk")" "stable fixture disk bar fills 5 of 6";
pass "payload honours NO_COLOR without changing text"

dumb_out=$(env TERM=dumb COLUMNS=80 bash "$TEST_DIR/t");
[[ "$dumb_out" != *$'\033'* ]] || fail "dumb terminal still receives colour";
pass "payload skips colour on dumb terminals"

# 干净 Bash 没有收到 TERM 时会自建一个未导出的 TERM=dumb；那只是本地占位，
# 不是调用方的无色请求，必须照常输出 ANSI。只有显式传入（导出）的 TERM=dumb 才无色。
unset_term_out=$(env -u TERM COLUMNS=80 bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t");
[[ "$unset_term_out" == *$'\033'* ]] || fail "missing TERM lost colour";
unset_term_text=$(printf '%s' "$unset_term_out"|sed -E $'s/\033\[[0-9;]*m//g');
[[ "$unset_term_text" == "$colored_text" ]] || fail "missing TERM text differs from coloured text";
pass "payload keeps colour when TERM is absent"

mkdir "$TEST_DIR/bin-df"
cat >"$TEST_DIR/bin-df/df"<<'DF'
#!/usr/bin/env bash
case "$1" in
    -Ph) printf '%s\n' 'Filesystem Size Used Avail Use% Mounted on' "/dev/vda1 100G ${DF_USED:-1G} 1G ${DF_PERCENT:-4}% /" ;;
    *) printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' "/dev/vda1 104857600 1048576 103809024 ${DF_PERCENT:-4}% /" ;;
esac
DF
chmod 0700 "$TEST_DIR/bin-df/df";
stable_disk_chars(){ local line; line=$(COLUMNS=80 PATH="$TEST_DIR/bin-df:$PATH" bash "$TEST_DIR/t" | sed -E $'s/\033\[[0-9;]*m//g' | sed -n '/根盘/p'); bar_text "$line"; }
stable_disk_line(){ COLUMNS=80 PATH="$TEST_DIR/bin-df:$PATH" bash "$TEST_DIR/t" | sed -E $'s/\033\[[0-9;]*m//g' | sed -n '/根盘/p'; }
# 4% → 0.24 格四舍五入为 0：合法空条，不得要求出现填充字符。
assert_eq '━━━━━━' "$(DF_PERCENT=4 stable_disk_chars)" "disk bar at 4% is six empty heavy cells";
# 0% 与 100% 是两端边界，填充格数与字符顺序都必须精确。
assert_eq '━━━━━━' "$(DF_PERCENT=0 stable_disk_chars)" "disk bar at 0% is six empty heavy cells";
assert_eq '██████' "$(DF_PERCENT=100 stable_disk_chars)" "disk bar at 100% is six filled block cells";
for df_percent in 0 4 100; do
    df_line=$(DF_PERCENT="$df_percent" stable_disk_line)
    bar_valid "$df_line" || fail "disk bar at $df_percent% must use only the block/heavy glyphs";
    assert_eq 6 "$(bar_cells "$df_line")" "disk bar at $df_percent% has 6 cells";
done
assert_eq 0 "$(DF_PERCENT=4 bar_filled "$(DF_PERCENT=4 stable_disk_line)")" "disk bar at 4% rounds down to 0 filled";
assert_eq 6 "$(DF_PERCENT=100 bar_filled "$(DF_PERCENT=100 stable_disk_line)")" "disk bar at 100% is fully filled";
pass "disk bar handles 0/4/100 percent endpoints with exact glyph order"

mkdir "$TEST_DIR/bin-alert"
cat >"$TEST_DIR/bin-alert/df"<<'DF'
#!/usr/bin/env bash
case "$1" in
    -Ph) printf '%s\n' 'Filesystem Size Used Avail Use% Mounted on' '/dev/vda1 100G 95G 5G 95% /' ;;
    *) printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' '/dev/vda1 104857600 99614720 5242880 95% /' ;;
esac
DF
chmod 0700 "$TEST_DIR/bin-alert/df";
alert_raw=$(COLUMNS=80 PATH="$TEST_DIR/bin-alert:$PATH" bash "$TEST_DIR/t");
printf '%s\n' "$alert_raw"|sed -n '/根盘/p'|grep -qF $'\033[31m' || fail "critical disk usage must use theme red";
pass "payload marks critical usage with the red warning colour"

mkdir "$TEST_DIR/bin-warn"
cat >"$TEST_DIR/bin-warn/df"<<'DF'
#!/usr/bin/env bash
case "$1" in
    -Ph) printf '%s\n' 'Filesystem Size Used Avail Use% Mounted on' '/dev/vda1 100G 75G 25G 75% /' ;;
    *) printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' '/dev/vda1 104857600 78643200 26214400 75% /' ;;
esac
DF
chmod 0700 "$TEST_DIR/bin-warn/df";
warn_raw=$(COLUMNS=80 PATH="$TEST_DIR/bin-warn:$PATH" bash "$TEST_DIR/t");
printf '%s\n' "$warn_raw"|sed -n '/根盘/p'|grep -qF $'\033[33m' || fail "high disk usage must use theme yellow";
pass "payload marks high usage with the yellow warning colour"

mkdir "$TEST_DIR/bin-cjk"
cat >"$TEST_DIR/bin-cjk/hostname"<<'HOST'
#!/usr/bin/env bash
printf '%s\n' '香港边缘节点-零一号-生产环境-HKPK-EDGE-NODE-01'
HOST
cat >"$TEST_DIR/bin-cjk/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  AMD 霄龙 9654 九十六核处理器' 'CPU(s):  192' 'Thread(s) per core:  2' 'Core(s) per socket:  96' 'Socket(s):  1'
LSCPU
chmod 0700 "$TEST_DIR/bin-cjk/hostname" "$TEST_DIR/bin-cjk/lscpu"
for cols in 32 40 80; do
    cjk_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-cjk:$PATH" bash "$TEST_DIR/t");
    printf '%s' "$cjk_out" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || fail "non-ASCII payload is not valid UTF-8 at $cols columns";
    cjk_width=$(widest_line "$cjk_out");
    (( cjk_width <= cols )) || fail "non-ASCII payload exceeds $cols columns: $cjk_width";
    cjk_joined=$(join_text "$cjk_out");
    [[ "$cjk_joined" == *"香港边缘节点-零一号-生产环境-HKPK-EDGE-NODE-01"* ]] || fail "CJK hostname lost at $cols columns";
    [[ "$cjk_joined" == *"AMD霄龙9654九十六核处理器"* ]] || fail "CJK CPU model lost at $cols columns";
    pass "payload keeps UTF-8 text intact at $cols columns"
done

# PAM 入口（env -i + 输出重定向）没有 COLUMNS 也不是 TTY，必须走 40 列紧凑兜底，
# 否则普通 SSH 登录在窄终端会继续折行。显式 COLUMNS=80 仍保持原 80 列布局。
# 用最长夹具（中文主机名 + 长 CPU 型号）验证最坏情况的 40 列兜底。
pam_like=$(env -i PATH="$TEST_DIR/bin-cjk:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" bash "$TEST_DIR/t");
pam_widest=$(widest_line "$pam_like");
(( pam_widest > 0 )) || fail "PAM-like invocation rendered nothing";
(( pam_widest <= 40 )) || fail "PAM-like invocation exceeds the 40 column fallback: $pam_widest";
pass "PAM-like invocation without COLUMNS fits the 40 column fallback ($pam_widest)"

[[ "$pam_like" == *"欢迎登录"* ]] || fail "PAM-like invocation lost the welcome line";
[[ "$(join_text "$pam_like")" == *"今天想做点什么？"* ]] || fail "PAM-like invocation lost the welcome prompt";
pass "PAM-like fallback keeps the welcome lines"

coloness=$(env -i PATH="$TEST_DIR/bin-cjk:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" COLUMNS=80 bash "$TEST_DIR/t");
coloness_w=$(widest_line "$coloness");
(( coloness_w <= 80 )) || fail "explicit COLUMNS=80 exceeds 80 columns: $coloness_w";
coloness_lines=$(printf '%s\n' "$coloness"|sed '/^$/d'|wc -l);
assert_eq 10 "$coloness_lines" "explicit COLUMNS=80 keeps the original single-column layout";
pass "explicit COLUMNS=80 keeps the wide layout"

# 超长数字不能进入 10# 运算后回绕；去前导零后超过 4 位或大于 1000 都回退 40。
for cols in 12345678901234567890 0000012345678901234 99999 1001; do
    overflow_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-physical-wide:$PATH" bash "$TEST_DIR/t" 2>&1);
    [[ "$overflow_out" != *"value too great for base"* && "$overflow_out" != *"syntax error"* ]] || fail "COLUMNS=$cols triggered an arithmetic error";
    overflow_width=$(widest_line "$overflow_out");
    (( overflow_width > 0 && overflow_width <= 40 )) || fail "COLUMNS=$cols did not fall back to 40 columns: $overflow_width";
    pass "COLUMNS=$cols falls back to the 40 column default"
done

# COLUMNS 带前导零必须按十进制解析，不能触发八进制错误或回退到别的宽度。
for cols in 00032 032 00080; do
    numeric=$((10#$cols));
    zero_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-physical-wide:$PATH" bash "$TEST_DIR/t" 2>&1);
    [[ "$zero_out" != *"value too great for base"* && "$zero_out" != *"syntax error"* ]] || fail "COLUMNS=$cols triggered an arithmetic error";
    zero_width=$(widest_line "$zero_out");
    (( zero_width <= numeric )) || fail "COLUMNS=$cols wrapped to $zero_width columns instead of $numeric";
    pass "COLUMNS=$cols is parsed as decimal $numeric"
done
mkdir "$TEST_DIR/bin-empty"
cat >"$TEST_DIR/bin-empty/lscpu"<<'LSCPU'
#!/usr/bin/env bash
exit 1
LSCPU
cat >"$TEST_DIR/bin-empty/hostname"<<'HOST'
#!/usr/bin/env bash
exit 1
HOST
chmod 0700 "$TEST_DIR/bin-empty/lscpu" "$TEST_DIR/bin-empty/hostname";
empty_out=$(COLUMNS=80 PATH="$TEST_DIR/bin-empty:$PATH" bash "$TEST_DIR/t");
empty_joined=$(join_text "$empty_out");
[[ -n "$empty_joined" && "$empty_joined" == *"CPU"* && "$empty_joined" == *"系统"* ]] || fail "payload lost fields when lscpu and hostname are unavailable";
[[ "$empty_joined" != *"（）"* ]] || fail "payload printed empty parentheses";
pass "payload falls back when CPU metadata and hostname are unavailable"
(
 r="$TEST_DIR/source";
mkdir -m700 "$r" "$r/lock";
export_paths "$r";
b=$(trap -p EXIT HUP INT TERM ERR);
load_motd;
[[ "$b" == "$(trap -p EXIT HUP INT TERM ERR)"&&! -e "$MOTD_STATE_DIR"&&! -e "$MOTD_LOCK_FILE" ]]||fail source
);
pass "source zero side effects"
(
 r="$TEST_DIR/basic";
create_fixture "$r";
export_paths "$r";
before=$(target_hash "$r");
load_motd;
motd_run_locked_operation install;
[[ -f "$MOTD_ETC_ROOT/motd"&&! -s "$MOTD_ETC_ROOT/motd"&&-x "$MOTD_SCRIPT" ]]||fail install;
motd_run_locked_operation restore previous;
assert_eq "$before" "$(target_hash "$r")" "restore previous group";
motd_run_locked_operation install;
printf changed>"$MOTD_ETC_ROOT/motd";
motd_run_locked_operation restore initial;
assert_eq "$before" "$(target_hash "$r")" "restore initial group"
)
(
 r="$TEST_DIR/types";
create_fixture "$r";
export_paths "$r";
unlink "$MOTD_ETC_ROOT/issue";
ln -s "$r/link" "$MOTD_ETC_ROOT/issue";
before=$(target_hash "$r");
load_motd;
motd_run_locked_operation install;
g=$(motd_read_pointer previous);
motd_validate_snapshot "$MOTD_STATE_DIR/generations/$g" previous "$g";
assert_eq symlink "${MOTD_SNAPSHOT_STATE[issue]}" "symlink snapshot";
assert_eq absent "${MOTD_SNAPSHOT_STATE[issue_net]}" "absent snapshot";
motd_run_locked_operation restore previous;
assert_eq "$before" "$(target_hash "$r")" "symlink restore"
)
(
 r="$TEST_DIR/initial";
create_fixture "$r";
export_paths "$r";
before=$(target_hash "$r");
load_motd;
motd_snapshot_capture_hook(){ [[ "$1" != issue_net ]];
};
assert_fail "initial capture atomic" motd_run_locked_operation install;
[[ ! -e "$MOTD_STATE_DIR/initial.current" ]]||fail partial;
assert_eq "$before" "$(target_hash "$r")" "initial failure no target change"
)
(
 r="$TEST_DIR/previous";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_run_locked_operation install;
old=$(motd_read_pointer previous);
for id in "${MOTD_TARGET_IDS[@]}";
do motd_snapshot_capture_hook(){ [[ "$1" != "$id" ]];
};
assert_fail "previous capture $id" motd_run_locked_operation install;
assert_eq "$old" "$(motd_read_pointer previous)" "previous pointer $id";
done
)
for failing_id in motd issue_net motd_news;
do
(
 r="$TEST_DIR/i-$failing_id";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_run_locked_operation install;
printf current>"$MOTD_ETC_ROOT/motd";
before=$(target_hash "$r");
motd_target_commit_hook(){ [[ "$2" != "$failing_id" ]];
};
assert_fail "install failure $failing_id" motd_run_locked_operation install;
assert_eq "$before" "$(target_hash "$r")" "install rollback $failing_id"
)
(
 r="$TEST_DIR/r-$failing_id";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_run_locked_operation install;
printf current>"$MOTD_ETC_ROOT/motd";
before=$(target_hash "$r");
motd_target_commit_hook(){ [[ "$1" != restore||"$2" != "$failing_id" ]];
};
assert_fail "restore failure $failing_id" motd_run_locked_operation restore previous;
assert_eq "$before" "$(target_hash "$r")" "restore rollback $failing_id"
)
done
(
 r="$TEST_DIR/manifest";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_run_locked_operation install;
g=$(motd_read_pointer previous);
mf="$MOTD_STATE_DIR/generations/$g/manifest";
cp "$mf" "$r/o";
for k in missing duplicate unknown digest generation;
do cp "$r/o" "$mf";
case $k in missing)sed -i '$d' "$mf";;
duplicate)tail -n1 "$mf">>"$mf";;
unknown)echo x=y>>"$mf";;
digest)sed -i 's/[0-9a-f]\{64\}$/0000000000000000000000000000000000000000000000000000000000000000/' "$mf";;
generation)sed -i 's/^generation=.*/generation=00000000000000000000000000000000/' "$mf";;
esac;
before=$(target_hash "$r");
assert_fail "manifest $k rejected" motd_run_locked_operation restore previous;
assert_eq "$before" "$(target_hash "$r")" "manifest $k no target change";
done
)
(
 r="$TEST_DIR/lock";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_lock_acquired_hook(){ : >"$r/ready";
sleep 2;
};
motd_take_lock & h=$!;
while [[ ! -e "$r/ready" ]];
do sleep .02;
done;
assert_fail "install lock contention" motd_run_locked_operation install;
assert_fail "restore lock contention" motd_run_locked_operation restore previous;
[[ ! -e "$MOTD_STATE_DIR" ]]||fail lockstate;
wait "$h";
motd_lock_acquired_hook(){ :;
};
motd_take_lock;
motd_release_lock
);
pass "shared lock nonblocking and reacquirable"
for k in symlink writable fifo;
do(
 r="$TEST_DIR/l-$k";
create_fixture "$r";
export_paths "$r";
load_motd;
case $k in symlink)printf x>"$r/x";
ln -s "$r/x" "$MOTD_LOCK_FILE";;
writable)printf x>"$MOTD_LOCK_FILE";
chmod 666 "$MOTD_LOCK_FILE";;
fifo)mkfifo "$MOTD_LOCK_FILE";;
esac;
assert_fail "lock rejects $k" motd_take_lock
);
done
for k in symlink writable;
do(
 r="$TEST_DIR/s-$k";
create_fixture "$r";
export_paths "$r";
load_motd;
case $k in symlink)mkdir -m700 "$r/s";
ln -s "$r/s" "$MOTD_STATE_DIR";;
writable)mkdir -m770 "$MOTD_STATE_DIR";;
esac;
motd_take_lock;
assert_fail "state rejects $k" motd_prepare_state_layout;
motd_release_lock
);
done
(
 r="$TEST_DIR/legacy";
create_fixture "$r";
export_paths "$r";
create_legacy;
load_motd;
motd_run_locked_operation restore initial;
assert_eq legacy "$(cat "$MOTD_ETC_ROOT/motd")" "legacy complete restore";
[[ -e "$MOTD_ETC_ROOT/motd.initial-backup" ]]||fail legacymove
)
for k in partial conflict commit;
do(
 r="$TEST_DIR/lg-$k";
create_fixture "$r";
export_paths "$r";
if [[ $k == partial ]];
then printf x>"$MOTD_ETC_ROOT/motd.initial-backup";
else create_legacy;
[[ $k == conflict ]]&&: >"$MOTD_ETC_ROOT/motd.initial-absent";
fi;
load_motd;
[[ $k == commit ]]&&motd_snapshot_commit_hook(){ [[ "$3" != legacy-directory ]];
};
assert_fail "legacy $k rejected" motd_run_locked_operation restore initial
);
done
(
 r="$TEST_DIR/interop";
create_fixture "$r";
export_paths "$r";
o=$(target_hash "$r");
bash -c '. "$1/modules/system-customize.sh";ask_yes_no(){ return 0;};motd_preview_hook(){ :;};configure_motd' _ "$ROOT_DIR">/dev/null;
printf x>"$MOTD_ETC_ROOT/motd";
bash -c '. "$1/tools/setup-motd.sh";motd_run_locked_operation restore previous' _ "$ROOT_DIR";
assert_eq "$o" "$(target_hash "$r")" "module state tool restore"
)
(
 r="$TEST_DIR/exit";
create_fixture "$r";
export_paths "$r";
before=$(target_hash "$r");
n=0;
bash -c '. "$1";motd_take_lock;motd_install_transaction_traps;motd_prepare_state_layout;motd_validate_target_parents;motd_begin_transaction install;motd_prepare_install_plan;motd_commit_target_plan install false;exit 0' _ "$ROOT_DIR/tools/setup-motd.sh">/dev/null 2>&1||n=$?;
assert_eq 1 "$n" "active exit zero maps one";
assert_eq "$before" "$(target_hash "$r")" "active exit rollback"
)
(
 r="$TEST_DIR/rbf";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_run_locked_operation install;
motd_target_commit_hook(){ [[ "$2" != issue_net ]];
};
motd_rollback_hook(){ echo "$1">>"$r/a";
[[ "$1" != motd&&"$1" != custom_welcome ]];
};
assert_fail "rollback failure nonzero" motd_run_locked_operation install;
assert_eq 6 "$(wc -l<"$r/a")" "rollback attempts six";
[[ -e "$MOTD_STATE_DIR/pending" ]]||fail journal
)

for ph in snapshot-building snapshot-commit snapshot-publish install-first install-middle restore-first restore-middle;
do for sig in HUP INT TERM;
do(
 r="$TEST_DIR/$ph-$sig";
create_fixture "$r";
export_paths "$r";
if [[ $ph == restore-* ]];
then bash -c '. "$1";motd_run_locked_operation install' _ "$ROOT_DIR/tools/setup-motd.sh";
printf current>"$MOTD_ETC_ROOT/motd";
fi;
before=$(target_hash "$r");
n=0;
env --default-signal=HUP,INT,TERM PHASE="$ph" SIGNAL_NAME="$sig" bash "$TEST_DIR/sig.sh" "$ROOT_DIR/tools/setup-motd.sh">/dev/null 2>&1||n=$?;
case $sig in HUP)e=129;;
INT)e=130;;
TERM)e=143;;
esac;
assert_eq "$e" "$n" "$sig $ph status";
assert_eq "$before" "$(target_hash "$r")" "$sig $ph rollback"
);
done;
done
(
 r="$TEST_DIR/unknown";
create_fixture "$r";
export_paths "$r";
printf '# linux-setup:managed-motd'>"$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome";
load_motd;
motd_run_locked_operation install;
g=$(motd_read_pointer initial);
motd_validate_snapshot "$MOTD_STATE_DIR/generations/$g" initial "$g";
assert_eq unknown "${MOTD_SNAPSHOT_STATE[motd]}" "unknown initial state"
)
(
 r="$TEST_DIR/readonly";
create_fixture "$r";
export_paths "$r";
bash "$ROOT_DIR/tools/setup-motd.sh" status>/dev/null;
bash "$ROOT_DIR/tools/setup-motd.sh" help>/dev/null;
[[ ! -e "$MOTD_STATE_DIR"&&! -e "$MOTD_LOCK_FILE" ]]||fail readonly
);
pass "status help no lock"
(
 r="$TEST_DIR/publish";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_run_locked_operation install;
old=$(motd_read_pointer previous);
printf current>"$MOTD_ETC_ROOT/motd";
before=$(target_hash "$r");
motd_snapshot_manifest_hook(){ [[ "$1" != previous ]];
};
assert_fail "previous manifest failure" motd_run_locked_operation install;
assert_eq "$old" "$(motd_read_pointer previous)" "manifest preserves previous";
assert_eq "$before" "$(target_hash "$r")" "manifest failure rolls back";
motd_snapshot_manifest_hook(){ :;
};
motd_snapshot_commit_hook(){ [[ "$1" != previous||"$3" != directory ]];
};
assert_fail "previous directory commit failure" motd_run_locked_operation install;
assert_eq "$old" "$(motd_read_pointer previous)" "directory failure preserves previous"
)
for k in owner gid;
do(
 r="$TEST_DIR/lmeta-$k";
create_fixture "$r";
export_paths "$r";
load_motd;
printf x>"$MOTD_LOCK_FILE";
chmod 600 "$MOTD_LOCK_FILE";
stat(){ if [[ "${*: -1}" == "$MOTD_LOCK_FILE"&&"$*" == *"%u:%g:%a"* ]];
then [[ $k == owner ]]&&printf '99999:%s:600\n' "$MOTD_TRUSTED_GID"||printf '%s:99999:600\n' "$MOTD_TRUSTED_UID";
else command stat "$@";
fi;
};
assert_fail "lock wrong $k" motd_take_lock
);
done
for k in owner gid;
do(
 r="$TEST_DIR/smeta-$k";
create_fixture "$r";
export_paths "$r";
mkdir -m700 "$MOTD_STATE_DIR";
load_motd;
stat(){ if [[ "${*: -1}" == "$MOTD_STATE_DIR"&&"$*" == *"%u:%g:%a"* ]];
then [[ $k == owner ]]&&printf '99999:%s:700\n' "$MOTD_TRUSTED_GID"||printf '%s:99999:700\n' "$MOTD_TRUSTED_UID";
else command stat "$@";
fi;
};
motd_take_lock;
assert_fail "state wrong $k" motd_prepare_state_layout;
motd_release_lock
);
done
(
 r="$TEST_DIR/state-create";
create_fixture "$r";
export_paths "$r";
load_motd;
chown(){ [[ "${*: -1}" == "$MOTD_STATE_DIR" ]]&&return 1;
command chown "$@";
};
assert_fail "state create failure" motd_run_locked_operation install;
[[ ! -e "$MOTD_STATE_DIR" ]]||fail state-residue
)
(
 r="$TEST_DIR/close";
create_fixture "$r";
export_paths "$r";
load_motd;
motd_take_lock;
motd_lock_close_hook(){ return 1;
};
assert_fail "lock close failure" motd_release_lock
)
(
 r="$TEST_DIR/device";
create_fixture "$r";
export_paths "$r";
if mknod "$MOTD_ETC_ROOT/issue.net" c 1 3 2>/dev/null;
then before=$(target_hash "$r");
load_motd;
assert_fail "device rejected" motd_run_locked_operation install;
assert_eq "$before" "$(target_hash "$r")" "device no target change";
else pass "device test skipped";
fi
)
(
 r="$TEST_DIR/legacy-state";
create_fixture "$r";
export_paths "$r";
mkdir -m700 "$MOTD_STATE_DIR";
printf legacy>"$MOTD_STATE_DIR/motd.previous-backup";
chmod 600 "$MOTD_STATE_DIR/motd.previous-backup";
for x in issue issue.net 00-custom-welcome 10-uname 50-motd-news;
do : >"$MOTD_STATE_DIR/$x.previous-absent";
chmod 600 "$MOTD_STATE_DIR/$x.previous-absent";
done;
load_motd;
motd_run_locked_operation restore previous;
assert_eq legacy "$(cat "$MOTD_ETC_ROOT/motd")" "state legacy restore"
)

for legacy_phase in random-id stat open create cat chown chmod sha256 manifest mv; do
(
    root="$TEST_DIR/legacy-io-$legacy_phase"; create_fixture "$root"; export_paths "$root"
    create_complete_legacy_scope initial
    before_targets=$(target_hash "$root")
    before_legacy=$(find "$MOTD_ETC_ROOT" -name '*.initial-*' -type f -printf '%p|%s|%m\n' | sort)
    load_motd
    motd_legacy_io_hook() { [[ "$1" != "$legacy_phase" ]]; }
    assert_fail "legacy $legacy_phase failure returns nonzero" motd_run_locked_operation restore initial
    assert_eq "$before_targets" "$(target_hash "$root")" "legacy $legacy_phase keeps formal targets"
    assert_eq "$before_legacy" "$(find "$MOTD_ETC_ROOT" -name '*.initial-*' -type f -printf '%p|%s|%m\n' | sort)" "legacy $legacy_phase keeps legacy files"
    [[ ! -e "$MOTD_STATE_DIR/initial.current" ]] || fail "legacy $legacy_phase published initial pointer"
    assert_no_motd_residue "$root"
)
done
pass "legacy I/O failure matrix preserves data and state"

for signal_name in HUP INT TERM; do
(
    root="$TEST_DIR/pointer-signal-$signal_name"; create_fixture "$root"; export_paths "$root"
    bash -c '. "$1"; motd_run_locked_operation install' _ "$ROOT_DIR/tools/setup-motd.sh"
    old_pointer=$(cat "$MOTD_STATE_DIR/previous.current")
    before=$(target_hash "$root")
    rc=0
    env --default-signal=HUP,INT,TERM SIGNAL_NAME="$signal_name" bash "$TEST_DIR/pointer-signal-child.sh" "$ROOT_DIR/tools/setup-motd.sh" >/dev/null 2>&1 || rc=$?
    case "$signal_name" in HUP) expected=129 ;; INT) expected=130 ;; TERM) expected=143 ;; esac
    assert_eq "$expected" "$rc" "$signal_name during previous pointer stage returns conventional status"
    assert_eq "$old_pointer" "$(cat "$MOTD_STATE_DIR/previous.current")" "$signal_name preserves previous pointer"
    assert_eq "$before" "$(target_hash "$root")" "$signal_name pointer stage restores targets"
    assert_no_motd_residue "$root"
    bash -c '. "$1"; motd_take_lock; motd_release_lock' _ "$ROOT_DIR/tools/setup-motd.sh"
)
done

for pending_phase in pending-create pending-write pending-chown pending-chmod pending-publish; do
(
    root="$TEST_DIR/pending-failure-$pending_phase"; create_fixture "$root"; export_paths "$root"
    load_motd
    motd_run_locked_operation install
    before=$(target_hash "$root"); before_generations=$(generation_count "$MOTD_STATE_DIR/generations")
    motd_transaction_phase_hook() { [[ "$1" != "$pending_phase" ]]; }
    assert_fail "pending $pending_phase failure returns nonzero" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "pending $pending_phase keeps targets"
    assert_eq "$before_generations" "$(generation_count "$MOTD_STATE_DIR/generations")" "pending $pending_phase leaves no generation orphan"
    [[ ! -e "$MOTD_STATE_DIR/pending" && ! -L "$MOTD_STATE_DIR/pending" ]] || fail "pending $pending_phase left pending"
    assert_no_motd_residue "$root"
    motd_transaction_phase_hook() { :; }
    motd_run_locked_operation install
)
done

for pending_kind in broken-symlink symlink directory fifo mode owner gid; do
(
    root="$TEST_DIR/pending-kind-$pending_kind"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    pending="$MOTD_STATE_DIR/pending"
    case "$pending_kind" in
        broken-symlink) ln -s "$root/missing" "$pending" ;;
        symlink) printf x > "$root/pending-target"; chmod 0600 "$root/pending-target"; ln -s "$root/pending-target" "$pending" ;;
        directory) mkdir "$pending" ;;
        fifo) mkfifo "$pending" ;;
        mode) printf x > "$pending"; chmod 0666 "$pending" ;;
        owner|gid) printf x > "$pending"; chmod 0600 "$pending" ;;
    esac
    before=$(target_hash "$root")
    if [[ "$pending_kind" == owner || "$pending_kind" == gid ]]; then
        stat() {
            if [[ "${*: -1}" == "$pending" && "$*" == *"%u:%g:%a"* ]]; then
                [[ "$pending_kind" == owner ]] && printf '99999:%s:600\n' "$MOTD_TRUSTED_GID" || printf '%s:99999:600\n' "$MOTD_TRUSTED_UID"
            else command stat "$@"; fi
        }
    fi
    assert_fail "pending $pending_kind fails closed" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "pending $pending_kind changes no target"
    [[ -e "$pending" || -L "$pending" ]] || fail "pending $pending_kind evidence was removed"
)
done


for journal_case in pending-directory journal-transaction generation-scope generation-missing old-new-mix; do
(
    root="$TEST_DIR/journal-$journal_case"; create_fixture "$root"; export_paths "$root"
    bash -c '. "$1"; motd_run_locked_operation install' _ "$ROOT_DIR/tools/setup-motd.sh"
    rc=0
    if [[ "$journal_case" == pending-directory || "$journal_case" == journal-transaction ]]; then
        bash "$TEST_DIR/kill-pending-child.sh" "$ROOT_DIR/tools/setup-motd.sh" >/dev/null 2>&1 || rc=$?
    else
        bash "$TEST_DIR/kill-previous-pointer-child.sh" "$ROOT_DIR/tools/setup-motd.sh" >/dev/null 2>&1 || rc=$?
    fi
    assert_eq 137 "$rc" "$journal_case fixture stops with SIGKILL"
    transaction=$(cat "$MOTD_STATE_DIR/pending")
    journal="$MOTD_TRANSACTION_PARENT/$transaction/journal"
    case "$journal_case" in
        pending-directory) printf '%032x\n' 1 > "$MOTD_STATE_DIR/pending" ;;
        journal-transaction) sed -i 's/^transaction=.*/transaction=00000000000000000000000000000001/' "$journal" ;;
        generation-scope) initial=$(cat "$MOTD_STATE_DIR/initial.current"); sed -i "s/^previous_new=.*/previous_new=$initial/" "$journal" ;;
        generation-missing) sed -i 's/^previous_new=.*/previous_new=ffffffffffffffffffffffffffffffff/' "$journal" ;;
        old-new-mix) initial=$(cat "$MOTD_STATE_DIR/initial.current"); sed -i "s/^previous_old=.*/previous_old=$initial/" "$journal" ;;
    esac
    before=$(target_hash "$root")
    load_motd
    assert_fail "$journal_case pending/journal mismatch rejected" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "$journal_case mismatch changes no target"
    [[ -e "$MOTD_STATE_DIR/pending" ]] || fail "$journal_case evidence removed"
)
done

for tamper_case in content mode inode regular-to-symlink; do
(
    root="$TEST_DIR/stage-$tamper_case"; create_fixture "$root"; export_paths "$root"
    printf news > "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"; chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
    before=$(target_hash "$root")
    load_motd
    motd_transaction_phase_hook() {
        [[ "$1" == install-plan-ready ]] || return 0
        case "$tamper_case" in
            content) printf tampered > "${MOTD_TARGET_STAGE[motd]}" ;;
            mode) chmod 0600 "${MOTD_TARGET_STAGE[issue_net]}" ;;
            inode) cp "$MOTD_ETC_ROOT/update-motd.d/50-motd-news" "${MOTD_TARGET_STAGE[motd_news]}.replacement"; chmod 0644 "${MOTD_TARGET_STAGE[motd_news]}.replacement"; mv -Tf "${MOTD_TARGET_STAGE[motd_news]}.replacement" "${MOTD_TARGET_STAGE[motd_news]}" ;;
            regular-to-symlink) rm -f "${MOTD_TARGET_STAGE[issue_net]}"; ln -s "$root/elsewhere" "${MOTD_TARGET_STAGE[issue_net]}" ;;
        esac
    }
    motd_target_commit_hook() { : > "$root/commit-called"; }
    assert_fail "$tamper_case stage tamper rejected before commit" motd_run_locked_operation install
    [[ ! -e "$root/commit-called" ]] || fail "$tamper_case reached first formal commit"
    assert_eq "$before" "$(target_hash "$root")" "$tamper_case stage tamper changes no target"
    assert_no_motd_residue "$root"
)
done

(
    root="$TEST_DIR/stage-symlink-target"; create_fixture "$root"; export_paths "$root"
    printf external > "$root/external"; ln -sf "$root/external" "$MOTD_ETC_ROOT/issue"
    load_motd; motd_run_locked_operation install
    before=$(target_hash "$root")
    motd_transaction_phase_hook() {
        [[ "$1" == restore-plan-ready ]] || return 0
        rm -f "${MOTD_TARGET_STAGE[issue]}"; ln -s "$root/other" "${MOTD_TARGET_STAGE[issue]}"
    }
    motd_target_commit_hook() { : > "$root/commit-called"; }
    assert_fail "symlink target stage tamper rejected before restore commit" motd_run_locked_operation restore previous
    [[ ! -e "$root/commit-called" ]] || fail "symlink target tamper reached formal commit"
    assert_eq "$before" "$(target_hash "$root")" "symlink target tamper changes no target"
)

for native_id in uname motd_news; do
(
    root="$TEST_DIR/native-symlink-$native_id"; create_fixture "$root"; export_paths "$root"
    case "$native_id" in uname) native_path="$MOTD_ETC_ROOT/update-motd.d/10-uname" ;; motd_news) native_path="$MOTD_ETC_ROOT/update-motd.d/50-motd-news" ;; esac
    rm -f "$native_path"
    printf 'external-%s\n' "$native_id" > "$root/external-$native_id"; chmod 0755 "$root/external-$native_id"
    external_hash=$(sha256sum "$root/external-$native_id"); external_mode=$(stat -c %a "$root/external-$native_id")
    ln -s "$root/external-$native_id" "$native_path"
    load_motd
    motd_run_locked_operation install
    [[ ! -e "$native_path" && ! -L "$native_path" ]] || fail "$native_id symlink entry remains enabled"
    assert_eq "$external_hash" "$(sha256sum "$root/external-$native_id")" "$native_id external content unchanged"
    assert_eq "$external_mode" "$(stat -c %a "$root/external-$native_id")" "$native_id external mode unchanged"
    motd_run_locked_operation restore previous
    [[ -L "$native_path" && "$(readlink "$native_path")" == "$root/external-$native_id" ]] || fail "$native_id previous symlink not restored"
)
done

for kill_phase in transaction-snapshot-building transaction-final-moved target-committed-motd target-committed-issue_net target-committed-motd_news committed-cleanup committed-old-generation-cleaned committed-pending-removed; do
(
    root="$TEST_DIR/sigkill-$kill_phase"; create_fixture "$root"; export_paths "$root"
    printf news > "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"; chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
    bash -c '. "$1"; motd_run_locked_operation install' _ "$ROOT_DIR/tools/setup-motd.sh"
    before=$(target_hash "$root")
    rc=0
    KILL_PHASE="$kill_phase" bash "$TEST_DIR/sigkill-child.sh" "$ROOT_DIR/tools/setup-motd.sh" >/dev/null 2>&1 || rc=$?
    assert_eq 137 "$rc" "SIGKILL at $kill_phase terminates process"
    after_kill=$(target_hash "$root")
    load_motd
    motd_take_lock; motd_prepare_state_layout; motd_reconcile_state; motd_release_lock
    if [[ "$kill_phase" == committed-* ]]; then
        assert_eq "$after_kill" "$(target_hash "$root")" "committed cleanup SIGKILL does not roll back"
    else
        assert_eq "$before" "$(target_hash "$root")" "SIGKILL at $kill_phase rolls back to pre-transaction state"
    fi
    assert_eq 2 "$(generation_count "$MOTD_STATE_DIR/generations")" "SIGKILL at $kill_phase leaves bounded generations"
    assert_no_motd_residue "$root"
    motd_take_lock; motd_release_lock
)
done

(
    root="$TEST_DIR/generation-bounded"; create_fixture "$root"; export_paths "$root"
    load_motd
    for _ in {1..6}; do motd_run_locked_operation install; done
    assert_eq 2 "$(generation_count "$MOTD_STATE_DIR/generations")" "repeated install keeps two generations"
)

(
    root="$TEST_DIR/generation-commit-failure"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    before_count=$(generation_count "$MOTD_STATE_DIR/generations")
    motd_target_commit_hook() { [[ "$2" != issue_net ]]; }
    assert_fail "target commit failure returns nonzero for generation cleanup" motd_run_locked_operation install
    assert_eq "$before_count" "$(generation_count "$MOTD_STATE_DIR/generations")" "target commit failure leaves no orphan generation"
)

(
    root="$TEST_DIR/interop-module-tool"; create_fixture "$root"; export_paths "$root"
    original=$(target_hash "$root")
    bash -c '. "$1/modules/system-customize.sh"; ask_yes_no(){ return 0; }; motd_preview_hook(){ :; }; configure_motd' _ "$ROOT_DIR" >/dev/null
    printf changed > "$MOTD_ETC_ROOT/motd"
    bash -c '. "$1/tools/setup-motd.sh"; motd_run_locked_operation restore previous' _ "$ROOT_DIR"
    assert_eq "$original" "$(target_hash "$root")" "module install to tool previous restore"
    printf changed > "$MOTD_ETC_ROOT/motd"
    bash -c '. "$1/tools/setup-motd.sh"; motd_run_locked_operation restore initial' _ "$ROOT_DIR"
    assert_eq "$original" "$(target_hash "$root")" "module install to tool initial restore"
)

(
    root="$TEST_DIR/interop-tool-module"; create_fixture "$root"; export_paths "$root"
    original=$(target_hash "$root")
    bash -c '. "$1/tools/setup-motd.sh"; motd_run_locked_operation install' _ "$ROOT_DIR"
    printf between > "$MOTD_ETC_ROOT/motd"; between=$(target_hash "$root")
    bash -c '. "$1/modules/system-customize.sh"; ask_yes_no(){ return 0; }; motd_preview_hook(){ :; }; configure_motd' _ "$ROOT_DIR" >/dev/null
    bash -c '. "$1/modules/system-customize.sh"; motd_run_locked_operation restore previous' _ "$ROOT_DIR"
    assert_eq "$between" "$(target_hash "$root")" "tool install to module previous restore"
    printf changed > "$MOTD_ETC_ROOT/motd"
    bash -c '. "$1/modules/system-customize.sh"; motd_run_locked_operation restore initial' _ "$ROOT_DIR"
    assert_eq "$original" "$(target_hash "$root")" "tool install to module initial restore"
)


(
    root="$TEST_DIR/cleanup-old-generation-failure"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    old_previous=$(cat "$MOTD_STATE_DIR/previous.current"); blocked="$MOTD_STATE_DIR/generations/$old_previous"
    motd_cleanup_path_hook() { [[ "$1" != "$blocked" ]]; }
    assert_fail "old previous generation delete failure returns nonzero" motd_run_locked_operation install
    [[ -e "$MOTD_STATE_DIR/pending" ]] || fail "old generation delete failure lost pending journal"
    transaction=$(cat "$MOTD_STATE_DIR/pending"); grep -Fq 'phase=committed' "$MOTD_TRANSACTION_PARENT/$transaction/journal" || fail "old generation failure journal not committed"
    [[ -d "$blocked" ]] || fail "blocked old generation unexpectedly removed"
    motd_cleanup_path_hook() { :; }
    motd_run_locked_operation install
    [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "old generation cleanup retry left pending"
)

(
    root="$TEST_DIR/cleanup-rollback-generation-failure"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    current_initial=$(cat "$MOTD_STATE_DIR/initial.current"); current_previous=$(cat "$MOTD_STATE_DIR/previous.current")
    motd_cleanup_path_hook() {
        local name=${1##*/}
        if [[ "$1" == "$MOTD_STATE_DIR/generations/"* && "$name" != "$current_initial" && "$name" != "$current_previous" ]]; then return 1; fi
        return 0
    }
    motd_target_commit_hook() { [[ "$2" != issue_net ]]; }
    assert_fail "rollback generation delete failure returns nonzero" motd_run_locked_operation install
    [[ -e "$MOTD_STATE_DIR/pending" ]] || fail "rollback generation failure lost pending"
    transaction=$(cat "$MOTD_STATE_DIR/pending"); grep -Fq 'phase=rolledback' "$MOTD_TRANSACTION_PARENT/$transaction/journal" || fail "rollback generation failure journal not rolledback"
    motd_cleanup_path_hook() { :; }; motd_target_commit_hook() { :; }
    motd_run_locked_operation install
    [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "rolledback cleanup retry left pending"
    assert_eq 2 "$(generation_count "$MOTD_STATE_DIR/generations")" "rolledback cleanup retry restores bounded generations"
)

for hook_case in content-motd mode-issue_net inode-motd_news type-issue_net; do
(
    root="$TEST_DIR/hook-target-$hook_case"; create_fixture "$root"; export_paths "$root"
    printf news > "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"; chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
    before=$(target_hash "$root")
    load_motd
    motd_target_commit_hook() {
        local id="$2" stage replacement
        case "$hook_case:$id" in
            content-motd:motd) printf changed > "${MOTD_TARGET_STAGE[motd]}" ;;
            mode-issue_net:issue_net) chmod 0600 "${MOTD_TARGET_STAGE[issue_net]}" ;;
            inode-motd_news:motd_news)
                stage=${MOTD_TARGET_STAGE[motd_news]}; replacement="${stage}.replacement"
                cp "$stage" "$replacement"; chmod "${MOTD_STAGE_MODE[motd_news]}" "$replacement"; mv -Tf "$replacement" "$stage"
                ;;
            type-issue_net:issue_net) rm -f "${MOTD_TARGET_STAGE[issue_net]}"; ln -s "$root/other" "${MOTD_TARGET_STAGE[issue_net]}" ;;
        esac
        return 0
    }
    assert_fail "$hook_case target hook tamper rejected" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "$hook_case leaves formal targets unchanged"
    assert_no_motd_residue "$root"
)
done

(
    root="$TEST_DIR/hook-rollback-stage"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    before=$(target_hash "$root")
    motd_target_commit_hook() { [[ "$2" != issue_net ]]; }
    motd_rollback_hook() { [[ "$1" != motd ]] || printf tampered > "${MOTD_TARGET_STAGE[motd]}"; return 0; }
    assert_fail "rollback hook stage tamper rejected" motd_run_locked_operation install
    [[ -e "$MOTD_STATE_DIR/pending" ]] || fail "rollback hook tamper did not preserve pending journal"
    motd_target_commit_hook() { :; }; motd_rollback_hook() { :; }
    motd_run_locked_operation install
    [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "rollback hook retry left pending"
    assert_eq "$before" "$(target_hash "$root")" "rollback hook retry restores original group before next install"
)

for pointer_case in old-generation other-generation extra-line inode; do
(
    root="$TEST_DIR/pointer-hook-$pointer_case"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    before=$(target_hash "$root"); old_pointer=$(cat "$MOTD_STATE_DIR/previous.current"); before_count=$(generation_count "$MOTD_STATE_DIR/generations")
    motd_snapshot_commit_hook() {
        local scope="$1" generation="$2" kind="$3" stage other source
        [[ "$scope" == previous && "$kind" == pointer ]] || return 0
        stage=${MOTD_POINTER_STAGE_PATHS[${#MOTD_POINTER_STAGE_PATHS[@]}-1]}
        case "$pointer_case" in
            old-generation) printf '%s\n' "$old_pointer" > "$stage" ;;
            other-generation)
                other=11111111111111111111111111111111; source="$MOTD_STATE_DIR/generations/$generation"
                cp -a "$source" "$MOTD_STATE_DIR/generations/$other"
                sed -i "s/^generation=.*/generation=$other/" "$MOTD_STATE_DIR/generations/$other/manifest"
                MOTD_NEW_GENERATIONS+=("$other")
                printf '%s\n' "$other" > "$stage"
                ;;
            extra-line) printf 'extra\n' >> "$stage" ;;
            inode) cp "$stage" "${stage}.replacement"; chmod 0600 "${stage}.replacement"; mv -Tf "${stage}.replacement" "$stage" ;;
        esac
    }
    assert_fail "pointer hook $pointer_case rejected" motd_run_locked_operation install
    assert_eq "$old_pointer" "$(cat "$MOTD_STATE_DIR/previous.current")" "pointer hook $pointer_case preserves pointer"
    assert_eq "$before" "$(target_hash "$root")" "pointer hook $pointer_case preserves targets"
    assert_eq "$before_count" "$(generation_count "$MOTD_STATE_DIR/generations")" "pointer hook $pointer_case preserves generation count"
    assert_no_motd_residue "$root"
)
done

for pending_hook_case in id extra-line inode; do
(
    root="$TEST_DIR/pending-hook-$pending_hook_case"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    before=$(target_hash "$root")
    motd_transaction_phase_hook() {
        local phase="$1" stage
        [[ "$phase" == pending-publish ]] || return 0
        stage=${MOTD_PENDING_STAGE_PATHS[${#MOTD_PENDING_STAGE_PATHS[@]}-1]}
        case "$pending_hook_case" in
            id) printf '%032x\n' 1 > "$stage" ;;
            extra-line) printf 'extra\n' >> "$stage" ;;
            inode) cp "$stage" "${stage}.replacement"; chmod 0600 "${stage}.replacement"; mv -Tf "${stage}.replacement" "$stage" ;;
        esac
    }
    motd_target_commit_hook() { : > "$root/commit-called"; }
    assert_fail "pending publish hook $pending_hook_case rejected" motd_run_locked_operation install
    [[ ! -e "$root/commit-called" ]] || fail "pending hook $pending_hook_case reached formal target commit"
    assert_eq "$before" "$(target_hash "$root")" "pending hook $pending_hook_case preserves targets"
    [[ ! -e "$MOTD_STATE_DIR/pending" && ! -L "$MOTD_STATE_DIR/pending" ]] || fail "pending hook $pending_hook_case left pending"
    assert_no_motd_residue "$root"
)
done

for building_phase in transaction-snapshot-building capture-motd capture-issue_net capture-motd_news snapshot-commit transaction-final-move; do
(
    root="$TEST_DIR/building-fail-$building_phase"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    before=$(target_hash "$root"); before_pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"; before_count=$(generation_count "$MOTD_STATE_DIR/generations")
    motd_transaction_phase_hook() { case "$building_phase:$1" in transaction-snapshot-building:transaction-snapshot-building|snapshot-commit:snapshot-commit|transaction-final-move:transaction-final-move) return 1 ;; esac; return 0; }
    motd_snapshot_capture_hook() { [[ "$MOTD_TRANSACTION_LIFECYCLE" == building ]] || return 0; case "$building_phase:$1" in capture-motd:motd|capture-issue_net:issue_net|capture-motd_news:motd_news) return 1 ;; esac; return 0; }
    assert_fail "$building_phase ordinary failure returns nonzero" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "$building_phase ordinary failure preserves targets"
    assert_eq "$before_pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "$building_phase ordinary failure preserves pointers"
    assert_eq "$before_count" "$(generation_count "$MOTD_STATE_DIR/generations")" "$building_phase ordinary failure preserves generations"
    assert_no_motd_residue "$root"
    motd_take_lock; motd_release_lock
)
    for signal_name in HUP INT TERM; do
    (
        root="$TEST_DIR/building-$building_phase-$signal_name"; create_fixture "$root"; export_paths "$root"
        bash -c '. "$1"; motd_run_locked_operation install' _ "$ROOT_DIR/tools/setup-motd.sh"
        before=$(target_hash "$root"); before_pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"; before_count=$(generation_count "$MOTD_STATE_DIR/generations")
        rc=0
        env --default-signal=HUP,INT,TERM FAIL_PHASE="$building_phase" SIGNAL_NAME="$signal_name" bash "$TEST_DIR/building-signal-child.sh" "$ROOT_DIR/tools/setup-motd.sh" >/dev/null 2>&1 || rc=$?
        case "$signal_name" in HUP) expected=129 ;; INT) expected=130 ;; TERM) expected=143 ;; esac
        assert_eq "$expected" "$rc" "$building_phase $signal_name status"
        assert_eq "$before" "$(target_hash "$root")" "$building_phase $signal_name preserves targets"
        assert_eq "$before_pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "$building_phase $signal_name preserves pointers"
        assert_eq "$before_count" "$(generation_count "$MOTD_STATE_DIR/generations")" "$building_phase $signal_name preserves generations"
        assert_no_motd_residue "$root"
        bash -c '. "$1"; motd_take_lock; motd_release_lock' _ "$ROOT_DIR/tools/setup-motd.sh"
    )
    done
done

for previous_impl in tool module; do
(
    root="$TEST_DIR/previous-only-$previous_impl"; create_fixture "$root"; export_paths "$root"
    create_complete_legacy_scope previous
    case "$previous_impl" in tool) script="$ROOT_DIR/tools/setup-motd.sh" ;; module) script="$ROOT_DIR/modules/system-customize.sh" ;; esac
    # shellcheck source=/dev/null
    . "$script"
    motd_run_locked_operation restore previous
    [[ ! -e "$MOTD_STATE_DIR/initial.current" && ! -L "$MOTD_STATE_DIR/initial.current" ]] || fail "$previous_impl previous-only created initial pointer"
    [[ -e "$MOTD_STATE_DIR/previous.current" ]] || fail "$previous_impl previous-only missing previous pointer"
    motd_run_locked_operation restore previous
    [[ ! -e "$MOTD_STATE_DIR/pending" && -z "$(find "$MOTD_TRANSACTION_PARENT" -mindepth 1 -print -quit)" ]] || fail "$previous_impl repeated previous restore left transaction"
    motd_run_locked_operation install
    [[ -e "$MOTD_STATE_DIR/initial.current" && -e "$MOTD_STATE_DIR/previous.current" ]] || fail "$previous_impl install did not complete initial/previous pointers"
    assert_eq 2 "$(generation_count "$MOTD_STATE_DIR/generations")" "$previous_impl previous-only lifecycle bounded"
)
done

for time_direction in tool-module module-tool; do
(
    root="$TEST_DIR/timestamps-$time_direction"; create_fixture "$root"; export_paths "$root"
    printf news > "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"; chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
    for native in 10-uname 50-motd-news; do touch -a -d @1000000000 "$MOTD_ETC_ROOT/update-motd.d/$native"; touch -m -d @1000200000 "$MOTD_ETC_ROOT/update-motd.d/$native"; done
    expected_uname=$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/10-uname"); expected_news=$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/50-motd-news")
    case "$time_direction" in
        tool-module) install_script="$ROOT_DIR/tools/setup-motd.sh"; restore_script="$ROOT_DIR/modules/system-customize.sh" ;;
        module-tool) install_script="$ROOT_DIR/modules/system-customize.sh"; restore_script="$ROOT_DIR/tools/setup-motd.sh" ;;
    esac
    # shellcheck source=/dev/null
    . "$install_script"; motd_run_locked_operation install
    assert_eq "$expected_uname" "$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/10-uname")" "$time_direction install preserves uname timestamps"
    assert_eq "$expected_news" "$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/50-motd-news")" "$time_direction install preserves news timestamps"
    for native in 10-uname 50-motd-news; do touch -a -d @1100000000 "$MOTD_ETC_ROOT/update-motd.d/$native"; touch -m -d @1100200000 "$MOTD_ETC_ROOT/update-motd.d/$native"; done
    bash -c '. "$1"; motd_run_locked_operation restore previous' _ "$restore_script"
    assert_eq "$expected_uname" "$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/10-uname")" "$time_direction previous restores uname timestamps"
    assert_eq "$expected_news" "$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/50-motd-news")" "$time_direction previous restores news timestamps"
    for native in 10-uname 50-motd-news; do touch -a -d @1200000000 "$MOTD_ETC_ROOT/update-motd.d/$native"; touch -m -d @1200200000 "$MOTD_ETC_ROOT/update-motd.d/$native"; done
    bash -c '. "$1"; motd_run_locked_operation restore initial' _ "$restore_script"
    assert_eq "$expected_uname" "$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/10-uname")" "$time_direction initial restores uname timestamps"
    assert_eq "$expected_news" "$(stat -c %X:%Y "$MOTD_ETC_ROOT/update-motd.d/50-motd-news")" "$time_direction initial restores news timestamps"
)
done

for hidden_location in transactions generations root; do
    for hidden_kind in file symlink fifo dir; do
    (
        root="$TEST_DIR/hidden-$hidden_location-$hidden_kind"; create_fixture "$root"; export_paths "$root"
        load_motd; motd_run_locked_operation install
        case "$hidden_location" in transactions) parent="$MOTD_TRANSACTION_PARENT" ;; generations) parent="$MOTD_STATE_DIR/generations" ;; root) parent="$MOTD_STATE_DIR" ;; esac
        object="$parent/.evil-$hidden_kind"
        case "$hidden_kind" in file) printf evil > "$object" ;; symlink) ln -s "$root/missing" "$object" ;; fifo) mkfifo "$object" ;; dir) mkdir "$object" ;; esac
        before=$(target_hash "$root"); pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"
        if [[ "$hidden_kind" == file || "$hidden_kind" == fifo ]]; then operation=(install); else operation=(restore previous); fi
        assert_fail "$hidden_location hidden $hidden_kind rejected" motd_run_locked_operation "${operation[@]}"
        assert_eq "$before" "$(target_hash "$root")" "$hidden_location hidden $hidden_kind preserves targets"
        assert_eq "$pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "$hidden_location hidden $hidden_kind preserves pointers"
        [[ -e "$object" || -L "$object" ]] || fail "$hidden_location hidden $hidden_kind evidence removed"
        motd_take_lock; motd_release_lock
    )
    done
done

(
    root="$TEST_DIR/hidden-transaction-short"; create_fixture "$root"; export_paths "$root"
    load_motd; motd_run_locked_operation install
    printf evil > "$MOTD_TRANSACTION_PARENT/.123"
    before=$(target_hash "$root")
    assert_fail "transactions .123 rejected" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "transactions .123 preserves targets"
    [[ -e "$MOTD_TRANSACTION_PARENT/.123" ]] || fail "transactions .123 evidence removed"
    motd_take_lock; motd_release_lock
)

(
    transaction_block="$TEST_DIR/transaction-block"
    sed -n '/# === MOTD group transaction ===/,/^configure_motd()/p' "$ROOT_DIR/tools/setup-motd.sh" > "$transaction_block"
    if grep -Eq "stat .*%F|regular file|regular empty file|symbolic link" "$transaction_block"; then fail "MOTD transaction depends on localized stat type text"; fi
    pass "MOTD transaction avoids localized stat type text"
)

(
    root="$TEST_DIR/locale-types"; create_fixture "$root"; export_paths "$root"
    printf outside > "$root/outside"; rm -f "$MOTD_ETC_ROOT/issue"; ln -s "$root/outside" "$MOTD_ETC_ROOT/issue"
    create_complete_legacy_scope initial
    load_motd
    stat() {
        if [[ "$*" == *"%F"* ]]; then printf '本地化文件类型\n'; else command stat "$@"; fi
    }
    LANG=zh_CN.UTF-8 motd_run_locked_operation restore initial
    [[ -L "$MOTD_ETC_ROOT/issue" ]] || fail "localized stat wrapper broke symlink restore"
    assert_eq original "$(cat "$MOTD_ETC_ROOT/motd")" "localized stat wrapper preserves regular legacy import"
    LANG=zh_CN.UTF-8 bash -c '. "$1"; motd_run_locked_operation install' _ "$ROOT_DIR/modules/system-customize.sh"
)

for missing_command in bash chown flock ln od readlink sha256sum touch wc; do
(
    root="$TEST_DIR/module-missing-$missing_command"; create_fixture "$root"; export_paths "$root"
    before=$(target_hash "$root"); rc=0; mkdir "$root/bin"
    for available_command in apt-get apt-cache awk bash basename cat chmod chown cp curl df dirname dpkg flock grep hostname id install ln mkdir mktemp mv od readlink rm sed sha256sum sleep sort stat touch tr uname uptime wc; do
        [[ "$available_command" == "$missing_command" ]] && continue
        available_path=$(command -v "$available_command" || true)
        if [[ -n "$available_path" ]]; then ln -s "$available_path" "$root/bin/$available_command"
        else printf '#!/bin/sh\nexit 0\n' > "$root/bin/$available_command"; chmod 0755 "$root/bin/$available_command"; fi
    done
    PATH="$root/bin" /bin/bash -c '
        . "$1"
        require_root() { :; }
        main motd
    ' _ "$ROOT_DIR/modules/system-customize.sh" > "$root/output" 2>&1 || rc=$?
    assert_eq 1 "$rc" "module missing $missing_command fails before action"
    grep -Fq "缺少必要命令: $missing_command" "$root/output" || fail "module missing $missing_command not reported"
    pass "module preflight reports missing $missing_command"
    assert_eq "$before" "$(target_hash "$root")" "module missing $missing_command preserves MOTD"
    [[ ! -e "$MOTD_STATE_DIR" && ! -e "$MOTD_LOCK_FILE" ]] || fail "module missing $missing_command created lock/state"
)
done

grep -Fq 'error "缺少必要命令: $required_command"' "$ROOT_DIR/modules/system-customize.sh" || fail "module missing-command error output branch absent"
pass "module dependency preflight retains missing-command output"


for noop_impl in tool module; do
    for noop_created_type in regular symlink fifo; do
    (
        root="$TEST_DIR/noop-absent-$noop_impl-$noop_created_type"; create_fixture "$root"; export_paths "$root"
        path="$MOTD_ETC_ROOT/update-motd.d/50-motd-news"; before=$(target_hash "$root")
        if [[ "$noop_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
        motd_target_commit_hook() { if [[ "$2" == motd_news ]]; then case "$noop_created_type" in regular) printf created > "$3"; chmod 0755 "$3" ;; symlink) ln -s "$root/external" "$3" ;; fifo) mkfifo "$3" ;; esac; fi; return 0; }
        assert_fail "$noop_impl absent noop rejects $noop_created_type creation" motd_run_locked_operation install
        assert_eq "$before" "$(target_hash "$root")" "$noop_impl absent noop $noop_created_type rolls back group"
        [[ ! -e "$path" && ! -L "$path" ]] || fail "$noop_impl absent noop $noop_created_type left created object"
        assert_no_motd_residue "$root"; motd_take_lock; motd_release_lock
    )
    done
done

for noop_impl in tool module; do
    for noop_change in regular-content regular-mode regular-inode regular-symlink symlink-target absent-regular; do
    (
        root="$TEST_DIR/noop-unknown-$noop_impl-$noop_change"; create_fixture "$root"; export_paths "$root"
        printf '# linux-setup:managed-motd\n' > "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"; chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"
        if [[ "$noop_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
        motd_run_locked_operation install
        case "$noop_change" in regular-content|regular-symlink) target_id=motd ;; regular-mode) target_id=issue ;; regular-inode) target_id=custom_welcome ;; symlink-target) target_id="uname"; rm -f "${MOTD_PATH_BY_ID[$target_id]}"; ln -s "$root/link-one" "${MOTD_PATH_BY_ID[$target_id]}" ;; absent-regular) target_id=motd_news ;; esac
        before=$(target_hash "$root")
        motd_target_commit_hook() { local id="$2" path="$3" replacement; [[ "$id" == "$target_id" ]] || return 0; case "$noop_change" in regular-content) printf changed > "$path" ;; regular-mode) chmod 0600 "$path" ;; regular-inode) replacement="${path}.replacement"; cp "$path" "$replacement"; chmod 0755 "$replacement"; mv -Tf "$replacement" "$path" ;; regular-symlink) rm -f "$path"; ln -s "$root/other" "$path" ;; symlink-target) rm -f "$path"; ln -s "$root/link-two" "$path" ;; absent-regular) printf created > "$path"; chmod 0755 "$path" ;; esac; return 0; }
        assert_fail "$noop_impl unknown noop rejects $noop_change" motd_run_locked_operation restore initial
        assert_eq "$before" "$(target_hash "$root")" "$noop_impl unknown noop $noop_change rolls back group"
        assert_no_motd_residue "$root"; motd_take_lock; motd_release_lock
    )
    done
done

for group_impl in tool module; do
    for group_change in motd-content issue-mode custom-inode; do
    (
        root="$TEST_DIR/final-group-$group_impl-$group_change"; create_fixture "$root"; export_paths "$root"; before=$(target_hash "$root")
        if [[ "$group_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
        motd_transaction_phase_hook() { local phase="$1" path replacement; [[ "$phase" == target-committed-motd_news ]] || return 0; case "$group_change" in motd-content) printf changed > "$MOTD_ETC_ROOT/motd" ;; issue-mode) chmod 0600 "$MOTD_ETC_ROOT/issue" ;; custom-inode) path="$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"; replacement="${path}.replacement"; cp "$path" "$replacement"; chmod 0755 "$replacement"; mv -Tf "$replacement" "$path" ;; esac; }
        assert_fail "$group_impl final group rejects $group_change" motd_run_locked_operation install
        assert_eq "$before" "$(target_hash "$root")" "$group_impl final group $group_change rolls back all targets"
        [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "$group_impl final group $group_change left pending"
        assert_no_motd_residue "$root"; motd_take_lock; motd_release_lock
    )
    done
done

for illegal_legacy_name in motd.previous-unknown issue.previous-unknown motd.invalid-backup evil.initial-backup; do
(
    root="$TEST_DIR/legacy-name-${illegal_legacy_name//[^a-zA-Z0-9]/-}"; create_fixture "$root"; export_paths "$root"; load_motd; motd_run_locked_operation install
    object="$MOTD_STATE_DIR/$illegal_legacy_name"; printf invalid > "$object"; chmod 0600 "$object"; before=$(target_hash "$root"); pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"
    assert_fail "illegal legacy name $illegal_legacy_name rejected" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "illegal legacy name $illegal_legacy_name preserves targets"
    assert_eq "$pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "illegal legacy name $illegal_legacy_name preserves pointers"
    [[ -e "$object" || -L "$object" ]] || fail "illegal legacy name $illegal_legacy_name evidence removed"; [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "illegal legacy name $illegal_legacy_name created pending"; motd_take_lock; motd_release_lock
)
done

for legacy_backup_kind in directory fifo socket writable wrong-owner wrong-gid device; do
(
    root="$TEST_DIR/legacy-backup-$legacy_backup_kind"; create_fixture "$root"; export_paths "$root"; load_motd; motd_run_locked_operation install; object="$MOTD_STATE_DIR/motd.initial-backup"
    case "$legacy_backup_kind" in
        directory) mkdir "$object" ;; fifo) mkfifo "$object" ;;
        socket) if command -v python3 >/dev/null 2>&1; then python3 - "$object" <<'PY'
import socket,sys
s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()
PY
        else pass "socket legacy test skipped without python3"; exit 0; fi ;;
        writable) printf bad > "$object"; chmod 0666 "$object" ;;
        wrong-owner) if (( EUID == 0 )); then printf bad > "$object"; chmod 0600 "$object"; chown "$((MOTD_TRUSTED_UID+1)):$MOTD_TRUSTED_GID" "$object"; else pass "wrong-owner legacy test skipped without privilege"; exit 0; fi ;;
        wrong-gid) if (( EUID == 0 )); then printf bad > "$object"; chmod 0600 "$object"; chown "$MOTD_TRUSTED_UID:$((MOTD_TRUSTED_GID+1))" "$object"; else pass "wrong-gid legacy test skipped without privilege"; exit 0; fi ;;
        device) if (( EUID == 0 )) && mknod "$object" c 1 3 2>/dev/null; then :; else pass "device legacy test skipped without privilege"; exit 0; fi ;;
    esac
    before=$(target_hash "$root"); pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"
    assert_fail "legacy backup $legacy_backup_kind rejected" motd_run_locked_operation restore initial
    assert_eq "$before" "$(target_hash "$root")" "legacy backup $legacy_backup_kind preserves targets"
    assert_eq "$pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "legacy backup $legacy_backup_kind preserves pointers"
    [[ -e "$object" || -L "$object" ]] || fail "legacy backup $legacy_backup_kind evidence removed"; [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "legacy backup $legacy_backup_kind created pending"; motd_take_lock; motd_release_lock
)
done

for legacy_marker_name in motd.initial-absent issue.initial-unknown motd.previous-absent; do
    for legacy_marker_kind in symlink directory fifo writable; do
    (
        root="$TEST_DIR/legacy-marker-${legacy_marker_name//[^a-zA-Z0-9]/-}-$legacy_marker_kind"; create_fixture "$root"; export_paths "$root"; load_motd; motd_run_locked_operation install; object="$MOTD_STATE_DIR/$legacy_marker_name"
        case "$legacy_marker_kind" in symlink) ln -s "$root/missing" "$object" ;; directory) mkdir "$object" ;; fifo) mkfifo "$object" ;; writable) printf bad > "$object"; chmod 0666 "$object" ;; esac
        before=$(target_hash "$root"); pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"
        assert_fail "legacy marker $legacy_marker_name $legacy_marker_kind rejected" motd_run_locked_operation install
        assert_eq "$before" "$(target_hash "$root")" "legacy marker $legacy_marker_name $legacy_marker_kind preserves targets"
        assert_eq "$pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "legacy marker $legacy_marker_name $legacy_marker_kind preserves pointers"
        [[ -e "$object" || -L "$object" ]] || fail "legacy marker $legacy_marker_name $legacy_marker_kind evidence removed"; [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "legacy marker $legacy_marker_name $legacy_marker_kind created pending"; motd_take_lock; motd_release_lock
    )
    done
done

(
    root="$TEST_DIR/legal-state-root-legacy"; create_fixture "$root"; export_paths "$root"; mkdir -p "$MOTD_STATE_DIR"; chmod 0700 "$MOTD_STATE_DIR"
    cp -a "$MOTD_ETC_ROOT/motd" "$MOTD_STATE_DIR/motd.initial-backup"; printf target > "$root/symlink-target"; ln -s "$root/symlink-target" "$MOTD_STATE_DIR/issue.initial-backup"
    : > "$MOTD_STATE_DIR/issue.net.initial-absent"; chmod 0600 "$MOTD_STATE_DIR/issue.net.initial-absent"; : > "$MOTD_STATE_DIR/00-custom-welcome.initial-unknown"; chmod 0600 "$MOTD_STATE_DIR/00-custom-welcome.initial-unknown"
    cp -a "$MOTD_ETC_ROOT/update-motd.d/10-uname" "$MOTD_STATE_DIR/10-uname.initial-backup"; : > "$MOTD_STATE_DIR/50-motd-news.initial-absent"; chmod 0600 "$MOTD_STATE_DIR/50-motd-news.initial-absent"
    touch -a -d @1000000000 "$MOTD_STATE_DIR/motd.initial-backup"; touch -m -d @1000200000 "$MOTD_STATE_DIR/motd.initial-backup"; legacy_times=$(stat -c %X:%Y "$MOTD_STATE_DIR/motd.initial-backup")
    load_motd; motd_run_locked_operation restore initial
    [[ -L "$MOTD_ETC_ROOT/issue" && "$(readlink "$MOTD_ETC_ROOT/issue")" == "$root/symlink-target" ]] || fail "legal state root symlink backup not imported"
    assert_eq original "$(cat "$MOTD_ETC_ROOT/motd")" "legal state root regular backup imported"; [[ -e "$MOTD_STATE_DIR/initial.current" ]] || fail "legal state root import did not publish initial pointer"
    assert_eq "$legacy_times" "$(stat -c %X:%Y "$MOTD_STATE_DIR/motd.initial-backup")" "legacy root metadata validation/import preserves timestamps"; pass "legal state root regular, symlink, and markers import"
)

run_rollback_damage_cases tool

run_rollback_damage_cases module

for rollback_impl in tool module; do
(
    root="$TEST_DIR/rollback-final-success-$rollback_impl"; create_fixture "$root"; export_paths "$root"
    if [[ "$rollback_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
    motd_run_locked_operation install; printf 'normal-pre-run\n' > "$MOTD_ETC_ROOT/motd"; before=$(target_hash "$root")
    motd_target_commit_hook() { [[ "$2" != issue_net ]]; }
    assert_fail "$rollback_impl normal rollback still returns original operation failure" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "$rollback_impl normal rollback final group succeeds"
    [[ ! -e "$MOTD_STATE_DIR/pending" && -z "$(find "$MOTD_TRANSACTION_PARENT" -mindepth 1 -print -quit)" ]] || fail "$rollback_impl normal rollback left journal"
    assert_no_motd_residue "$root"
)
done


# === 中文上次登录 hook（--last-login、PAM 插入、单一 sshd drop-in）===
# 全部在合成 fixture 内，不读真实 lastlog、不碰现役服务。
mkdir "$TEST_DIR/login-bin"
cat >"$TEST_DIR/login-bin/lslogins"<<'LSLOGINS'
#!/usr/bin/env bash
# 与 Debian 13 现场一致：--help 只列 --lastlog/--lastlog2，功能上接受 *-file。
if [[ "${1:-}" == --help ]]; then
    printf '%s\n' ' --wtmp-file <path> --lastlog <path> --lastlog2 <path>' \
        ' --time-format <type> --raw --noheadings --notruncate --output <list> --logins <list>'
    exit 0
fi
# 旧版 util-linux 模拟：不认 --lastlog-file/--lastlog2-file，只认 --lastlog。
if [[ "${LSLOGINS_FIXTURE_HELP:-full}" != full ]]; then
    for arg in "$@"; do
        case "$arg" in
            --lastlog-file|--lastlog2-file) echo "lslogins: unrecognized option '$arg'" >&2; exit 1 ;;
            --lastlog) [[ "${LSLOGINS_FIXTURE_HELP:-full}" != neither ]] || exit 1 ;;
        esac
    done
fi
[[ -n "${LSLOGINS_FIXTURE:-}" ]] || exit 1
cat -- "$LSLOGINS_FIXTURE"
LSLOGINS
cat >"$TEST_DIR/login-bin/sshd"<<'SSHD'
#!/usr/bin/env bash
[[ -n "${SSHD_FIXTURE_LOG:-}" ]] && printf '%s\n' "$*" >>"$SSHD_FIXTURE_LOG"
case "$1" in
    -t) [[ "${SSHD_FIXTURE_T:-ok}" == ok ]] ;;
    -T) [[ "${SSHD_FIXTURE_T:-ok}" == ok ]] && {
            printf 'usepam %s\n' "${SSHD_FIXTURE_USEPAM:-yes}"
            printf 'printlastlog %s\n' "${SSHD_FIXTURE_PRINTLASTLOG:-no}"
        } ;;
    *) exit 1 ;;
esac
SSHD
cat >"$TEST_DIR/login-bin/reload-stub"<<'RELOAD'
#!/usr/bin/env bash
[[ -n "${SSHD_FIXTURE_LOG:-}" ]] && printf 'reload %s\n' "$1" >>"$SSHD_FIXTURE_LOG"
if [[ "${MOTD_LOGIN_RELOAD_RESULT:-ok}" == ok ]]; then
    exit 0
fi
# 失败只消耗一次，便于用例验证重试路径。
MOTD_LOGIN_RELOAD_RESULT=ok
exit 1
RELOAD
chmod 0700 "$TEST_DIR/login-bin/lslogins" "$TEST_DIR/login-bin/sshd" "$TEST_DIR/login-bin/reload-stub"

login_fixture() {
    local root="$1" hist="$2"
    create_fixture "$root"; export_paths "$root"
    cp "$TEST_DIR/t" "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"
    mkdir -m 0700 "$MOTD_ETC_ROOT/pam.d" "$MOTD_ETC_ROOT/ssh" "$MOTD_ETC_ROOT/ssh/sshd_config.d"
    printf '%s\n' \
        '@include common-auth' \
        'session    optional     pam_motd.so  motd=/run/motd.dynamic' \
        'session    optional     pam_motd.so noupdate' \
        'session    optional     pam_mail.so standard noenv # [1]' >"$MOTD_ETC_ROOT/pam.d/sshd"
    : >"$MOTD_ETC_ROOT/ssh/sshd_config.d/50-cloud-init.conf"
    printf '%s\n' "$hist" >"$root/lslogins.out"
    chmod 0600 "$root/lslogins.out"
    : >"$root/pam_exec.so"
    LSLOGINS_FIXTURE="$root/lslogins.out"
    SSHD_FIXTURE_LOG="$root/sshd.log"
    MOTD_LOGIN_PAM_EXEC="$root/pam_exec.so"
    MOTD_LOGIN_SSH_SERVICE=sshd.service
    MOTD_LOGIN_RELOAD_STUB="$TEST_DIR/login-bin/reload-stub"
    export LSLOGINS_FIXTURE SSHD_FIXTURE_LOG MOTD_LOGIN_PAM_EXEC MOTD_LOGIN_SSH_SERVICE MOTD_LOGIN_RELOAD_STUB
    export SSHD_FIXTURE_T=ok SSHD_FIXTURE_PRINTLASTLOG=no SSHD_FIXTURE_USEPAM=yes
    # stub 目录前置：任何用例都不会落到真实 lslogins/sshd，避免读取真实登录记录。
    PATH="$TEST_DIR/login-bin:$PATH"
    export PATH
    : >"$root/sshd.log"
}
login_payload() { COLUMNS=80 PAM_USER="$1" PATH="$TEST_DIR/login-bin:$PATH" bash "$TEST_DIR/t" --last-login 2>&1; }

(
    root="$TEST_DIR/login-ipv4"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    [[ -f "$MOTD_LOGIN_PAM_SERVICE" ]] || fail "fixture pam service missing"
    motd_login_hook_install >/dev/null 2>&1
    grep -Fq 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE" || fail "PAM hook not inserted"
    grep -Fq '# linux-setup:managed-last-login' "$MOTD_LOGIN_DROPIN" || fail "sshd drop-in not written"
    grep -Fxq 'PrintLastLog no' "$MOTD_LOGIN_DROPIN" || fail "drop-in must set PrintLastLog no"
    [[ "$(grep -c 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE")" == 1 ]] || fail "hook must be inserted once"
    awk '/pam_motd\.so/{m=NR} /linux-setup:last-login-hook/{h=NR} END{exit !(h==m+1)}' "$MOTD_LOGIN_PAM_SERVICE" || fail "hook must directly follow the last pam_motd line"
    # 只 reload 活动服务，且必须是在 sshd 校验通过之后。
    grep -Fxq 'reload sshd.service' "$SSHD_FIXTURE_LOG" || fail "install must reload the active ssh service"
    pass "login hook installs one PAM line after pam_motd and one managed drop-in"
)
(
    root="$TEST_DIR/login-idempotent"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    motd_login_hook_install >/dev/null 2>&1
    after_first=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$after_first" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "second install must not add a second PAM line"
    assert_eq 1 "$(grep -c 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE")" "hook stays single"
    pass "install is idempotent and keeps one managed PAM line"
)
(
    root="$TEST_DIR/login-admin-exec"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    printf '%s\n' 'session optional pam_exec.so /usr/local/bin/admin-hook' >>"$MOTD_LOGIN_PAM_SERVICE"
    before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "admin pam_exec must block the hook"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "admin pam_exec conflict must not disable the English message"
    pass "administrator pam_exec line keeps prior state"
)
(
    root="$TEST_DIR/login-ipv6"; login_fixture "$root" '2026-12-01T03:25:52+08:00 2001:db8::42'
    load_motd; motd_login_hook_install >/dev/null 2>&1
    out=$(login_payload root); plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *'上次登录 2026-12-01 03:25:52'* ]] || fail "IPv6 last-login time line"
    [[ "$plain" == *'来源 IP  2001:db8::42'* ]] || fail "IPv6 source uses 来源 IP"
    [[ "$out" == *$'\033[39m2026-12-01 03:25:52'* ]] || fail "last-login time must inherit the default foreground"
    [[ "$out" != *$'\033[38;'* ]] || fail "last-login must not carry a fixed RGB foreground"
    [[ "$out" == *$'\033[35m2001:db8::42'* ]] || fail "source must use theme magenta"
    ! printf '%s' "$plain" | grep -q '欢迎登录\|系统  \|内核' || fail "--last-login must not repeat the welcome panel"
    # 底部横线只在 PAM 登录渲染路径出现：位于登录记录之后、比两条记录都靠下。
    rule_line=$(printf '%s\n' "$plain" | grep -n '^━' | tail -1 | cut -d: -f1)
    [[ -n "$rule_line" ]] || fail "login path must end with a heavy rule"
    assert_eq 3 "$rule_line" "bottom rule follows the login record"
    assert_eq "$(printf '━%.0s' {1..38})" "$(printf '%s\n' "$plain" | sed -n "${rule_line}p")" "bottom rule is 38 heavy cells"
    pass "IPv4/IPv6 time and source render in the approved colours"
)
(
    root="$TEST_DIR/login-hostname"; login_fixture "$root" '2026-12-01T03:25:52+08:00 build.example.internal'
    load_motd; out=$(login_payload root); plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *'来源     build.example.internal'* ]] || fail "hostname source uses 来源 label"
    [[ "$plain" != *'来源 IP'* ]] || fail "hostname must not be labelled 来源 IP"
    pass "hostname source uses 来源"
)
(
    root="$TEST_DIR/login-nohistory"; login_fixture "$root" ''
    load_motd; out=$(login_payload root)
    plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    assert_eq "$(printf '━%.0s' {1..38})" "$plain" "missing history prints only the bottom rule"
    [[ "$out" == *$'\033[39m'* ]] || fail "bottom rule must inherit the default foreground"
    pass "missing history keeps the bottom rule only"
)
(
    root="$TEST_DIR/login-ipnohost"; login_fixture "$root" '2026-12-01T03:25:52+08:00 '
    load_motd; out=$(login_payload root); plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *'上次登录 2026-12-01 03:25:52'* ]] || fail "missing source must still print time"
    [[ "$plain" != *'来源'* ]] || fail "missing source must omit the source row"
    pass "missing source prints only the timestamp"
)
(
    root="$TEST_DIR/login-nodep"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    # 空 PATH：command -v lslogins 失败，安装器必须在触碰任何文件前退出；
    # 不用 mv 造缺失，避免回退到宿主的真实 lslogins 读真实 lastlog。
    before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE"); before_hash=$(sha256sum "$MOTD_LOGIN_PAM_SERVICE")
    PATH= motd_login_hook_install >/dev/null 2>&1
    export LSLOGINS_FIXTURE_HELP=old
    # 旧版只有 --lastlog：探测走 legacy 分支仍视为可用，不应静默跳过。
    motd_login_hook_supported || fail "legacy lslogins with --lastlog must still be supported"
    out=$(login_payload root); plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *'上次登录 2026-12-01 03:25:52'* ]] || fail "legacy lslogins fallback must render"
    export LSLOGINS_FIXTURE_HELP=full
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "missing dependency leaves PAM untouched"
    assert_eq "$before_hash" "$(sha256sum "$MOTD_LOGIN_PAM_SERVICE")" "missing dependency leaves PAM bytes"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "missing dependency must not disable the English message"
    [[ ! -e "$MOTD_LOGIN_STATE_DIR" ]] || fail "missing dependency must not create hook state"
    pass "missing dependency keeps the original English message"
)
(
    root="$TEST_DIR/login-nocap"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    before_hash=$(sha256sum "$MOTD_LOGIN_PAM_SERVICE")
    # 现代与 legacy 参数都不被接受：必须在写任何文件前放弃。
    LSLOGINS_FIXTURE_HELP=neither motd_login_hook_install >/dev/null 2>&1
    [[ ! -e "$MOTD_LOGIN_DROPIN" && ! -e "$MOTD_LOGIN_STATE_DIR" ]] || fail "unsupported lslogins must not install"
    assert_eq "$before_hash" "$(sha256sum "$MOTD_LOGIN_PAM_SERVICE")" "unsupported lslogins leaves PAM untouched"
    pass "unsupported lslogins keeps the original English message"
)
(
    root="$TEST_DIR/login-conflict"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    rm -f "$MOTD_LOGIN_PAM_SERVICE"
    printf '%s\n' 'session optional pam_unix.so' >"$MOTD_LOGIN_PAM_SERVICE"
    motd_login_hook_install >/dev/null 2>&1
    grep -Fq 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE" && fail "admin PAM without anchor must be left alone"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "no drop-in without a valid anchor"
    pass "administrator PAM conflict keeps prior state"
)
(
    root="$TEST_DIR/login-sshd-fail"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    export SSHD_FIXTURE_T=fail
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "sshd -t failure restores PAM"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "sshd -t failure must remove the drop-in"
    export SSHD_FIXTURE_T=ok
    pass "sshd validation failure rolls back and keeps English"
)
(
    root="$TEST_DIR/login-printlastlog"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd; before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    export SSHD_FIXTURE_PRINTLASTLOG=yes
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "unconfirmed PrintLastLog restores PAM"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "unconfirmed PrintLastLog must not stay installed"
    export SSHD_FIXTURE_PRINTLASTLOG=no
    pass "sshd -T must confirm PrintLastLog no before suppressing English"
)
(
    root="$TEST_DIR/login-usepam-off"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd; before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    export SSHD_FIXTURE_USEPAM=no
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "UsePAM no restores PAM"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "UsePAM no must not disable the English message"
    export SSHD_FIXTURE_USEPAM=yes
    pass "english is only suppressed when the effective config uses PAM"
)
(
    root="$TEST_DIR/login-residue"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    : >"$MOTD_ETC_ROOT/pam.d/.linux-setup-last-login.pam.0123456789abcdef0123456789abcdef"
    motd_login_hook_install >/dev/null 2>&1
    [[ ! -e "$MOTD_ETC_ROOT/pam.d/.linux-setup-last-login.pam.0123456789abcdef0123456789abcdef" ]] || fail "trusted residue must be cleaned"
    grep -Fq 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE" || fail "install must proceed after cleaning residue"
    pass "crash residue next to /etc targets is cleaned before writing"
)
(
    root="$TEST_DIR/login-rollback"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    pam_before=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    motd_login_hook_install >/dev/null 2>&1
    [[ -e "$MOTD_LOGIN_DROPIN" ]] || fail "rollback fixture did not install"
    motd_login_hook_restore >/dev/null 2>&1
    assert_eq "$pam_before" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "restore reinstates PAM byte-for-byte"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "restore removes the drop-in it created"
    [[ ! -e "$MOTD_LOGIN_STATE_DIR" ]] || fail "restore removes the hook state dir"
    pass "restore reverses the drop-in before the PAM edit"
)
(
    root="$TEST_DIR/login-preserve-existing"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    printf '# admin drop-in\nPrintLastLog yes\n' >"$MOTD_LOGIN_DROPIN"
    before_dropin=$(cat "$MOTD_LOGIN_DROPIN"); before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$before_dropin" "$(cat "$MOTD_LOGIN_DROPIN")" "admin drop-in is left untouched"
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "admin drop-in conflict leaves PAM untouched"
    motd_login_hook_restore >/dev/null 2>&1
    assert_eq "$before_dropin" "$(cat "$MOTD_LOGIN_DROPIN")" "restore does not touch an admin drop-in"
    pass "administrator drop-in blocks the hook and survives untouched"
)
(
    root="$TEST_DIR/login-admin-edit-after"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    motd_login_hook_install >/dev/null 2>&1
    printf 'PasswordAuthentication no\n' >>"$MOTD_LOGIN_DROPIN"
    grep -Fq 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE" || fail "fixture did not install"
    motd_login_hook_restore >/dev/null 2>&1 || fail "restore after admin edit failed"
    assert_eq 'PasswordAuthentication no' "$(cat "$MOTD_LOGIN_DROPIN")" "admin lines added after install survive restore"
    ! grep -Fq 'PrintLastLog no' "$MOTD_LOGIN_DROPIN" || fail "only the managed block is stripped"
    pass "recovery keeps administrator edits made after install"
)
(
    root="$TEST_DIR/login-reload-install-fail"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    before_pam=$(cat "$MOTD_LOGIN_PAM_SERVICE")
    export MOTD_LOGIN_RELOAD_RESULT=fail
    motd_login_hook_install >/dev/null 2>&1
    assert_eq "$before_pam" "$(cat "$MOTD_LOGIN_PAM_SERVICE")" "reload failure restores PAM"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "reload failure must remove the drop-in"
    [[ ! -e "$MOTD_LOGIN_STATE_DIR" ]] || fail "reload failure must clear hook state"
    export MOTD_LOGIN_RELOAD_RESULT=ok
    pass "failed reload rolls the disk back to the English message"
)
(
    root="$TEST_DIR/login-reload-restore-fail"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    motd_login_hook_install >/dev/null 2>&1
    export MOTD_LOGIN_RELOAD_RESULT=fail
    ! motd_login_hook_restore >/dev/null 2>&1 || fail "restore must report failure when reload fails"
    grep -Fq 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE" || fail "failed restore must keep the PAM hook"
    [[ ! -e "$MOTD_LOGIN_DROPIN" ]] || fail "failed restore must already have the English drop-in back"
    export MOTD_LOGIN_RELOAD_RESULT=ok
    motd_login_hook_restore >/dev/null 2>&1 || fail "restore must succeed once reload works"
    ! grep -Fq 'linux-setup:last-login-hook' "$MOTD_LOGIN_PAM_SERVICE" || fail "retried restore removes the hook"
    pass "restore reloads the English message before dropping the PAM hook"
)
(
    root="$TEST_DIR/login-legacy-snapshot"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    motd_run_locked_operation install
    # 旧版本快照没有 hook 状态目录，恢复必须只处理 MOTD 组而不猜 hook 历史。
    motd_login_hook_restore >/dev/null 2>&1
    motd_run_locked_operation restore previous
    assert_eq original "$(cat "$MOTD_ETC_ROOT/motd")" "legacy snapshot restore keeps working"
    pass "legacy snapshot without hook state restores cleanly"
)
printf 'All MOTD rollback final validation tests passed.\n'
