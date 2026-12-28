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
    local rollback_impl=$1 rollback_damage root template
    template="$TEST_DIR/rollback-damage-template-$rollback_impl"
    (
        create_fixture "$template"; export_paths "$template"
        if [[ "$rollback_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
        motd_run_locked_operation install
    )
    for rollback_damage in motd-content issue-mode custom-inode absent-regular absent-symlink absent-fifo symlink-target; do
    (
        root="$TEST_DIR/rollback-final-$rollback_impl-$rollback_damage"
        cp -a "$template" "$root" || fail "rollback damage $rollback_impl $rollback_damage template restore"
        export_paths "$root"
        if [[ "$rollback_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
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
assert_eq c68dde054fe391b94d897efa161cafc3026b878605a4823e31713fcc7aa32228 "$(sha256sum "$TEST_DIR/t"|awk '{print $1}')" "payload hash"

# 版式断言统一用稳定夹具：固定 uptime/内存/根盘/CPU 采样/型号，避免宿主实时值改变断行位置。
rm -rf "$TEST_DIR/bin-stable"
mkdir "$TEST_DIR/bin-stable"
cat >"$TEST_DIR/bin-stable/hostname"<<'HOST'
#!/usr/bin/env bash
printf '%s\n' 'motd-stable-host'
HOST
cat >"$TEST_DIR/bin-stable/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  AMD EPYC-Milan' 'CPU(s):  16' 'Thread(s) per core:  1' 'Core(s) per socket:  16' 'Socket(s):  1' 'Hypervisor vendor:  KVM'
LSCPU
cat >"$TEST_DIR/bin-stable/motd-fixture"<<'FIXTURE'
#!/usr/bin/env bash
sleep() {
    if [[ "$#" -eq 1 && "$1" == "0.2" ]]; then
        return 0
    fi
    command sleep "$@"
}
awk() {
    case "${!#}" in
        /proc/uptime) printf '%s\n' '86400.42 0.00 0.00' | command awk "${@:1:$#-1}" ;;
        /proc/meminfo) printf '%s\n' 'MemTotal: 32768000 kB' 'MemAvailable: 16384000 kB' | command awk "${@:1:$#-1}" ;;
        /proc/stat)
            n=0; [[ -f "$STATFILE" ]] && n=$(cat "$STATFILE")
            n=$((n+1)); printf '%s' "$n" >"$STATFILE"
            if (( n % 2 == 1 )); then v='cpu  200 0 200 1600 0 0 0 0'; else v='cpu  300 0 300 1600 0 0 0 0'; fi
            printf '%s\n' "$v" | command awk "${@:1:$#-1}" ;;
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
chmod 0700 "$TEST_DIR/bin-stable/hostname" "$TEST_DIR/bin-stable/lscpu" "$TEST_DIR/bin-stable/motd-fixture"
printf '0' >"$TEST_DIR/stat"
export STATFILE="$TEST_DIR/stat"
expected_host=motd-stable-host
strip_ansi(){ sed -E $'s/\033\\[[0-9;]*m//g'; }
trim_rows(){ strip_ansi | sed 's/[[:space:]]*$//' | sed '/^$/d'; }
row(){ trim_rows | grep -m1 -E -- "^$1"; }
bar_text(){
    local text="$1"
    [[ "$text" == *'['*']'* ]] || { printf ''; return 0; }
    text=${text#*[}
    printf '%s' "${text%%]*}"
}
run_stable(){ COLUMNS="$1" TERM=xterm-256color PATH="$TEST_DIR/bin-stable:$PATH" bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t"; }

# 独立宽度判据：用 coreutils 在 UTF-8 locale 下算显示列宽，不复刻载荷内部算法。
widest_line(){
    local line max=0 w; while IFS= read -r line; do
        line=$(printf '%s' "$line"|strip_ansi)
        w=$(printf '%s\n' "$line"|LC_ALL=C.UTF-8 wc -L); w=${w//[[:space:]]/}; [[ -n "$w" ]] || w=0
        ((w>max))&&max=$w
    done; printf '%s' "$max";
}
join_text(){ strip_ansi | tr -d '[:space:]'; }


# 四区版式：去掉左列标签，正文从第一列起，行尾用默认底补齐到同一面板宽；
# 三个首面板（主机/资源/平台）之间各留一个整行。
wide_raw=$(run_stable 80)
wide_plain=$(printf '%s\n' "$wide_raw" | trim_rows)
expected_system=$(awk -F= '/^NAME=/{n=$2; gsub(/^"|"$/, "", n)} /^VERSION_ID=/{v=$2; gsub(/^"|"$/, "", v)} /^VERSION_CODENAME=/{c=$2; gsub(/^"|"$/, "", c)} END{sub(/ GNU\/Linux$/, "", n); printf "%s %s", n, v; if (c != "") printf " (%s)", c}' /etc/os-release)
expected_name=${expected_system%% *}
expected_codename=""; [[ "$expected_system" == *' ('*')' ]] && { expected_codename=${expected_system##* (}; expected_codename=${expected_codename%)}; }
assert_eq 'motd-stable-host' "$(printf '%s\n' "$wide_plain" | sed -n 1p)" "wide application band keeps the host"
assert_eq '已运行 1天' "$(printf '%s\n' "$wide_plain" | sed -n 2p)" "uptime stays on its own aligned row"
[[ "$(printf '%s\n' "$wide_plain" | sed -n 3p)" =~ ^CPU\ \ \[=*-{0,10}\]\ +[0-9.-]+%\ +16\ vCPU$ ]] || fail "CPU row must be tag | bar | percent | vCPU on one line: [$(printf '%s\n' "$wide_plain" | sed -n 3p)]"
[[ "$(printf '%s\n' "$wide_plain" | sed -n 4p)" =~ ^内存\ \[=*-{0,10}\]\ +50\.0%\ +15\.6G/31\.2G$ ]] || fail "memory row must keep the 10 cell bar and right aligned capacity: [$(printf '%s\n' "$wide_plain" | sed -n 4p)]"
[[ "$(printf '%s\n' "$wide_plain" | sed -n 5p)" =~ ^硬盘\ \[=*-{0,10}\]\ +75%\ +75G/100G$ ]] || fail "disk row must keep the 10 cell bar and right aligned capacity: [$(printf '%s\n' "$wide_plain" | sed -n 5p)]"
assert_eq "处理器 AMD EPYC-Milan x86_64" "$(printf '%s\n' "$wide_plain" | sed -n 6p)" "processor row lists model and arch without core count"
assert_eq "系统   $expected_system" "$(printf '%s\n' "$wide_plain" | sed -n 7p)" "system row keeps the release with its codename"
assert_eq "内核   $(uname -r)" "$(printf '%s\n' "$wide_plain" | sed -n 8p)" "kernel row keeps the running kernel"
assert_eq 8 "$(printf '%s\n' "$wide_plain" | wc -l)" "wide panel keeps two host, three resource and three platform rows"
# 三个首面板之间各一个整行空白；真实登录核会话前没有重复空行（登录区自己输出一个）。
assert_eq 2 "$(printf '%s\n' "$wide_raw" | awk 'NR>1&&prev==""{c++}{prev=$0}END{print c+0}')" "three zones are separated by exactly one blank row each"
wide_widths=$(printf '%s\n' "$wide_raw" | strip_ansi | sed '/^[[:space:]]*$/d' | while IFS= read -r l; do printf '%s\n' "$l" | LC_ALL=C.UTF-8 wc -L | tr -d ' '; done | LC_ALL=C sort -u | tr '\n' ' ')
assert_eq "80 " "$wide_widths" "every wide row fills the same 80 column panel"
pass "wide layout keeps host entry, aligned bars and a level panel"

# 46 列兜底：同宽版宽条，资源仍一行一项；容量按三项最长值对齐成一个紧凑值列。
fallback_raw=$(run_stable 46)
fallback_plain=$(printf '%s\n' "$fallback_raw" | trim_rows)
assert_eq 'motd-stable-host' "$(printf '%s\n' "$fallback_plain" | sed -n 1p)" "46 column keeps the host entry"
assert_eq '已运行 1天' "$(printf '%s\n' "$fallback_plain" | sed -n 2p)" "46 column keeps the uptime row"
[[ "$(printf '%s\n' "$fallback_plain" | sed -n 3p)" =~ ^CPU\ \ \[=*-{0,10}\]\ +[0-9.-]+%\ +16\ vCPU$ ]] || fail "46 column must keep the CPU row on one line"
[[ "$(printf '%s\n' "$fallback_plain" | sed -n 4p)" =~ ^内存\ \[=*-{0,10}\]\ +50\.0%\ +15\.6G/31\.2G$ ]] || fail "46 column must keep the memory row on one line"
[[ "$(printf '%s\n' "$fallback_plain" | sed -n 5p)" =~ ^硬盘\ \[=*-{0,10}\]\ +75%\ +75G/100G$ ]] || fail "46 column must keep the disk row on one line"
assert_eq "处理器 AMD EPYC-Milan x86_64" "$(printf '%s\n' "$fallback_plain" | sed -n 6p)" "46 column keeps model and arch on one row"
assert_eq 8 "$(printf '%s\n' "$fallback_plain" | wc -l)" "46 column panel keeps all eight rows"
fallback_widths=$(printf '%s\n' "$fallback_raw" | strip_ansi | sed '/^[[:space:]]*$/d' | while IFS= read -r l; do printf '%s\n' "$l" | LC_ALL=C.UTF-8 wc -L | tr -d ' '; done | LC_ALL=C sort -u | tr '\n' ' ')
assert_eq "46 " "$fallback_widths" "every 46 column row fills the same panel"
# 容量紧跟百分比组而非贴右边：三项容量共用一个值列，右侧仍留默认底。
cap_rows=$(printf '%s\n' "$fallback_raw" | strip_ansi | sed -n '4,6p')
cap_trails=$(printf '%s\n' "$cap_rows" | while IFS= read -r l; do
    t=${l##*[! ]}; printf '%s\n' "${#t}"
done | LC_ALL=C sort -u | tr '\n' ' ')
assert_eq "10 " "$cap_trails" "46 column capacity column keeps a level right gutter on all three rows"
pass "46 column fallback keeps single line resources and a level panel"

# 窄版（32/31 列）：条宽 6，资源仍一项一行，容量按字段边界折到紧凑值列或右端。
for cols in 32 31; do
    narrow_raw=$(run_stable "$cols")
    narrow_plain=$(printf '%s\n' "$narrow_raw" | trim_rows)
    assert_eq 'motd-stable-host' "$(printf '%s\n' "$narrow_plain" | sed -n 1p)" "$cols column keeps the host entry"
    assert_eq '已运行 1天' "$(printf '%s\n' "$narrow_plain" | sed -n 2p)" "$cols column keeps the uptime row"
    [[ "$(printf '%s\n' "$narrow_plain" | sed -n 3p)" =~ ^CPU\ \ \[=*-{0,6}\]\ +[0-9.-]+%(\ +16\ vCPU)?$ ]] || fail "$cols column CPU row must stay on one line with a 6 cell bar"
    if [[ "$(printf '%s\n' "$narrow_plain" | sed -n 3p)" != *"16 vCPU"* ]]; then
        [[ "$(printf '%s\n' "$narrow_plain" | sed -n 4p)" =~ ^\ +16\ vCPU$ ]] || fail "$cols column folds only the CPU tail to the right edge"
    fi
    [[ "$(printf '%s\n' "$narrow_plain" | sed -n 3p)" =~ \[=*-{0,6}\] ]] || fail "$cols column must use the 6 cell bar"
    narrow_widths=$(printf '%s\n' "$narrow_raw" | strip_ansi | sed '/^[[:space:]]*$/d' | while IFS= read -r l; do printf '%s\n' "$l" | LC_ALL=C.UTF-8 wc -L | tr -d ' '; done | LC_ALL=C sort -u | tr '\n' ' ')
    assert_eq "$cols " "$narrow_widths" "every $cols column row fills the same panel"
    narrow_joined=$(printf '%s' "$narrow_raw" | join_text)
    [[ "$narrow_joined" == *"16vCPU"* && "$narrow_joined" == *"15.6G/31.2G"* && "$narrow_joined" == *"75G/100G"* ]] || fail "$cols column lost a resource reading"
    pass "$cols column keeps a level right panel with folded tails"
done

# 颜色：去掉标签列后只保留一套终端 ANSI 输出；正文/容量/日期用默认前景，
# 主机名/CPU/系统用终端蓝，内存绿填充、硬盘暖黄填充、内核默认前景，来源 IP 蓝。
theme_raw=$(env -u NO_COLOR COLUMNS=80 TERM=xterm-256color PATH="$TEST_DIR/bin-stable:$PATH" bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t")
assert_eq 0 "$(printf '%s\n' "$theme_raw" | grep -c '48;2' || true)" "payload must not paint any true colour background"
[[ "$theme_raw" != *$'\033[0;49m'* ]] || fail "payload must not emit a separate background slot sequence"
[[ "$theme_raw" == *$'\033[22;39m'* ]] || fail "ordinary text must use the terminal default foreground"
[[ "$theme_raw" == *$'\033[1;34m'"$expected_host"* ]] || fail "host name must use the terminal blue"
[[ "$theme_raw" == *$'\033[27;1;34m['* ]] || fail "CPU empty bar must use the bold terminal blue"
[[ "$theme_raw" == *$'\033[7;22;34m='* ]] || fail "CPU used cells must reset bold at the reverse blue fill"
[[ "$theme_raw" == *$'\033[7;22;32m='* ]] || fail "memory used cells must keep the green reverse fill"
[[ "$theme_raw" == *$'\033[7;33m='* ]] || fail "disk used cells must keep the warm yellow reverse fill"
[[ "$theme_raw" == *$'\033[22;36mAMD EPYC-Milan'* ]] || fail "CPU model must use the regular cyan accent"
[[ "$theme_raw" == *$'\033[1;38;2;50;118;106m'"$expected_name"* ]] || fail "system name must use the muted blue-green accent"
[[ "$theme_raw" == *$'\033[22;33m'"$(uname -r)"* ]] || fail "kernel must use the regular warm gold accent"
[[ "$theme_raw" == *$'\033[22;39m('"$expected_codename"')'* ]] || fail "codename must stay regular default foreground"
[[ "$theme_raw" == *$'\033[22;39mx86_64'* ]] || fail "architecture must stay regular default foreground"
[[ "$(printf '%s\n' "$theme_raw" | grep -m1 '内存')" == *$'\033[1;39m'*"%"* ]] || fail "memory percentage must stay bold default foreground"
[[ "$(printf '%s\n' "$theme_raw" | grep -m1 '硬盘')" == *$'\033[1;39m'*"%"* ]] || fail "disk percentage must stay bold default foreground"
[[ "$(printf '%s\n' "$theme_raw" | grep -m1 '内存')" != *$'\033[1;32m'* ]] || fail "memory percentage must not keep the dark-green accent"
! printf '%s' "$theme_raw" | grep -q '核.*线程\|vCPU.*vCPU' || fail "platform zone must not repeat the core count"
! grep -q 'MOTD_THEME' "$TEST_DIR/t" || fail "payload must not keep a theme switch"
! grep -qE 'TAGB_|ZB_|LAB_WEL|LAB_SES|STEEL_PLA|TAGW=|zcenter' "$TEST_DIR/t" || fail "payload must not keep the removed tag column"
! grep -qE '\[1;31m|\[1;35m|\[1;36m|\[7;22;36m' "$TEST_DIR/t" || fail "payload must not keep the rainbow accents"
! grep -qE '\[0;49m|48;2' "$TEST_DIR/t" || fail "payload must not keep any painted background sequence"
pass "payload keeps one theme-neutral ANSI output with the low-saturation accents and no tag blocks"

# NO_COLOR 与显式 dumb 必须与彩色输出逐字节等价（只少转义）。
plain_out=$(env NO_COLOR=1 COLUMNS=80 TERM=xterm-256color PATH="$TEST_DIR/bin-stable:$PATH" bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t")
[[ "$plain_out" != *$'\033'* ]] || fail "NO_COLOR output still contains escape sequences"
assert_eq "$(printf '%s' "$plain_out")" "$(printf '%s' "$theme_raw" | strip_ansi)" "NO_COLOR keeps the text identical"
dumb_out=$(env -u NO_COLOR TERM=dumb COLUMNS=80 PATH="$TEST_DIR/bin-stable:$PATH" bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t")
[[ "$dumb_out" != *$'\033'* ]] || fail "dumb terminal still receives colour"
unset_term_out=$(env -u TERM -u NO_COLOR COLUMNS=80 PATH="$TEST_DIR/bin-stable:$PATH" bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t")
[[ "$unset_term_out" == *$'\033'* ]] || fail "missing TERM lost colour"
pass "payload honours NO_COLOR and dumb terminals while keeping colour otherwise"

# 20/21/31/32/46/80 都不超宽，正文左起、读数不丢。
for cols in 20 21 31 32 46 80; do
    width_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-stable:$PATH" bash "$TEST_DIR/bin-stable/motd-fixture" "$TEST_DIR/t")
    width=$(printf '%s\n' "$width_out" | widest_line)
    (( width <= cols )) || fail "payload line exceeds $cols columns: $width"
    joined=$(printf '%s' "$width_out" | join_text)
    [[ "$joined" == *"$expected_host"* ]] || fail "host lost at $cols columns"
    [[ "$joined" == *"16vCPU"* ]] || fail "virtual cpu count lost at $cols columns"
    [[ "$joined" != *"已接入"* ]] || fail "the old connection band must be gone at $cols columns"
    [[ "$joined" != *"负载"* ]] || fail "the load snapshot must not come back at $cols columns"
    [[ "$joined" == *"$(uname -r)"* ]] || fail "kernel lost at $cols columns"
    pass "payload fits $cols columns and keeps every field"
done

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

for cols in 31 32 40 46 80; do
    width_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-narrow:$PATH" bash "$TEST_DIR/t")
    width=$(printf '%s\n' "$width_out" | widest_line)
    (( width <= cols )) || fail "payload line exceeds $cols columns: $width"
    joined=$(printf '%s' "$width_out" | join_text)
    [[ "$joined" == *"hkpkb-edge-node-singapore-01.internal.example.net"* ]] || fail "long hostname lost at $cols columns"
    [[ "$joined" == *"192vCPU"* ]] || fail "virtual cpu count lost at $cols columns"
    [[ "$joined" != *"已接入"* ]] || fail "the old connection band must be gone at $cols columns"
    [[ "$joined" != *"1/5/15分"* && "$joined" != *"负载"* ]] || fail "the load snapshot must not come back at $cols columns"
    [[ "$joined" == *"$(uname -r)"* ]] || fail "kernel lost at $cols columns"
    pass "payload fits $cols columns and keeps every field"
done

# 物理机夹具：自洽拓扑且无 Hypervisor vendor，断言只依赖模拟输出。
mkdir "$TEST_DIR/bin-physical-wide"
cat >"$TEST_DIR/bin-physical-wide/hostname"<<'HOST'
#!/usr/bin/env bash
printf '%s\n' 'usnc-prod-edge-node-hkg-01.internal.example.com'
HOST
cat >"$TEST_DIR/bin-physical-wide/lscpu"<<'LSCPU'
#!/usr/bin/env bash
printf '%s\n' 'Model name:  Intel(R) Xeon(R) Platinum 8488C' 'CPU(s):  192' 'Thread(s) per core:  2' 'Core(s) per socket:  96' 'Socket(s):  1'
LSCPU
chmod 0700 "$TEST_DIR/bin-physical-wide/hostname" "$TEST_DIR/bin-physical-wide/lscpu"
physical_joined=$(COLUMNS=32 PATH="$TEST_DIR/bin-physical-wide:$PATH" bash "$TEST_DIR/t" | join_text)
[[ "$physical_joined" == *"96核192线程"* ]] || fail "physical core/thread label lost at 32 columns"
[[ "$physical_joined" == *"usnc-prod-edge-node-hkg-01.internal.example.com"* ]] || fail "long hostname lost at 32 columns"
pass "payload keeps physical core and thread semantics at 32 columns"

# 真实 32 列 PTY 回归：没有 COLUMNS，payload 的 stdout 是终端。
# 宽度必须在命令替换外判定，否则 motd_columns 在 $(...) 里只看到管道，
# 会错误退回 46 列；旧版在这里输出 46 列，32 列终端会折行。
# payload 自己的 stderr 在 script 子命令内重定向到文件；外层 2> 只抓 wrapper
# 的 stderr。两者分开断言，确保只看 fd 1 的实现能通过、改用 fd 2 的变异会失败。
pty_out="$TEST_DIR/pty-out" pty_child_err="$TEST_DIR/pty-child-err" pty_wrapper_err="$TEST_DIR/pty-wrapper-err"
env -u COLUMNS TERM=xterm-256color PATH="$TEST_DIR/bin-stable:$PATH" script -qec "stty cols 32 rows 24; exec bash '$TEST_DIR/bin-stable/motd-fixture' '$TEST_DIR/t' 2>'$pty_child_err'" /dev/null >"$pty_out" 2>"$pty_wrapper_err" || fail "32-column PTY run failed";
[[ ! -s "$pty_child_err" ]] || fail "32-column PTY payload wrote to stderr: $(cat "$pty_child_err")";
[[ ! -s "$pty_wrapper_err" ]] || fail "32-column PTY wrapper wrote to stderr: $(cat "$pty_wrapper_err")";
pty_text=$(tr -d '\r' <"$pty_out");
pty_width=$(printf '%s\n' "$pty_text" | widest_line);
assert_eq 32 "$pty_width" "32-column PTY autodetects the width instead of the 46 column fallback";
pty_joined=$(printf '%s' "$pty_text" | join_text);
[[ "$pty_joined" == *"motd-stable-host"* ]] || fail "32-column PTY lost the host entry";
[[ "$pty_joined" == *"CPU"* ]] || fail "32-column PTY lost the CPU row";
pass "payload autodetects 32 columns from a real PTY without COLUMNS ($pty_width)"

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
for cols in 31 32 40 80; do
    cjk_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-cjk:$PATH" bash "$TEST_DIR/t")
    printf '%s' "$cjk_out" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || fail "non-ASCII payload is not valid UTF-8 at $cols columns"
    cjk_width=$(printf '%s\n' "$cjk_out" | widest_line)
    (( cjk_width <= cols )) || fail "non-ASCII payload exceeds $cols columns: $cjk_width"
    cjk_joined=$(printf '%s' "$cjk_out" | join_text)
    [[ "$cjk_joined" == *"香港边缘节点-零一号-生产环境-HKPK-EDGE-NODE-01"* ]] || fail "CJK hostname lost at $cols columns"
    [[ "$cjk_joined" == *"AMD霄龙9654九十六核处理器"* ]] || fail "CJK CPU model lost at $cols columns"
    pass "payload keeps UTF-8 text intact at $cols columns"
done

# SSH PAM/run-parts 用 env -i 执行且没有 COLUMNS，stdout 是管道：
# 无可用列宽时只按 31 列定紧凑条宽和收尾线，逻辑字段行原样输出，不铺行尾、不切行；
# 宽屏右侧留白，真正长于终端的字段交给终端自己换行。
pam_like=$(env -i PATH="$TEST_DIR/bin-cjk:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" bash "$TEST_DIR/t")
pam_plain=$(printf '%s\n' "$pam_like" | strip_ansi)
pam_host_row=$(printf '%s\n' "$pam_plain" | grep -m1 '香港边缘节点')
assert_eq '香港边缘节点-零一号-生产环境-HKPK-EDGE-NODE-01' "$pam_host_row" "PAM-like invocation keeps the 46 column hostname on one logical row"
pam_cpu_row=$(printf '%s\n' "$pam_plain" | grep -m1 '^CPU')
[[ "$pam_cpu_row" =~ \[[-=]{6}\] ]] || fail "PAM-like invocation must keep the 6 cell bar"
pam_mem_row=$(printf '%s\n' "$pam_plain" | grep -m1 '内存')
[[ "$pam_mem_row" =~ [0-9.]+G/[0-9.]+G ]] || fail "PAM-like memory row lost its capacity"
[[ "$pam_plain" == *'内核'* ]] || fail "PAM-like invocation lost the kernel row"
! printf '%s\n' "$pam_plain" | sed '/^$/d' | grep -qE ' +$' || fail "PAM-like rows must not be padded to the panel"
pass "PAM-like invocation without COLUMNS keeps logical rows unpadded"

# 超长数字不能进入 10# 运算后回绕；无效或过大都回退 46。
for cols in 12345678901234567890 0000012345678901234 99999 1001; do
    overflow_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-physical-wide:$PATH" bash "$TEST_DIR/t" 2>&1)
    [[ "$overflow_out" != *"value too great for base"* && "$overflow_out" != *"syntax error"* ]] || fail "COLUMNS=$cols triggered an arithmetic error"
    overflow_width=$(printf '%s\n' "$overflow_out" | widest_line)
    (( overflow_width > 0 && overflow_width <= 46 )) || fail "COLUMNS=$cols did not fall back to 46 columns: $overflow_width"
    pass "COLUMNS=$cols falls back to the 46 column default"
done

# COLUMNS 带前导零必须按十进制解析。
for cols in 00031 031 00032 00080; do
    numeric=$((10#$cols))
    zero_out=$(COLUMNS="$cols" PATH="$TEST_DIR/bin-physical-wide:$PATH" bash "$TEST_DIR/t" 2>&1)
    [[ "$zero_out" != *"value too great for base"* && "$zero_out" != *"syntax error"* ]] || fail "COLUMNS=$cols triggered an arithmetic error"
    zero_width=$(printf '%s\n' "$zero_out" | widest_line)
    (( zero_width <= numeric )) || fail "COLUMNS=$cols wrapped to $zero_width columns instead of $numeric"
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
# 只固定 uname -n 的回退值，其它 uname 参数仍交给系统，避免 CI 节点主机名长短影响断言。
cat >"$TEST_DIR/bin-empty/uname"<<'UNAME'
#!/usr/bin/env bash
if [[ "${1:-}" == -n ]]; then
    printf '%s\n' 'motd-empty-host'
    exit 0
fi
for candidate in /usr/bin/uname /bin/uname; do
    [[ -x "$candidate" ]] && exec "$candidate" "$@"
done
exit 1
UNAME
chmod 0700 "$TEST_DIR/bin-empty/lscpu" "$TEST_DIR/bin-empty/hostname" "$TEST_DIR/bin-empty/uname";
# lscpu/hostname 不可用时：主机回退 uname -n，发行版与资源行仍在，CPU 走 /proc/cpuinfo 或架构回退。
empty_out=$(COLUMNS=80 PATH="$TEST_DIR/bin-empty:$PATH" bash "$TEST_DIR/t");
empty_rows=$(printf '%s\n' "$empty_out" | trim_rows);
empty_joined_early=$(printf '%s' "$empty_out" | join_text);
empty_first=$(printf '%s\n' "$empty_rows" | sed -n 1p);
[[ "$empty_first" == 'motd-empty-host' ]] || fail "hostname fallback must still open the host zone: [$empty_first]";
[[ "$empty_joined_early" == *"CPU["* && "$empty_joined_early" == *"内存["* ]] || fail "payload lost the resource zone when lscpu is unavailable";
empty_joined=$(printf '%s' "$empty_out" | join_text);
[[ "$empty_joined" == *"内存"* && "$empty_joined" == *"硬盘"* && "$empty_joined" == *"系统"* && "$empty_joined" == *"内核"* ]] || fail "payload lost resource rows when lscpu and hostname are unavailable";
[[ "$empty_rows" == *"$expected_system"* ]] || fail "release line must survive a missing hostname/lscpu";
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

installed_root="$TEST_DIR/installed-template"
(
    create_fixture "$installed_root"
    export_paths "$installed_root"
    load_motd
    motd_run_locked_operation install
)
copy_installed_root() {
    local root="$1"
    cp -a "$installed_root" "$root" || exit 1
    export_paths "$root" || exit 1
}
prepare_installed_root() {
    copy_installed_root "$1"
    load_motd
}

for pending_phase in pending-create pending-write pending-chown pending-chmod pending-publish; do
(
    root="$TEST_DIR/pending-failure-$pending_phase"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/pending-kind-$pending_kind"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/journal-$journal_case"
    copy_installed_root "$root"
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

sigkill_template="$TEST_DIR/sigkill-template"
(
    set -euo pipefail
    create_fixture "$sigkill_template"
    export_paths "$sigkill_template"
    printf news > "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
    chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/50-motd-news"
    bash -c '. "$1"; motd_run_locked_operation install' _ "$ROOT_DIR/tools/setup-motd.sh"
)
for kill_phase in transaction-snapshot-building transaction-final-moved target-committed-motd target-committed-issue_net target-committed-motd_news committed-cleanup committed-old-generation-cleaned committed-pending-removed; do
(
    root="$TEST_DIR/sigkill-$kill_phase"
    cp -a "$sigkill_template" "$root" || exit 1
    export_paths "$root"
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
    root="$TEST_DIR/generation-commit-failure"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/cleanup-old-generation-failure"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/cleanup-rollback-generation-failure"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/hook-rollback-stage"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/pointer-hook-$pointer_case"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/pending-hook-$pending_hook_case"
    prepare_installed_root "$root"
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
    root="$TEST_DIR/building-fail-$building_phase"
    prepare_installed_root "$root"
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
        root="$TEST_DIR/building-$building_phase-$signal_name"
        copy_installed_root "$root"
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
        root="$TEST_DIR/hidden-$hidden_location-$hidden_kind"
        prepare_installed_root "$root"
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
    template="$TEST_DIR/noop-unknown-template-$noop_impl"
    (
        create_fixture "$template"; export_paths "$template"
        printf '# linux-setup:managed-motd\n' > "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"; chmod 0755 "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome"
        if [[ "$noop_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
        motd_run_locked_operation install
    )
    for noop_change in regular-content regular-mode regular-inode regular-symlink symlink-target absent-regular; do
    (
        root="$TEST_DIR/noop-unknown-$noop_impl-$noop_change"
        cp -a "$template" "$root" || fail "noop unknown $noop_impl $noop_change template restore"
        export_paths "$root"
        if [[ "$noop_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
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
    root="$TEST_DIR/legacy-name-${illegal_legacy_name//[^a-zA-Z0-9]/-}"
    prepare_installed_root "$root"
    object="$MOTD_STATE_DIR/$illegal_legacy_name"; printf invalid > "$object"; chmod 0600 "$object"; before=$(target_hash "$root"); pointers="$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")"
    assert_fail "illegal legacy name $illegal_legacy_name rejected" motd_run_locked_operation install
    assert_eq "$before" "$(target_hash "$root")" "illegal legacy name $illegal_legacy_name preserves targets"
    assert_eq "$pointers" "$(cat "$MOTD_STATE_DIR/initial.current")|$(cat "$MOTD_STATE_DIR/previous.current")" "illegal legacy name $illegal_legacy_name preserves pointers"
    [[ -e "$object" || -L "$object" ]] || fail "illegal legacy name $illegal_legacy_name evidence removed"; [[ ! -e "$MOTD_STATE_DIR/pending" ]] || fail "illegal legacy name $illegal_legacy_name created pending"; motd_take_lock; motd_release_lock
)
done

for legacy_backup_kind in directory fifo socket writable wrong-owner wrong-gid device; do
(
    root="$TEST_DIR/legacy-backup-$legacy_backup_kind"
    prepare_installed_root "$root"
    object="$MOTD_STATE_DIR/motd.initial-backup"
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
        root="$TEST_DIR/legacy-marker-${legacy_marker_name//[^a-zA-Z0-9]/-}-$legacy_marker_kind"
        prepare_installed_root "$root"
        object="$MOTD_STATE_DIR/$legacy_marker_name"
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
    # 登录区：与上方留一行空白，两行后补一条与面板等宽的 U+2500 细线；
    # 去掉标签列后 8 列字段名后接 2 空格，裸 --last-login 也从第一列起。
    [[ "$(printf '%s\n' "$plain" | sed 's/[[:space:]]*$//' | sed '/^$/d' | sed -n 1p)" == '上次登录  2026-12-01 03:25:52' ]] || fail "login block must start with the time row: [$plain]"
    [[ "$plain" == *'来源 IP   2001:db8::42'* ]] || fail "source row must keep the 来源 IP label"
    [[ "$plain" != *$'┌'* && "$plain" != *$'└'* ]] || fail "login block must not keep the old box-drawing rails"
    [[ "$plain" != *$'- - -'* ]] || fail "login block must not print a dashed rule"
    [[ "$out" == *$'\033[22;39m2026-12-01 03:25:52'* ]] || fail "last-login time must stay regular default foreground"
    [[ "$out" != *$'38;2;10;130;153m'* ]] || fail "login block must drop the old rail colour"
    [[ "$out" != *'48;2'* ]] || fail "login block must not paint a true colour background"
    [[ "$out" == *$'\033[22;34m─'* ]] || fail "closing rule must use the regular terminal blue"
    [[ "$out" == *$'\033[1;34m2001:db8::42'* ]] || fail "source IP must use the terminal blue"
    [[ "$out" != *$'48;2;33;78;145m'* ]] || fail "source IP must not paint a blue block"
    ! printf '%s' "$plain" | grep -q '内核\|内存\|硬盘' || fail "--last-login must not repeat the status panel"
    ! printf '%s' "$plain" | grep -q '资源\|CPU \[' || fail "--last-login must not carry the resource zone"
    assert_eq 3 "$(printf '%s\n' "$plain" | sed '/^$/d' | wc -l)" "login path prints two aligned rows and one closing rule"
    assert_eq 80 "$(printf '%s\n' "$plain" | sed '/^$/d' | tail -n 1 | LC_ALL=C.UTF-8 wc -L)" "closing rule spans the full panel width"
    LC_ALL=C.UTF-8 grep -qxE '─+' <<<"$(printf '%s\n' "$plain" | sed '/^$/d' | tail -n 1)" || fail "closing rule must be a single run of U+2500"
    [[ "$out" == *$'\033[22;34m─'* ]] || fail "closing rule must use the regular terminal blue"
    login_time_prefix=$(printf '%s\n' "$plain" | sed 's/[[:space:]]*$//' | grep -m1 '上次登录')
    login_time_prefix=${login_time_prefix%%2026*}
    login_host_prefix=$(printf '%s\n' "$plain" | sed 's/[[:space:]]*$//' | grep -m1 '来源')
    login_host_prefix=${login_host_prefix%%2001*}
    # 8 列字段名 + 2 空格 = 值从第 11 列起（前缀 10 列）。
    assert_eq 10 "$(printf '%s\n' "$login_time_prefix" | LC_ALL=C.UTF-8 wc -L)" "login timestamp starts after the field label column"
    assert_eq 10 "$(printf '%s\n' "$login_host_prefix" | LC_ALL=C.UTF-8 wc -L)" "login source starts after the same column"
    pass "IPv4/IPv6 time and source share one aligned login block"
)
(
    # PAM 实际调用：env -i 环境、stdout 是管道、没有 COLUMNS，只有 PAM_USER。
    # 登录字段行不铺行尾，收尾线仍按 31 列；字段本身完整输出。
    root="$TEST_DIR/login-pam"; login_fixture "$root" '2026-12-01T03:25:52+08:00 203.0.113.7'
    load_motd
    pam_login=$(env -i PAM_USER=root PATH="$TEST_DIR/login-bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" LSLOGINS_FIXTURE="$root/lslogins.out" bash "$TEST_DIR/t" --last-login 2>&1)
    pam_login_plain=$(printf '%s' "$pam_login" | strip_ansi | sed '/^$/d')
    assert_eq '上次登录  2026-12-01 03:25:52' "$(printf '%s\n' "$pam_login_plain" | sed -n 1p)" "PAM login keeps the full time field without padding"
    assert_eq '来源 IP   203.0.113.7' "$(printf '%s\n' "$pam_login_plain" | sed -n 2p)" "PAM login keeps the full source field without padding"
    assert_eq 31 "$(printf '%s\n' "$pam_login_plain" | sed -n 3p | LC_ALL=C.UTF-8 wc -L)" "PAM login rule stays 31 columns"
    assert_eq 3 "$(printf '%s\n' "$pam_login_plain" | wc -l)" "PAM login prints two logical rows and one rule"
    pass "PAM login keeps full fields without row padding"
)
(
    root="$TEST_DIR/login-hostname"; login_fixture "$root" '2026-12-01T03:25:52+08:00 build.example.internal'
    load_motd; out=$(login_payload root); plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *'来源 IP   build.example.internal'* ]] || fail "hostname source keeps the aligned 来源 IP label"
    [[ "$plain" == *'上次登录  2026-12-01 03:25:52'* ]] || fail "hostname source keeps the login time row"
    login_time_prefix=$(printf '%s\n' "$plain" | sed 's/[[:space:]]*$//' | grep -m1 '上次登录')
    login_time_prefix=${login_time_prefix%%2026*}
    login_host_prefix=$(printf '%s\n' "$plain" | sed 's/[[:space:]]*$//' | grep -m1 '来源')
    login_host_prefix=${login_host_prefix%%build*}
    assert_eq 10 "$(printf '%s\n' "$login_time_prefix" | LC_ALL=C.UTF-8 wc -L)" "hostname fixture keeps the field label prefix"
    assert_eq 10 "$(printf '%s\n' "$login_host_prefix" | LC_ALL=C.UTF-8 wc -L)" "hostname source shares the same value column"
    pass "hostname source uses the aligned 来源 IP label"
)
(
    root="$TEST_DIR/login-nohistory"; login_fixture "$root" ''
    load_motd; out=$(login_payload root)
    plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ -z "${plain//[[:space:]]/}" ]] || fail "missing history must print no login rows"
    [[ "$plain" != *'─'* ]] || fail "missing history must not print the closing rule"
    [[ "$out" != *$'\033'* ]] || fail "missing history must not emit stray escapes"
    pass "missing history stays silent for the PAM hook"
)
(
    root="$TEST_DIR/login-ipnohost"; login_fixture "$root" '2026-12-01T03:25:52+08:00 '
    load_motd; out=$(login_payload root); plain=$(printf '%s' "$out" | sed -E $'s/\033\\[[0-9;]*m//g')
    [[ "$plain" == *'上次登录  2026-12-01 03:25:52'* ]] || fail "missing source must still print the time row"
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
    [[ "$plain" == *'上次登录  2026-12-01 03:25:52'* ]] || fail "legacy lslogins fallback must render"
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

for motd_validation_impl in tool module; do
for motd_validation_case in permission partial order empty tamper; do
(
    root="$TEST_DIR/validation-$motd_validation_impl-$motd_validation_case"
    create_fixture "$root"
    export_paths "$root"
    if [[ "$motd_validation_impl" == tool ]]; then load_motd; else . "$ROOT_DIR/modules/system-customize.sh"; fi
    snapshot="$root/snapshot"
    generation=0123456789abcdef0123456789abcdef
    scope=previous
    if [[ "$motd_validation_case" == empty ]]; then
        rm -f "$MOTD_ETC_ROOT/motd" "$MOTD_ETC_ROOT/issue" "$MOTD_ETC_ROOT/update-motd.d/00-custom-welcome" "$MOTD_ETC_ROOT/update-motd.d/10-uname"
        scope=initial
    fi
    motd_capture_snapshot_to_dir "$snapshot" "$scope" "$generation" || fail "$motd_validation_impl $motd_validation_case capture"
    case "$motd_validation_case" in
        permission)
            chmod 0644 "$snapshot/objects/uname"
            sha_calls=0
            sha256sum() { sha_calls=$((sha_calls + 1)); command sha256sum "$@"; }
            assert_fail "$motd_validation_impl rejects wrong last object mode" motd_validate_snapshot "$snapshot" "$scope" "$generation"
            assert_eq 0 "$sha_calls" "$motd_validation_impl hashes nothing when last object mode is wrong"
            ;;
        partial)
            sha256sum() { command sha256sum "${@: -1}"; return 1; }
            assert_fail "$motd_validation_impl rejects partial sha output after failure" motd_validate_snapshot "$snapshot" "$scope" "$generation"
            unset -f sha256sum
            stat() {
                if [[ "$*" == *"%f:%u:%g:%n"* ]]; then command stat "$@" | sed -n 1p; return 1; fi
                command stat "$@"
            }
            assert_fail "$motd_validation_impl rejects partial stat output after failure" motd_validate_snapshot "$snapshot" "$scope" "$generation"
            unset -f stat
            ;;
        order)
            sha256sum() {
                local output
                local -a lines=()
                output=$(command sha256sum "$@") || return 1
                mapfile -t lines <<< "$output"
                printf '%s\n' "${lines[1]}" "${lines[0]}" "${lines[@]:2}"
            }
            assert_fail "$motd_validation_impl rejects out-of-order sha output" motd_validate_snapshot "$snapshot" "$scope" "$generation"
            ;;
        empty)
            sha_calls=0; batch_stat_calls=0
            sha256sum() { sha_calls=$((sha_calls + 1)); return 1; }
            stat() {
                if [[ "$*" == *"%f:%u:%g:%n"* ]]; then batch_stat_calls=$((batch_stat_calls + 1)); return 1; fi
                command stat "$@"
            }
            motd_validate_snapshot "$snapshot" "$scope" "$generation" || fail "$motd_validation_impl accepts empty regular set"
            assert_eq 0 "$sha_calls" "$motd_validation_impl skips hash for empty regular set"
            assert_eq 0 "$batch_stat_calls" "$motd_validation_impl skips batch stat for empty regular set"
            ;;
        tamper)
            motd_validate_snapshot "$snapshot" "$scope" "$generation" || fail "$motd_validation_impl validates initial snapshot"
            printf tampered > "$snapshot/objects/issue"
            assert_fail "$motd_validation_impl detects tamper between consecutive validations" motd_validate_snapshot "$snapshot" "$scope" "$generation"
            ;;
    esac
)
done
done

motd_profile_now_us() { REPLY=$((10#${EPOCHREALTIME/./})); }

motd_profile_timed() {
    local label="$1" started finished status=0
    shift
    motd_profile_now_us; started=$REPLY
    "$@" || status=$?
    motd_profile_now_us; finished=$REPLY
    printf 'PROFILE wrapped label=%s elapsed_us=%s status=%s\n' "$label" "$((finished - started))" "$status"
    return "$status"
}

motd_profile_unwrapped() {
    local root="$1" started finished
    create_fixture "$root"
    export_paths "$root"
    load_motd
    motd_profile_now_us; started=$REPLY
    motd_run_locked_operation install
    motd_profile_now_us; finished=$REPLY
    printf 'PROFILE baseline label=install-first elapsed_us=%s\n' "$((finished - started))"
    motd_profile_now_us; started=$REPLY
    motd_run_locked_operation install
    motd_profile_now_us; finished=$REPLY
    printf 'PROFILE baseline label=install-repeat elapsed_us=%s\n' "$((finished - started))"
    motd_profile_now_us; started=$REPLY
    motd_run_locked_operation restore previous
    motd_profile_now_us; finished=$REPLY
    printf 'PROFILE baseline label=restore-previous elapsed_us=%s\n' "$((finished - started))"
}

motd_profile_wrapped() {
    local root="$1" records="$2" depth=0 fn cmd
    local -a starts=()
    create_fixture "$root"
    export_paths "$root"
    load_motd
    prof_enter() {
        local t=${EPOCHREALTIME/./}
        depth=$((depth + 1))
        starts[$depth]=$((10#$t))
    }
    prof_leave() {
        local name="$1" rc="$2" end elapsed
        end=$((10#${EPOCHREALTIME/./}))
        elapsed=$((end - starts[$depth]))
        printf '%s\t%s\n' "$name" "$elapsed" >> "$records"
        depth=$((depth - 1))
        return "$rc"
    }
    prof_wrap_fn() {
        local target="$1"
        eval "__motd_profile_orig_${target}() $(declare -f "$target" | tail -n +2)"
        eval "${target}() { prof_enter; local __rc=0; if __motd_profile_orig_${target} \"\$@\"; then __rc=0; else __rc=\$?; fi; prof_leave '${target}' \"\$__rc\"; return \"\$__rc\"; }"
    }
    prof_wrap_cmd() {
        local target="$1"
        eval "${target}() { prof_enter; local __rc=0; if command ${target} \"\$@\"; then __rc=0; else __rc=\$?; fi; prof_leave 'cmd:${target}' \"\$__rc\"; return \"\$__rc\"; }"
    }
    for fn in motd_run_locked_operation motd_install_body motd_restore_body \
        motd_prepare_state_layout motd_reconcile_state motd_validate_target_parents \
        motd_begin_transaction motd_capture_snapshot_to_dir motd_validate_snapshot \
        motd_ensure_snapshot_pointer motd_refresh_previous_snapshot motd_prepare_install_plan \
        motd_prepare_snapshot_plan motd_prepare_regular_stage motd_commit_target_plan \
        motd_validate_all_target_stages motd_validate_target_stage motd_complete_transaction \
        motd_cleanup_replaced_previous_generation motd_write_journal motd_publish_pending \
        motd_set_pointer motd_login_hook_install motd_login_hook_restore \
        motd_validate_directory_chain motd_validate_secure_file; do
        prof_wrap_fn "$fn"
    done
    for cmd in stat sha256sum touch chown chmod cat install ln mv rm mkdir cp od flock grep \
        readlink sed awk tr wc df basename dirname; do
        prof_wrap_cmd "$cmd"
    done
    motd_profile_timed install-first motd_run_locked_operation install
    motd_profile_timed install-repeat motd_run_locked_operation install
    motd_profile_timed restore-previous motd_run_locked_operation restore previous
}

if [[ -n "${CI:-}" ]]; then
    (
        profile_base_root="$TEST_DIR/profile-baseline-root"
        profile_wrap_root="$TEST_DIR/profile-wrapped-root"
        profile_records="$TEST_DIR/profile.records"
        trap 'command rm -rf "$profile_base_root" "$profile_wrap_root" "$profile_records"' EXIT
        : > "$profile_records"
        ( trap - EXIT; motd_profile_unwrapped "$profile_base_root" )
        ( trap - EXIT; motd_profile_wrapped "$profile_wrap_root" "$profile_records" )
        [[ -s "$profile_records" ]] || { printf 'PROFILE error=empty-records\n' >&2; exit 1; }
        LC_ALL=C awk -F '\t' '
            { count[$1]++; incl[$1] += $2 }
            END { for (name in count) printf "PROFILE callee=%s count=%d inclusive_us=%d\n", name, count[name], incl[name] }
        ' "$profile_records" | LC_ALL=C sort -t ' ' -k2,2
    )
fi
printf 'All MOTD rollback final validation tests passed.\n'
