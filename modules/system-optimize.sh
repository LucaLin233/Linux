#!/usr/bin/env bash
# linux-setup:name=系统优化（Zram、日志、THP、时间同步）
# linux-setup:order=10
# linux-setup:depends=
# linux-setup:enabled=true
# 系统优化模块
# 功能：智能 Zram、系统 sysctl、journald 限额、THP 策略、时区与 Chrony。

set -euo pipefail

# === 常量定义 ===
readonly DEFAULT_TIMEZONE="Asia/Shanghai"
readonly APT_LOCK_TIMEOUT=120
readonly APT_LOCK_INTERVAL=5

# 路径在加载阶段一次性固定：生产模式恒用系统路径；测试模式只接受显式给出的隔离路径，
# 缺失、空值或逃逸一律拒绝加载，不回落真实系统路径。
module_path_error() {
    printf '路径配置无效：%s\n' "$1" >&2
    exit 1
}

path_has_parent_reference() {
    [[ "$1" == ".." || "$1" == ../* || "$1" == */.. || "$1" == */../* ]]
}

# 最近的存在祖先必须物理落在测试根内，避免 .. 与 symlink 逃逸。
path_inside_root() {
    local dir="$1"
    local root="$2"
    local real

    while [[ ! -d "$dir" ]]; do
        [[ "$dir" == "/" || -z "$dir" ]] && return 1
        dir=$(dirname "$dir")
    done
    real=$(cd -P "$dir" 2>/dev/null && pwd -P) || return 1
    [[ "$real" == "$root" || "$real" == "$root"/* ]]
}

require_test_path() {
    local name="$1"
    local value="$2"
    local root="$3"
    local parent

    [[ -n "$value" ]] || module_path_error "$name 不能为空"
    [[ "$value" == /* ]] || module_path_error "$name 必须是绝对路径：$value"
    if path_has_parent_reference "$value"; then
        module_path_error "$name 不能包含 ..：$value"
    fi
    parent=$(dirname "$value")
    [[ -d "$parent" ]] || module_path_error "$name 的父目录必须预先存在：$parent"
    path_inside_root "$parent" "$root" || module_path_error "$name 逃逸测试根：$value"
}

require_test_derived_path() {
    local name="$1"
    local value="$2"
    local root="$3"

    [[ -n "$value" ]] || module_path_error "$name 不能为空"
    [[ "$value" == /* ]] || module_path_error "$name 必须是绝对路径：$value"
    if path_has_parent_reference "$value"; then
        module_path_error "$name 不能包含 ..：$value"
    fi
    path_inside_root "$(dirname "$value")" "$root" ||
        module_path_error "$name 逃逸测试根：$value"
}

# 文件叶节点不得是符号链接（含悬空链接），也不得是目录。
require_test_leaf_path() {
    local name="$1"
    local value="$2"
    local root="$3"

    require_test_path "$name" "$value" "$root"
    [[ ! -L "$value" ]] || module_path_error "$name 不能是符号链接：$value"
    [[ ! -d "$value" ]] || module_path_error "$name 不能是目录：$value"
}

# 目录目标的自身物理路径必须落在测试根内，悬空链接直接拒绝。
require_test_directory_path() {
    local name="$1"
    local value="$2"
    local root="$3"
    local real

    require_test_path "$name" "$value" "$root"
    if [[ -L "$value" && ! -d "$value" ]]; then
        module_path_error "$name 是悬空链接：$value"
    fi
    if [[ -e "$value" ]]; then
        [[ -d "$value" ]] || module_path_error "$name 必须是目录：$value"
        real=$(cd -P "$value" 2>/dev/null && pwd -P) ||
            module_path_error "$name 不可解析：$value"
        case "$real" in
            "$root" | "$root"/*) ;;
            *) module_path_error "$name 自身的物理路径逃逸测试根：$value" ;;
        esac
    fi
}

require_test_derived_leaf() {
    local name="$1"
    local value="$2"
    local root="$3"

    require_test_derived_path "$name" "$value" "$root"
    [[ ! -L "$value" ]] || module_path_error "$name 不能是符号链接：$value"
    [[ ! -d "$value" ]] || module_path_error "$name 不能是目录：$value"
}

init_module_paths() {
    local test_root="${LINUX_SETUP_TEST_ROOT:-}"
    local real_root=""

    if [[ "${LINUX_SETUP_TEST_MODE:-}" != "1" ]]; then
        ZRAM_CONFIG="/etc/systemd/zram-generator.conf"
        SYSCTL_CONFIG="/etc/sysctl.d/99-zram.conf"
        SYSTEM_TUNING_CONFIG="/etc/sysctl.d/99-system-optimize.conf"
        JOURNALD_DROPIN="/etc/systemd/journald.conf.d/90-linux-setup.conf"
        THP_CONFIG="/etc/tmpfiles.d/90-linux-setup-thp.conf"
        STATE_DIR="/var/lib/linux-setup/system-optimize"
        SYSFS_ROOT="/sys"
        FSTAB="/etc/fstab"
        OS_RELEASE_FILE="/etc/os-release"
        RUN_STATE_DIR="/run/linux-setup/system-optimize"
    else
        [[ -n "$test_root" ]] || module_path_error "LINUX_SETUP_TEST_ROOT 不能为空"
        [[ "$test_root" == /* ]] || module_path_error "LINUX_SETUP_TEST_ROOT 必须是绝对路径"
        if path_has_parent_reference "$test_root"; then
            module_path_error "LINUX_SETUP_TEST_ROOT 不能包含 ..：$test_root"
        fi
        [[ -d "$test_root" ]] || module_path_error "LINUX_SETUP_TEST_ROOT 不存在：$test_root"
        real_root=$(cd -P "$test_root" && pwd -P) ||
            module_path_error "LINUX_SETUP_TEST_ROOT 不可解析：$test_root"
        case "$real_root" in
            / | /etc | /usr | /var | /run | /sys | /proc | /dev | /boot | /bin | /sbin | /lib | /lib64 | /root | /home)
                module_path_error "LINUX_SETUP_TEST_ROOT 不能是系统目录：$real_root"
                ;;
            /etc/* | /usr/* | /var/* | /run/* | /sys/* | /proc/* | /dev/* | /boot/* | /bin/* | /sbin/* | /lib/* | /lib64/* | /root/* | /home/*)
                module_path_error "LINUX_SETUP_TEST_ROOT 不能位于系统目录下：$real_root"
                ;;
        esac

        ZRAM_CONFIG="${LINUX_SETUP_ZRAM_CONFIG:-}"
        SYSCTL_CONFIG="${LINUX_SETUP_SYSCTL_CONFIG:-}"
        THP_CONFIG="${LINUX_SETUP_THP_CONFIG:-}"
        STATE_DIR="${LINUX_SETUP_STATE_DIR:-}"
        SYSFS_ROOT="${LINUX_SETUP_SYSFS_ROOT:-}"
        FSTAB="${LINUX_SETUP_FSTAB:-$(dirname "$ZRAM_CONFIG")/fstab}"
        OS_RELEASE_FILE="${LINUX_SETUP_OS_RELEASE:-$(dirname "$ZRAM_CONFIG")/os-release}"

        require_test_leaf_path LINUX_SETUP_ZRAM_CONFIG "$ZRAM_CONFIG" "$real_root"
        require_test_leaf_path LINUX_SETUP_SYSCTL_CONFIG "$SYSCTL_CONFIG" "$real_root"
        require_test_leaf_path LINUX_SETUP_THP_CONFIG "$THP_CONFIG" "$real_root"
        require_test_directory_path LINUX_SETUP_STATE_DIR "$STATE_DIR" "$real_root"
        require_test_directory_path LINUX_SETUP_SYSFS_ROOT "$SYSFS_ROOT" "$real_root"
        require_test_leaf_path LINUX_SETUP_FSTAB "$FSTAB" "$real_root"
        require_test_leaf_path LINUX_SETUP_OS_RELEASE "$OS_RELEASE_FILE" "$real_root"
        SYSTEM_TUNING_CONFIG="$(dirname "$SYSCTL_CONFIG")/99-system-optimize.conf"
        JOURNALD_DROPIN="$(dirname "$ZRAM_CONFIG")/journald.conf.d/90-linux-setup.conf"
        RUN_STATE_DIR="$real_root/run/linux-setup/system-optimize"
    fi

    FSTAB_MIGRATION_PENDING="$RUN_STATE_DIR/fstab-migration.pending"
    ZSWAP_SERVICE_CONFIG="$(dirname "$ZRAM_CONFIG")/system/linux-setup-disable-zswap.service"
    ZRAM_SWAP_DROPIN="$(dirname "$ZRAM_CONFIG")/system/dev-zram0.swap.d/90-linux-setup-zswap.conf"
    SWAP_TARGET_DROPIN="$(dirname "$ZRAM_CONFIG")/system/swap.target.d/90-linux-setup-zswap.conf"

    if [[ "${LINUX_SETUP_TEST_MODE:-}" == "1" ]]; then
        require_test_derived_leaf SYSTEM_TUNING_CONFIG "$SYSTEM_TUNING_CONFIG" "$real_root"
        require_test_derived_path RUN_STATE_DIR "$RUN_STATE_DIR" "$real_root"
        require_test_derived_leaf JOURNALD_DROPIN "$JOURNALD_DROPIN" "$real_root"
        require_test_derived_leaf ZSWAP_SERVICE_CONFIG "$ZSWAP_SERVICE_CONFIG" "$real_root"
        require_test_derived_leaf ZRAM_SWAP_DROPIN "$ZRAM_SWAP_DROPIN" "$real_root"
        require_test_derived_leaf SWAP_TARGET_DROPIN "$SWAP_TARGET_DROPIN" "$real_root"
    fi

    readonly ZRAM_CONFIG SYSCTL_CONFIG SYSTEM_TUNING_CONFIG JOURNALD_DROPIN THP_CONFIG \
        STATE_DIR RUN_STATE_DIR FSTAB_MIGRATION_PENDING SYSFS_ROOT FSTAB OS_RELEASE_FILE \
        ZSWAP_SERVICE_CONFIG ZRAM_SWAP_DROPIN SWAP_TARGET_DROPIN
}

init_module_paths

# === 日志函数 ===
log() {
    local msg="$1"
    local level="${2:-info}"
    local -A colors=(
        [info]="\033[0;36m"
        [warn]="\033[0;33m"
        [error]="\033[0;31m"
        [debug]="\033[0;35m"
    )

    if [[ "$level" == "debug" && "${DEBUG:-}" != "1" ]]; then
        return 0
    fi

    echo -e "${colors[$level]:-\033[0;32m}${msg}\033[0m" >&2
}

# === 配置文件备份与恢复 ===
backup_managed_file() {
    local target="$1"
    local initial_backup="${target}.initial-backup"
    local previous_backup="${target}.previous-backup"
    local initial_absent="${target}.initial-absent"
    local previous_absent="${target}.previous-absent"
    local initial_unknown="${target}.initial-unknown"

    if [[ ! -e "$initial_backup" && ! -e "$initial_absent" && ! -e "$initial_unknown" ]]; then
        if [[ -e "$target" || -L "$target" ]]; then
            cp -a "$target" "$initial_backup" || return 1
        else
            install -D -m 0600 /dev/null "$initial_absent" || return 1
        fi
    fi

    rm -f "$previous_backup" "$previous_absent"
    if [[ -e "$target" || -L "$target" ]]; then
        cp -a "$target" "$previous_backup" || return 1
    else
        install -D -m 0600 /dev/null "$previous_absent" || return 1
    fi
}

restore_managed_file() {
    local target="$1"
    local scope="$2"
    local backup="${target}.${scope}-backup"
    local absent="${target}.${scope}-absent"
    local unknown="${target}.${scope}-unknown"
    local target_dir
    local temp_path

    if [[ -e "$backup" || -L "$backup" ]]; then
        target_dir=$(dirname "$target")
        if ! install -d -m 0755 "$target_dir"; then
            log "无法创建配置目录：$target_dir" "error"
            return 1
        fi
        # 先复制到目标目录内的临时文件，成功后再原子替换，避免先删后复制。
        temp_path=$(mktemp "$target_dir/.restore.XXXXXX") || {
            log "无法在 $target_dir 创建临时文件" "error"
            return 1
        }
        if ! cp -a "$backup" "$temp_path"; then
            log "复制备份失败：$backup" "error"
            rm -f "$temp_path" || true
            return 1
        fi
        if ! mv -f "$temp_path" "$target"; then
            log "替换配置失败：$target" "error"
            rm -f "$temp_path" || true
            return 1
        fi
        return 0
    fi

    if [[ -e "$absent" ]]; then
        if ! rm -f "$target"; then
            log "删除配置失败：$target" "error"
            return 1
        fi
        return 0
    fi

    if [[ -e "$unknown" ]]; then
        log "初始状态未知，跳过恢复：$target" "warn"
        return 2
    fi

    log "没有 $scope 配置状态，跳过恢复：$target" "warn"
    return 2
}

prepare_legacy_backup_state() {
    local target
    local marker

    while IFS='|' read -r target marker; do
        [[ -n "$target" ]] || continue
        if [[ ! -e "${target}.initial-backup" && ! -e "${target}.initial-absent" &&
            ! -e "${target}.initial-unknown" && -f "$target" ]] &&
            grep -Fq "$marker" "$target"; then
            install -D -m 0600 /dev/null "${target}.initial-unknown"
        fi
    done <<EOF
$ZRAM_CONFIG|Zram 配置：由 system-optimize.sh 自动生成
$SYSCTL_CONFIG|Zram 相关内核参数：由 system-optimize.sh 自动生成
EOF
}

backup_system_configs() {
    local target

    prepare_legacy_backup_state
    for target in \
        "$ZRAM_CONFIG" \
        "$SYSCTL_CONFIG" \
        "$SYSTEM_TUNING_CONFIG" \
        "$JOURNALD_DROPIN" \
        "$THP_CONFIG" \
        "$ZSWAP_SERVICE_CONFIG" \
        "$ZRAM_SWAP_DROPIN" \
        "$SWAP_TARGET_DROPIN"; do
        backup_managed_file "$target" || return 1
    done
}

capture_sysctl_values() {
    local config_file="$1"
    local output_file="$2"
    local key
    local value
    local temp_file

    [[ -n "$output_file" ]] || return 1
    temp_file=$(mktemp) || return 1

    if [[ -f "$config_file" ]]; then
        while IFS='=' read -r key _; do
            key="${key//[[:space:]]/}"
            [[ -n "$key" && "$key" != \#* ]] || continue
            # 每个键只读一次；读不到或为空都不写入快照。
            value=$(sysctl -n "$key" 2>/dev/null) || continue
            [[ -n "$value" ]] || continue
            if ! printf '%s=%s\n' "$key" "$value" >> "$temp_file"; then
                log "写入 sysctl 快照失败：$output_file" "error"
                rm -f "$temp_file" || true
                return 1
            fi
        done < "$config_file"
    fi

    # 完整快照先写临时文件，成功后才替换正式快照。
    if ! mv -f "$temp_file" "$output_file"; then
        log "替换 sysctl 快照失败：$output_file" "error"
        rm -f "$temp_file" || true
        return 1
    fi
}

# 0=全部恢复，1=有失败，2=没有可信快照。
restore_sysctl_values() {
    local values_file="$1"
    local key
    local value
    local failed=false

    [[ -f "$values_file" ]] || return 2
    while IFS='=' read -r key value; do
        [[ -n "$key" ]] || continue
        if ! sysctl -w "$key=$value" >/dev/null 2>&1; then
            log "运行值恢复失败：$key" "warn"
            failed=true
        fi
    done < "$values_file"

    [[ "$failed" == "false" ]]
}

# zram 运行快照必须同时含两个有效值，缺失/空/损坏都不算完整。
zram_sysctl_snapshot_complete() {
    local values_file="$1"
    local key
    local value
    local has_swappiness=false
    local has_page_cluster=false

    [[ -f "$values_file" ]] || return 1
    while IFS='=' read -r key value; do
        key="${key//[[:space:]]/}"
        value="${value//[[:space:]]/}"
        [[ -n "$key" && -n "$value" ]] || continue
        case "$key" in
            vm.swappiness)
                if [[ "$value" =~ ^[0-9]+$ ]]; then
                    has_swappiness=true
                fi
                ;;
            vm.page-cluster)
                if [[ "$value" =~ ^[0-9]+$ ]]; then
                    has_page_cluster=true
                fi
                ;;
        esac
    done < "$values_file"

    [[ "$has_swappiness" == "true" && "$has_page_cluster" == "true" ]]
}

# === APT 锁处理 ===
wait_for_apt() {
    local waited=0
    local lock_files=(
        /var/lib/dpkg/lock-frontend
        /var/lib/dpkg/lock
        /var/lib/apt/lists/lock
        /var/cache/apt/archives/lock
    )

    while fuser "${lock_files[@]}" >/dev/null 2>&1; do
        if (( waited >= APT_LOCK_TIMEOUT )); then
            log "APT/dpkg 被占用超过 ${APT_LOCK_TIMEOUT} 秒，请等待其他软件包操作完成后重试" "error"
            return 1
        fi

        if (( waited == 0 )); then
            log "等待 APT/dpkg 锁释放..." "warn"
        fi

        sleep "$APT_LOCK_INTERVAL"
        ((waited += APT_LOCK_INTERVAL))
    done
}

# === Swap / Zram 状态 ===
show_swap_status() {
    local swappiness
    local swap_info

    swappiness=$(cat /proc/sys/vm/swappiness 2>/dev/null || echo "unknown")
    echo "Swap 配置: swappiness=$swappiness"

    show_zswap_status
    show_zram_compression_status

    swap_info=$(swapon --noheadings --show 2>/dev/null || true)

    if [[ -z "$swap_info" ]]; then
        echo "Swap 状态: 无活动设备"
        return 0
    fi

    echo "Swap 状态:"

    while read -r device _type size used priority; do
        [[ -z "$device" ]] && continue

        local display_type="磁盘"
        [[ "$device" == *"/zram"* ]] && display_type="Zram"

        echo "  - $display_type: $device ($size，已用 $used，优先级 $priority)"
    done <<< "$swap_info"

    return 0
}

get_zram_used_bytes() {
    awk '
        $1 == "/dev/zram0" {
            print $4 * 1024
            exit
        }
    ' /proc/swaps
}

get_zram_size() {
    awk '
        $1 == "/dev/zram0" {
            printf "%.1fG\n", $3 / 1024 / 1024
            exit
        }
    ' /proc/swaps
}

get_zram_priority() {
    awk '
        $1 == "/dev/zram0" {
            print $5
            exit
        }
    ' /proc/swaps
}

is_zram_active() {
    systemctl is-active --quiet systemd-zram-setup@zram0.service &&
        [[ -b /dev/zram0 ]] &&
        awk '$1 == "/dev/zram0" {found=1} END {exit !found}' /proc/swaps
}

# /proc/swaps 第五列是运行中的 swap 优先级。
get_zram_priority() {
    awk '
        $1 == "/dev/zram0" {
            print $5
            exit
        }
    ' /proc/swaps
}

# 运行容量只从 /sys/block/zram0/disksize 读取，单位字节。
get_zram_runtime_bytes() {
    local path="$SYSFS_ROOT/block/zram0/disksize"
    local value

    [[ -r "$path" ]] || return 1
    value=$(cat "$path" 2>/dev/null) || return 1
    [[ "$value" =~ ^[0-9]+$ ]] || return 1
    (( value > 0 )) || return 1
    printf '%s\n' "$value"
}

# 活动压缩算法取 comp_algorithm 中被方括号标记的项。
get_zram_active_algorithm() {
    local path="$SYSFS_ROOT/block/zram0/comp_algorithm"

    [[ -r "$path" ]] || return 1
    awk '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^\[.*\]$/) {
                    mode = $i
                    gsub(/[\[\]]/, "", mode)
                    print mode
                    exit
                }
            }
        }
    ' "$path"
}

# 只把交换设备名和类型投影出来；/dev/zram* 不算作宿主磁盘 swap。
# 同时检查 /etc/fstab 的 swap 类型，覆盖“已配置但本次启动未激活”的磁盘 swap。
non_zram_swap_present() {
    local name

    while read -r name _; do
        [[ "$name" == "NAME" || -z "$name" ]] && continue
        [[ "$name" == /dev/zram* ]] && continue
        return 0
    done < <(swapon --noheadings --show=NAME 2>/dev/null || true)

    if fstab_auto_disk_swap_present; then
        return 0
    fi

    return 1
}

# 只有 fstab 中仍带 auto 的磁盘 swap 才算“开机启用”；noauto 行重启后不会激活。
fstab_auto_disk_swap_present() {
    [[ -r "$FSTAB" ]] || return 1
    awk '
        /^[[:space:]]*(#|$)/ { next }
        NF >= 4 && $3 == "swap" && $1 !~ /^\/dev\/zram/ {
            noauto = 0
            count = split($4, options, ",")
            for (i = 1; i <= count; i++) {
                if (options[i] == "noauto") noauto = 1
            }
            if (!noauto) found = 1
        }
        END { exit !found }
    ' "$FSTAB"
}

# 只判断能否真正打开控制终端；节点可读写不代表当前进程有 tty。
zram_interactive() {
    ( : <>/dev/tty ) 2>/dev/null
}

confirm_switch_to_pure_zram() {
    local choice

    printf '检测到磁盘 swap 与 Zram 共存。是否切换为纯 Zram（重启后生效，默认保留）？[y/N]: ' >/dev/tty
    read -r choice </dev/tty || return 1
    [[ "$choice" =~ ^[Yy]$ ]]
}

# 只删除本模块带标记的旧策略文件；宿主自己的 sysctl/drop-in 不动。
zram_legacy_policy_present() {
    local target

    if [[ -f "$SYSCTL_CONFIG" ]] &&
        grep -Fq 'Zram 相关内核参数：由 system-optimize.sh 自动生成' "$SYSCTL_CONFIG"; then
        return 0
    fi
    for target in "$ZSWAP_SERVICE_CONFIG" "$ZRAM_SWAP_DROPIN" "$SWAP_TARGET_DROPIN"; do
        if [[ -f "$target" ]] &&
            grep -Fq '由 system-optimize.sh 自动生成' "$target"; then
            return 0
        fi
    done
    return 1
}

confirm_retract_legacy_policy() {
    local choice

    printf '检测到本模块旧的 Zram 全局策略设置。是否撤回并交还宿主（默认保留）？[y/N]: ' >/dev/tty
    read -r choice </dev/tty || return 1
    [[ "$choice" =~ ^[Yy]$ ]]
}

# 只删本模块标记文件；部分删除时列出残留，不声称设置仍原样保留。
retract_legacy_zram_policy() {
    local target
    local residual=""

    if [[ -f "$SYSCTL_CONFIG" ]] &&
        grep -Fq 'Zram 相关内核参数：由 system-optimize.sh 自动生成' "$SYSCTL_CONFIG"; then
        rm -f "$SYSCTL_CONFIG" || residual="$residual $SYSCTL_CONFIG"
    fi
    if [[ -f "$ZSWAP_SERVICE_CONFIG" ]] &&
        grep -Fq '由 system-optimize.sh 自动生成' "$ZSWAP_SERVICE_CONFIG"; then
        # 停止 RemainAfterExit 纠偏 unit 不会改写 zswap 运行值。
        systemctl stop linux-setup-disable-zswap.service >/dev/null 2>&1 || true
    fi
    for target in "$ZSWAP_SERVICE_CONFIG" "$ZRAM_SWAP_DROPIN" "$SWAP_TARGET_DROPIN"; do
        if [[ -f "$target" ]] &&
            grep -Fq '由 system-optimize.sh 自动生成' "$target"; then
            rm -f "$target" || residual="$residual $target"
        fi
    done
    if [[ -n "$residual" ]]; then
        log "旧 Zram 策略只删除了部分文件，仍残留：$residual" "error"
        return 1
    fi
    if ! systemctl daemon-reload; then
        log "旧策略文件已删除，但 daemon-reload 失败" "error"
        return 1
    fi
    log "已撤回本模块旧的 Zram 全局策略；运行中的 zswap/VM 值本轮未改，重启后按宿主策略" "info"
}

# 持久化纯 Zram 开机配置，但不改变当前运行值。
prepare_pure_zram_boot_config() {
    local swappiness="$1"

    if ! write_zram_sysctl_config "$swappiness"; then
        log "纯 Zram sysctl 配置写入失败" "error"
        return 1
    fi
    if ! write_zswap_config; then
        log "关闭 zswap 的开机配置写入失败" "error"
        return 1
    fi
    if ! systemctl daemon-reload; then
        log "纯 Zram 开机配置写入后 daemon-reload 失败" "error"
        return 1
    fi
}

# 无本轮前态的目标跳过；任一目标恢复失败返回 1。
rollback_pure_zram_boot_config() {
    local target
    local status=0

    for target in "$SYSCTL_CONFIG" "$ZSWAP_SERVICE_CONFIG" "$ZRAM_SWAP_DROPIN" "$SWAP_TARGET_DROPIN"; do
        restore_managed_file "$target" previous || status=$?
        (( status == 0 || status == 2 )) || return 1
        status=0
    done
    systemctl daemon-reload >/dev/null 2>&1 || true
    return 0
}

# 把 fstab 中开机启用的磁盘 swap 渲染为 noauto；迁移和 restore-swap 共用同一结果。
render_fstab_swap_noauto() {
    awk '
        /^[[:space:]]*(#|$)/ { print; next }
        NF >= 4 && $3 == "swap" && $1 !~ /^\/dev\/zram/ {
            noauto = 0
            count = split($4, options, ",")
            for (i = 1; i <= count; i++) {
                if (options[i] == "noauto") noauto = 1
            }
            if (!noauto) {
                updated = ""
                for (i = 1; i <= count; i++) {
                    if (options[i] == "auto") continue
                    updated = updated (updated == "" ? "" : ",") options[i]
                }
                $4 = updated == "" ? "noauto" : updated ",noauto"
                print
                next
            }
        }
        { print $0 }
    ' "$1"
}

restore_fstab_swap_backup() {
    local requested="$1"
    local backup
    local expected
    local target_dir
    local temp_path

    case "$requested" in
        */*) backup="$requested" ;;
        *) backup="$STATE_DIR/$requested" ;;
    esac
    case "$(basename "$backup")" in
        fstab.before-zram-migration.*) ;;
        *)
            log "不是本模块的 fstab 迁移备份：$requested" "error"
            return 1
            ;;
    esac
    if [[ "$(dirname "$backup")" != "$STATE_DIR" || ! -f "$backup" || -L "$backup" ]]; then
        log "找不到可信的 fstab 迁移备份：$backup" "error"
        return 1
    fi

    if cmp -s "$backup" "$FSTAB"; then
        if ! rm -f "$FSTAB_MIGRATION_PENDING"; then
            log "无法清除本次启动的迁移待重启状态：$FSTAB_MIGRATION_PENDING" "error"
            return 1
        fi
        echo "fstab 已是该备份内容，无需恢复"
        return 0
    fi

    # 由该备份渲染出的迁移结果；只有当前 fstab 与它逐字节一致才回写，避免覆盖迁移后的新增项。
    expected=$(mktemp) || return 1
    if ! render_fstab_swap_noauto "$backup" > "$expected"; then
        rm -f "$expected"
        log "无法渲染 fstab 迁移结果" "error"
        return 1
    fi
    if ! cmp -s "$FSTAB" "$expected"; then
        rm -f "$expected"
        log "当前 fstab 与该备份的迁移结果不一致（迁移后可能还有其他改动），无法自动恢复；备份：$backup" "error"
        log "请对比当前 /etc/fstab 与该备份后手工处理，未改动任何文件" "warn"
        return 1
    fi

    target_dir=$(dirname "$FSTAB")
    temp_path=$(mktemp "$target_dir/.fstab.restore.XXXXXX") || {
        rm -f "$expected"
        return 1
    }
    if ! cp -a "$backup" "$temp_path" ||
        ! chmod --reference="$FSTAB" "$temp_path" ||
        ! chown --reference="$FSTAB" "$temp_path" ||
        ! mv -f "$temp_path" "$FSTAB"; then
        rm -f "$temp_path" "$expected"
        log "恢复 fstab 失败，未完成替换；备份：$backup" "error"
        return 1
    fi
    rm -f "$expected"
    if ! rm -f "$FSTAB_MIGRATION_PENDING"; then
        log "已恢复 fstab，但无法清除本次启动的迁移待重启状态：$FSTAB_MIGRATION_PENDING" "error"
        return 1
    fi
    echo "已恢复该备份中的 fstab 磁盘 swap 开机条目；运行中的 swap 未改动，重启后生效"
}

migrate_fstab_swap_to_noauto() {
    local backup
    local target_dir
    local temp_path

    # 每次迁移独占一份精确备份，仅用于人工恢复，不自动覆盖可能已再改动的 fstab。
    backup=$(mktemp "$STATE_DIR/fstab.before-zram-migration.XXXXXX") || return 1
    if ! cp -a "$FSTAB" "$backup"; then
        rm -f "$backup"
        log "无法备份 fstab，未做任何迁移" "error"
        return 1
    fi
    target_dir=$(dirname "$FSTAB")
    temp_path=$(mktemp "$target_dir/.fstab.zram.XXXXXX") || return 1
    if ! render_fstab_swap_noauto "$FSTAB" > "$temp_path"; then
        rm -f "$temp_path"
        log "生成新的 fstab 失败，原文件未改动" "error"
        return 1
    fi
    if ! chmod --reference="$FSTAB" "$temp_path" ||
        ! chown --reference="$FSTAB" "$temp_path"; then
        rm -f "$temp_path"
        log "无法保持 fstab 的 owner/mode，未做任何迁移" "error"
        return 1
    fi
    if ! mv -f "$temp_path" "$FSTAB"; then
        rm -f "$temp_path"
        log "替换 fstab 失败，原文件保持不变" "error"
        return 1
    fi
    if ! install -D -m 0600 /dev/null "$FSTAB_MIGRATION_PENDING"; then
        log "无法记录本次启动的 fstab 迁移待重启状态：$FSTAB_MIGRATION_PENDING" "warn"
    fi
    log "已将 /etc/fstab 中开机启用的磁盘 swap 置为 noauto；当前运行中的磁盘 swap 仍在使用，重启后才生效" "info"
    log "systemd 原生 .swap 优先于 fstab，其他启动管理者也可能另行激活；本模块不处理这些来源" "warn"
    log "fstab 备份：$backup；恢复：sudo bash ./system-optimize.sh restore-swap $(basename "$backup")" "info"
    return 0
}

# === Zswap 控制 ===
zswap_parameter_path() {
    printf '%s/module/zswap/parameters/%s\n' "$SYSFS_ROOT" "$1"
}

get_zswap_state() {
    local path
    local value

    path=$(zswap_parameter_path enabled)
    if [[ ! -e "$path" ]]; then
        echo "unavailable"
        return 0
    fi

    if ! value=$(cat "$path" 2>/dev/null); then
        echo "unknown"
        return 0
    fi

    case "$value" in
        Y | 1) echo "enabled" ;;
        N | 0) echo "disabled" ;;
        *) echo "unknown" ;;
    esac
    return 0
}

zswap_snapshot_value() {
    case "$1" in
        enabled) echo "Y" ;;
        disabled) echo "N" ;;
        unavailable) echo "unavailable" ;;
        *) echo "unknown" ;;
    esac
}

show_zswap_status() {
    local state
    local compressor
    local zpool
    local max_pool_percent

    state=$(get_zswap_state)
    echo "zswap: $state"

    if [[ "$state" != "unavailable" ]]; then
        compressor=$(cat "$(zswap_parameter_path compressor)" 2>/dev/null || true)
        zpool=$(cat "$(zswap_parameter_path zpool)" 2>/dev/null || true)
        max_pool_percent=$(cat "$(zswap_parameter_path max_pool_percent)" 2>/dev/null || true)
        echo "  compressor=${compressor:-unknown} zpool=${zpool:-unknown} max_pool_percent=${max_pool_percent:-unknown}"
    fi

    return 0
}

show_zram_compression_status() {
    local mm_stat_path="$SYSFS_ROOT/block/zram0/mm_stat"
    local algorithm
    local orig_data_size
    local compr_data_size
    local mem_used_total
    local ratio

    algorithm=$(get_zram_active_algorithm || true)
    echo "Zram 活动压缩算法: ${algorithm:-unknown}"

    if [[ ! -r "$mm_stat_path" ]]; then
        echo "Zram 压缩比（原始/压缩）: N/A"
        return 0
    fi

    orig_data_size=""
    compr_data_size=""
    mem_used_total=""
    read -r orig_data_size compr_data_size mem_used_total _ < "$mm_stat_path" || true

    if [[ ! "$orig_data_size" =~ ^[0-9]+$ ||
        ! "$compr_data_size" =~ ^[0-9]+$ ||
        ! "$mem_used_total" =~ ^[0-9]+$ ]]; then
        echo "Zram 压缩比（原始/压缩）: N/A"
        return 0
    fi

    echo "Zram mm_stat: orig_data_size=${orig_data_size} compr_data_size=${compr_data_size} mem_used_total=${mem_used_total}"

    if (( compr_data_size > 0 )); then
        ratio=$(awk -v orig="$orig_data_size" -v comp="$compr_data_size" \
            'BEGIN {printf "%.2f", orig / comp}')
        echo "Zram 压缩比（原始/压缩）: ${ratio}"
    else
        echo "Zram 压缩比（原始/压缩）: N/A（空设备或无压缩数据）"
    fi

    if (( mem_used_total > 0 )); then
        ratio=$(awk -v orig="$orig_data_size" -v used="$mem_used_total" \
            'BEGIN {printf "%.2f", orig / used}')
        echo "Zram 占用比（原始/实际占用）: ${ratio}"
    else
        echo "Zram 占用比（原始/实际占用）: N/A（空设备或无压缩数据）"
    fi

    return 0
}

capture_zswap_state() {
    local state
    local snapshot="$STATE_DIR/zswap-enabled.previous-runtime"
    local initial="$STATE_DIR/zswap-enabled.initial-runtime"

    state=$(zswap_snapshot_value "$(get_zswap_state)")
    if ! printf '%s\n' "$state" > "$snapshot"; then
        log "无法写入 zswap 运行快照：$snapshot" "error"
        return 1
    fi
    if ! chmod 600 "$snapshot"; then
        log "无法设置 zswap 运行快照权限：$snapshot" "error"
        return 1
    fi

    if [[ ! -f "$initial" ]]; then
        if ! cp -a "$snapshot" "$initial"; then
            log "无法写入 zswap 初始运行快照：$initial" "error"
            return 1
        fi
    fi

    if [[ "$state" == "unknown" ]]; then
        log "zswap 运行状态无法识别，快照标记为 unknown" "warn"
    fi

    return 0
}

restore_zswap_state() {
    local scope="$1"
    local snapshot="$STATE_DIR/zswap-enabled.${scope}-runtime"
    local path
    local value
    local state

    case "$scope" in
        previous | initial) ;;
        *)
            log "恢复范围必须是 previous 或 initial" "error"
            return 1
            ;;
    esac

    if [[ ! -f "$snapshot" ]]; then
        log "缺少 zswap ${scope} 运行快照，无法恢复运行值" "warn"
        return 2
    fi

    path=$(zswap_parameter_path enabled)
    if [[ ! -e "$path" ]]; then
        log "zswap 参数节点不存在，运行值无法恢复" "warn"
        return 2
    fi

    value=$(cat "$snapshot" 2>/dev/null || true)
    case "$value" in
        Y | N) ;;
        *)
            log "zswap 运行快照值不可信：$snapshot" "warn"
            return 2
            ;;
    esac

    if ! printf '%s\n' "$value" > "$path"; then
        log "写入 zswap 运行值失败：$path" "warn"
        return 1
    fi

    state=$(get_zswap_state)
    case "$value:$state" in
        Y:enabled | N:disabled) return 0 ;;
    esac

    log "zswap 运行值回读不符：期望 $value，实际 $state" "warn"
    return 1
}

render_zswap_service_config() {
    cat <<'EOF'
# 由 system-optimize.sh 自动生成。
[Unit]
Description=Disable zswap before managed swap activation
DefaultDependencies=no
Before=dev-zram0.swap swap.target
ConditionPathExists=/sys/module/zswap/parameters/enabled

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=10s
ExecStart=/bin/sh -c 'printf 0 > /sys/module/zswap/parameters/enabled || exit 1; read -r state < /sys/module/zswap/parameters/enabled || exit 1; case "$$state" in N|0) exit 0 ;; *) exit 1 ;; esac'
EOF
}

render_zswap_dropin_config() {
    cat <<'EOF'
# 由 system-optimize.sh 自动生成。
[Unit]
Wants=linux-setup-disable-zswap.service
After=linux-setup-disable-zswap.service
EOF
}

write_zswap_config() {
    local temp_file
    local target

    temp_file=$(mktemp) || return 1

    if ! render_zswap_service_config > "$temp_file"; then
        rm -f "$temp_file"
        return 1
    fi
    if ! install -D -m 0644 "$temp_file" "$ZSWAP_SERVICE_CONFIG"; then
        rm -f "$temp_file"
        return 1
    fi

    if ! render_zswap_dropin_config > "$temp_file"; then
        rm -f "$temp_file"
        return 1
    fi
    for target in "$ZRAM_SWAP_DROPIN" "$SWAP_TARGET_DROPIN"; do
        if ! install -D -m 0644 "$temp_file" "$target"; then
            rm -f "$temp_file"
            return 1
        fi
    done

    rm -f "$temp_file"
    return 0
}

file_mode() {
    stat -c '%a' "$1" 2>/dev/null || echo "unknown"
}

zswap_config_matches() {
    local temp_file

    temp_file=$(mktemp) || return 1

    if ! render_zswap_service_config > "$temp_file"; then
        rm -f "$temp_file"
        return 1
    fi
    if ! cmp -s "$temp_file" "$ZSWAP_SERVICE_CONFIG"; then
        rm -f "$temp_file"
        return 1
    fi

    if ! render_zswap_dropin_config > "$temp_file"; then
        rm -f "$temp_file"
        return 1
    fi
    if ! cmp -s "$temp_file" "$ZRAM_SWAP_DROPIN"; then
        rm -f "$temp_file"
        return 1
    fi
    if ! cmp -s "$temp_file" "$SWAP_TARGET_DROPIN"; then
        rm -f "$temp_file"
        return 1
    fi

    rm -f "$temp_file"

    [[ "$(file_mode "$ZSWAP_SERVICE_CONFIG")" == "644" ]] || return 1
    [[ "$(file_mode "$ZRAM_SWAP_DROPIN")" == "644" ]] || return 1
    [[ "$(file_mode "$SWAP_TARGET_DROPIN")" == "644" ]] || return 1

    return 0
}

setup_zswap() {
    local state
    local restart_ok=true

    # 每次进入都重新采集：快照失败时直接返回，调用方只回滚已写的 generator/sysctl。
    if ! capture_zswap_state; then
        log "zswap 运行快照保存失败；本轮不写 zswap 配置、不重启服务" "error"
        show_zswap_status
        return 1
    fi
    ZSWAP_TOUCHED_ROUND=1
    if ! write_zswap_config; then
        log "zswap 控制文件写入失败" "error"
        show_zswap_status
        return 1
    fi

    if ! systemctl daemon-reload; then
        log "systemctl daemon-reload 失败，跳过 zswap 服务重启" "error"
        show_zswap_status
        return 1
    fi

    # 每次 install 都 restart：unit 已 active 时 start 不会重新执行 ExecStart。
    if ! systemctl restart linux-setup-disable-zswap.service; then
        log "linux-setup-disable-zswap.service 重启失败，继续独立回读实际状态" "warn"
        restart_ok=false
    fi

    state=$(get_zswap_state)
    case "$state" in
        unavailable)
            show_zswap_status
            return 0
            ;;
        disabled)
            show_zswap_status
            if [[ "$restart_ok" == "true" ]]; then
                return 0
            fi
            log "zswap 运行值已为 disabled，但纠偏服务重启失败" "warn"
            return 1
            ;;
        enabled)
            log "zswap 仍处于 enabled：纠偏服务未能关闭 zswap" "error"
            show_zswap_status
            return 1
            ;;
        *)
            log "zswap 运行状态无法确认" "error"
            show_zswap_status
            return 1
            ;;
    esac
}

# === Zram 配置 ===
get_optimal_zram_config() {
    # 单调容量：随内存增长不下降，8 GiB 封顶，避免大内存主机生成过大的逻辑设备。
    # 纯 zram 部署统一 swappiness=100；混合磁盘 swap 是否沿用该策略由 setup_zram 判断。
    echo "min(ram, 8192),100"
}

write_zram_generator_config() {
    local zram_size="$1"

    if ! cat > "$ZRAM_CONFIG" <<EOF
# Zram 配置：由 system-optimize.sh 自动生成
[zram0]
zram-size = ${zram_size}
compression-algorithm = zstd
swap-priority = 100
EOF
    then
        log "写入 Zram 配置失败：$ZRAM_CONFIG" "error"
        return 1
    fi
}

write_zram_sysctl_config() {
    local swappiness="$1"

    if ! cat > "$SYSCTL_CONFIG" <<EOF
# Zram 相关内核参数：由 system-optimize.sh 自动生成
vm.swappiness = ${swappiness}
vm.page-cluster = 0
EOF
    then
        log "写入 Zram sysctl 配置失败：$SYSCTL_CONFIG" "error"
        return 1
    fi

    # zswap 由 linux-setup-disable-zswap.service 在 swap 激活前关闭；
    # kernel.zswap.enabled 在多数内核不存在，写进 sysctl 会让整份配置应用失败。
    return 0
}

apply_zram_sysctl() {
    if ! sysctl -p "$SYSCTL_CONFIG" >/dev/null 2>&1; then
        log "无法立即应用 Zram sysctl 配置，重启后会自动生效" "warn"
        return 1
    fi
}

get_zram_config_value() {
    local key="$1"

    [[ -f "$ZRAM_CONFIG" ]] || return 1

    awk -F= -v key="$key" '
        $1 ~ "^[[:space:]]*" key "[[:space:]]*$" {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            print $2
            exit
        }
    ' "$ZRAM_CONFIG"
}

get_zram_sysctl_value() {
    local key="$1"

    [[ -f "$SYSCTL_CONFIG" ]] || return 1

    awk -F= -v key="$key" '
        $1 ~ "^[[:space:]]*" key "[[:space:]]*$" {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            print $2
            exit
        }
    ' "$SYSCTL_CONFIG"
}

zram_config_matches() {
    local target_size="$1"
    local target_swappiness="$2"
    local swap_policy="${3:-pure}"
    local current_size
    local current_swappiness
    local page_cluster
    local zswap_state

    is_zram_active || return 1

    current_size=$(get_zram_config_value "zram-size" || true)
    [[ "$current_size" == "$target_size" ]] || return 1

    # 混合磁盘 swap 时全局 VM 策略归宿主，本模块不要求自己那份 sysctl/zswap 配置。
    if [[ "$swap_policy" == "pure" ]]; then
        current_swappiness=$(get_zram_sysctl_value "vm.swappiness" || true)
        page_cluster=$(get_zram_sysctl_value "vm.page-cluster" || true)
        [[ "$current_swappiness" == "$target_swappiness" ]] || return 1
        [[ "$page_cluster" == "0" ]] || return 1

        # 旧版本会写 kernel.zswap.enabled；该键不存在于多数内核，重新渲染后不得残留。
        if grep -Fq 'kernel.zswap.enabled' "$SYSCTL_CONFIG" 2>/dev/null; then
            return 1
        fi

        zswap_config_matches || return 1

        zswap_state=$(get_zswap_state)
        case "$zswap_state" in
            disabled | unavailable) ;;
            *) return 1 ;;
        esac
    fi

    return 0
}

# 尺寸表达式以 MiB 求值：ram 表示 MemTotal 的 MiB 数，只接受安全字符集。
zram_size_expression_mib() {
    local expression="$1"
    local mem_mb="$2"
    local program

    case "$expression" in
        "" | *[!0-9ramin\ \(\)*/.,+-]*) return 1 ;;
    esac
    program="${expression//min(/minimum(}"

    awk -v ram="$mem_mb" "
        function minimum(a, b) { return a < b ? a : b }
        BEGIN { printf \"%.3f\n\", ($program) }
    " 2>/dev/null
}

# 目标容量换算成字节，供运行态比较。
zram_target_bytes() {
    local expression="$1"
    local mem_mb
    local mib

    mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024); exit}' /proc/meminfo) || return 1
    if [[ ! "$mem_mb" =~ ^[0-9]+$ ]] || (( mem_mb <= 0 )); then
        return 1
    fi
    mib=$(zram_size_expression_mib "$expression" "$mem_mb") || return 1
    [[ -n "$mib" ]] || return 1
    awk -v mib="$mib" 'BEGIN { printf "%.0f\n", mib * 1024 * 1024 }'
}

# 只回答“设备是否需要重新激活”；判据全部来自运行态（disksize/算法/priority），不看配置文件文本。
zram_device_config_matches() {
    local target_size="$1"
    local expected_bytes
    local actual_bytes
    local diff
    local current_algorithm
    local running_priority

    is_zram_active || return 1

    expected_bytes=$(zram_target_bytes "$target_size") || return 1
    actual_bytes=$(get_zram_runtime_bytes) || return 1

    # 生成器以 MiB 求值，允许 1 MiB 的取整差。
    if (( actual_bytes > expected_bytes )); then
        diff=$(( actual_bytes - expected_bytes ))
    else
        diff=$(( expected_bytes - actual_bytes ))
    fi
    (( diff <= 1048576 )) || return 1

    current_algorithm=$(get_zram_active_algorithm) || return 1
    [[ "$current_algorithm" == "zstd" ]] || return 1

    running_priority=$(get_zram_priority) || return 1
    [[ "$running_priority" == "100" ]] || return 1

    return 0
}

zram_kernel_module_available() {
    [[ -d "$SYSFS_ROOT/module/zram" ]] || modprobe zram >/dev/null 2>&1
}

ensure_zram_kernel_module() {
    local os_id=""
    local kernel_version
    local extra_package
    local apt_status=0

    kernel_version=$(uname -r)
    if [[ -r "$OS_RELEASE_FILE" ]]; then
        # shellcheck disable=SC1090  # 测试模式可把该路径指向隔离根。
        . "$OS_RELEASE_FILE"
        os_id="${ID:-}"
    fi

    # 模块可用就直接返回：不再为“未来升级”安装任何元包。
    if zram_kernel_module_available; then
        return 0
    fi

    if [[ "$os_id" != "ubuntu" ]]; then
        log "当前内核 $kernel_version 不提供 Zram 模块，已跳过 Zram，且不会安装 systemd-zram-generator" "warn"
        return 1
    fi

    # 只补当前运行内核 ABI；不安装 GA/HWE 元包，避免与 cloud/HWE 内核轨道错配。
    extra_package="linux-modules-extra-${kernel_version}"
    if ! apt-cache show --no-all-versions "$extra_package" >/dev/null 2>&1; then
        log "当前软件源没有 $extra_package，无法为当前内核补齐 Zram 模块" "warn"
        return 1
    fi

    log "当前 Ubuntu 内核缺少 Zram 模块，仅安装当前 ABI 的模块包：$extra_package" "warn"
    NEEDRESTART_MODE=a DEBIAN_FRONTEND=noninteractive \
        apt-get install -y --no-install-recommends "$extra_package" || apt_status=$?
    depmod -a "$kernel_version" >/dev/null 2>&1 || true

    if ! zram_kernel_module_available; then
        log "安装 $extra_package 后当前内核仍不提供 Zram 模块" "error"
        return 1
    fi
    if (( apt_status != 0 )); then
        log "Zram 模块包已就绪，继续修复未完成的 dpkg 配置..." "warn"
        if ! DEBIAN_FRONTEND=noninteractive dpkg --configure -a; then
            log "dpkg 配置修复失败，请先修复软件包状态" "error"
            return 1
        fi
    fi
    log "Zram 内核模块已就绪" "info"
}

install_zram_generator() {
    ensure_zram_kernel_module || return 1

    if dpkg-query -W -f='${db:Status-Status}' systemd-zram-generator 2>/dev/null |
        grep -qx "installed"; then
        return 0
    fi

    log "安装 systemd-zram-generator..." "info"

    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y systemd-zram-generator; then
        log "systemd-zram-generator 安装失败" "error"
        return 1
    fi
}

start_zram() {
    if ! systemctl daemon-reload; then
        log "systemctl daemon-reload 失败，不启动 Zram 服务" "error"
        return 1
    fi

    # zram-generator 生成的 dev-zram0.swap 通过 Requires/After 拉起 setup unit；
    # 只启动 systemd-zram-setup@zram0.service 只会格式化设备，不会进入 swap。
    # 本模块的 drop-in 让 zswap 纠偏服务在 swap 激活前运行。
    if ! systemctl start dev-zram0.swap; then
        log "dev-zram0.swap 启动失败" "error"
        return 1
    fi

    sleep 2

    if ! is_zram_active; then
        log "Zram 交换区未正常激活" "error"
        return 1
    fi
}

write_pending_marker() {
    local content="$1"
    local pending_file="$2"

    # 既有标记代表更早一轮尚待生效的状态，不能被本轮结果覆盖。
    if [[ -e "$pending_file" ]]; then
        log "保留既有待重建标记，不改写本轮结果：$pending_file" "warn"
        return 0
    fi

    if ! printf '%s\n' "$content" > "$pending_file"; then
        log "无法记录待重建状态：$pending_file" "error"
        return 1
    fi
    PENDING_WRITTEN_ROUND=1
}

clear_pending_marker() {
    local pending_file="$1"

    [[ -e "$pending_file" ]] || return 0
    if ! rm -f "$pending_file"; then
        log "无法清除待重建标记：$pending_file" "warn"
        return 1
    fi
}

# 0=已恢复，1=部分失败；不 swapoff，也不停仍有交换页的设备。
rollback_zram_round() {
    local swap_policy="$1"
    local target
    local status
    local rollback_failed=false
    local restored=false

    status=0
    restore_managed_file "$ZRAM_CONFIG" previous || status=$?
    (( status == 0 )) && restored=true
    (( status == 0 || status == 2 )) || rollback_failed=true

    if [[ "$swap_policy" == "pure" ]]; then
        if [[ "${SYSCTL_TOUCHED_ROUND:-0}" == "1" ]]; then
            status=0
            restore_managed_file "$SYSCTL_CONFIG" previous || status=$?
            (( status == 0 )) && restored=true
            (( status == 0 || status == 2 )) || rollback_failed=true
        fi

        if [[ "${ZSWAP_TOUCHED_ROUND:-0}" == "1" ]]; then
            # 先停纠偏 unit，避免文件恢复后它仍把 zswap 关回去。
            systemctl stop linux-setup-disable-zswap.service >/dev/null 2>&1 || true
            for target in "$ZSWAP_SERVICE_CONFIG" "$ZRAM_SWAP_DROPIN" "$SWAP_TARGET_DROPIN"; do
                status=0
                restore_managed_file "$target" previous || status=$?
                (( status == 0 )) && restored=true
                (( status == 0 || status == 2 )) || rollback_failed=true
            done

            if ! restore_zswap_state previous; then
                log "Zram 回滚未能恢复 zswap 运行值" "error"
                rollback_failed=true
            fi
        fi

        if [[ "${VM_APPLIED_ROUND:-0}" == "1" ]] &&
            ! restore_sysctl_values "$STATE_DIR/zram.previous-runtime"; then
            log "Zram 回滚未能恢复 vm.swappiness/page-cluster 运行值" "error"
            rollback_failed=true
        fi
    fi

    if [[ "$restored" == "true" ]] && ! systemctl daemon-reload; then
        log "Zram 回滚后 daemon-reload 失败" "error"
        rollback_failed=true
    fi

    # 只删除本轮新写的标记；更早的待生效状态保持原样。
    if [[ "${PENDING_WRITTEN_ROUND:-0}" == "1" ]]; then
        rm -f "$STATE_DIR/zram-reconfigure.pending" || rollback_failed=true
    fi

    # 只处理本轮停掉的原有交换区，此时文件已恢复为旧配置。
    if [[ "${ZRAM_STOPPED_ROUND:-0}" == "1" ]]; then
        if is_zram_active; then
            local used
            used=$(get_zram_used_bytes || true)
            if [[ ! "$used" =~ ^[0-9]+$ ]] || (( used > 0 )); then
                log "回滚后 Zram 已有交换页或无法确认，未自动停用新设备；旧配置已恢复，请安全重启后生效" "error"
                rollback_failed=true
            elif ! systemctl stop dev-zram0.swap; then
                log "回滚时停止新配置的 Zram 交换区失败" "error"
                rollback_failed=true
            fi
        fi
        if [[ "$rollback_failed" != "true" ]] && ! systemctl start dev-zram0.swap; then
            log "回滚后未能重新启动原有 Zram 交换区，请人工检查 swap 状态" "error"
            rollback_failed=true
        fi
    fi

    if [[ "$rollback_failed" == "true" ]]; then
        log "Zram 回滚部分失败；备份与运行快照已保留" "error"
        return 1
    fi
    return 0
}

# 0=完成，4=在改动受管状态前中止（调用方不回滚）。
setup_zram_apply() {
    local swap_policy="$1"
    local mem_mb
    local config
    local zram_size
    local swappiness
    local used_bytes
    local current_size
    local actual_size
    local active=false
    local device_matches=false
    local used_known=true
    local keys_file
    local pending_file="$STATE_DIR/zram-reconfigure.pending"

    mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    if [[ ! "$mem_mb" =~ ^[0-9]+$ ]] || (( mem_mb <= 0 )); then
        log "无法获取系统内存大小，跳过 Zram 配置" "error"
        return 4
    fi

    config=$(get_optimal_zram_config)
    # 表达式自身含逗号（min(ram, 8192)），必须从最后一个逗号切分。
    zram_size="${config%,*}"
    swappiness="${config##*,}"
    if [[ ! "$swappiness" =~ ^[0-9]+$ ]]; then
        log "无法解析 Zram swappiness：$config" "error"
        return 4
    fi

    echo "检测到内存: ${mem_mb}MB"
    echo "目标 Zram: ${zram_size}，swappiness=${swappiness}"

    if [[ "$swap_policy" == "mixed" ]]; then
        echo "检测到非 Zram 交换设备：保留宿主现有全局 swap 策略，本模块不写 VM sysctl、不管理 zswap"
    fi

    # 依赖先于受管配置：模块或生成器不可用时直接返回，不改配置与运行值。
    if ! install_zram_generator; then
        log "Zram 内核模块或 systemd-zram-generator 不可用" "error"
        show_swap_status
        return 4
    fi

    if [[ "$swap_policy" == "pure" ]]; then
        keys_file=$(mktemp) || return 4
        if ! printf 'vm.swappiness\nvm.page-cluster\n' > "$keys_file" ||
            ! capture_sysctl_values "$keys_file" "$STATE_DIR/zram.previous-runtime"; then
            log "无法保存 Zram sysctl 运行值" "error"
            rm -f "$keys_file"
            return 4
        fi
        rm -f "$keys_file"
        if [[ ! -f "$STATE_DIR/zram.initial-runtime" ]] &&
            ! install -m 0600 "$STATE_DIR/zram.previous-runtime" "$STATE_DIR/zram.initial-runtime"; then
            log "无法保存 Zram sysctl 初始运行值" "error"
            return 4
        fi
    fi

    # 是否重建只取决于设备运行态，必须在覆盖原配置之前判断。
    if zram_device_config_matches "$zram_size"; then
        device_matches=true
    fi

    if ! write_zram_generator_config "$zram_size"; then
        log "Zram 配置写入失败，本次不重建设备" "error"
        show_swap_status
        return 1
    fi
    if [[ "$swap_policy" == "pure" ]]; then
        SYSCTL_TOUCHED_ROUND=1
        if ! write_zram_sysctl_config "$swappiness"; then
            log "Zram sysctl 配置写入失败，本次不重建设备" "error"
            show_swap_status
            return 1
        fi
    fi

    if [[ "$swap_policy" == "pure" ]] && ! setup_zswap; then
        log "zswap 未能确认关闭，停止本轮 Zram 变更" "error"
        return 1
    fi

    if [[ "$device_matches" == "true" ]]; then
        current_size=$(get_zram_size)
        if ! zram_config_matches "$zram_size" "$swappiness" "$swap_policy"; then
            log "Zram 设备运行态已匹配，但受管持久配置未完全匹配" "error"
            show_swap_status
            return 1
        fi
        # VM 运行值在设备激活且配置复核通过后才应用。
        if [[ "$swap_policy" == "pure" ]]; then
            VM_APPLIED_ROUND=1
            if ! apply_zram_sysctl; then
                log "Zram sysctl 未能立即生效" "error"
                show_swap_status
                return 1
            fi
        fi
        if [[ "$swap_policy" == "pure" ]]; then
            echo "Zram: ${current_size:-已启用}（配置已生效）"
        else
            echo "Zram: ${current_size:-已启用}（配置已生效，沿用宿主 swap 策略）"
        fi
        if ! clear_pending_marker "$pending_file"; then
            return 1
        fi
        show_swap_status
        return 0
    fi

    used_bytes=0
    if is_zram_active; then
        active=true
        used_bytes=$(get_zram_used_bytes || true)
        if [[ ! "$used_bytes" =~ ^[0-9]+$ ]]; then
            used_known=false
        fi
    fi

    if [[ "$active" == "true" && "$used_known" == "false" ]]; then
        log "无法确认 Zram 已用交换页，按不安全处理：本次不重建设备" "error"
        if ! write_pending_marker "used-unknown" "$pending_file"; then
            return 1
        fi
        if [[ "$swap_policy" == "pure" ]]; then
            VM_APPLIED_ROUND=1
            if ! apply_zram_sysctl; then
                log "Zram sysctl 未能立即生效" "error"
                show_swap_status
                return 1
            fi
        fi
        show_swap_status
        # 保留本轮写入的待生效配置，不触发回滚；状态按降级上报。
        return 3
    fi

    # Zram 已有交换页时不强制 swapoff，避免低内存机器触发 OOM。
    if [[ "$active" == "true" ]] && (( used_bytes > 0 )); then
        log "当前 Zram 已使用 ${used_bytes} 字节 Swap；新配置将在下次重启后生效" "warn"
        if ! write_pending_marker "used-bytes=${used_bytes}" "$pending_file"; then
            return 1
        fi
        if [[ "$swap_policy" == "pure" ]]; then
            VM_APPLIED_ROUND=1
            if ! apply_zram_sysctl; then
                log "Zram sysctl 未能立即生效" "error"
                show_swap_status
                return 1
            fi
        fi
        show_swap_status
        return 0
    fi

    if [[ "$active" == "true" ]]; then
        log "停止未使用的现有 Zram 交换区以应用新配置..." "info"
        # 先停 swap（swapoff），再停 setup unit 触发 --reset-device。
        if ! systemctl stop dev-zram0.swap; then
            log "停止 dev-zram0.swap 失败，不再继续重建" "error"
            show_swap_status
            return 1
        fi
        ZRAM_STOPPED_ROUND=1
        if ! systemctl stop systemd-zram-setup@zram0.service; then
            log "停止 systemd-zram-setup@zram0.service 失败，不再继续重建" "error"
            show_swap_status
            return 1
        fi
    fi

    if ! start_zram; then
        log "Zram 服务未能按新配置启动" "error"
        show_swap_status
        return 1
    fi

    # 重建后必须验证运行态真的落到目标值，否则保留待重建标记并报失败。
    if ! zram_device_config_matches "$zram_size"; then
        log "Zram 重建后运行容量/算法/priority 与目标不符" "error"
        if ! write_pending_marker "runtime-mismatch" "$pending_file"; then
            return 1
        fi
        show_swap_status
        return 1
    fi
    if ! zram_config_matches "$zram_size" "$swappiness" "$swap_policy"; then
        log "Zram 重建后受管配置与运行态不一致" "error"
        if ! write_pending_marker "runtime-config-mismatch" "$pending_file"; then
            return 1
        fi
        show_swap_status
        return 1
    fi
    if [[ "$swap_policy" == "pure" ]]; then
        VM_APPLIED_ROUND=1
        if ! apply_zram_sysctl; then
            log "Zram sysctl 未能立即生效" "error"
            show_swap_status
            return 1
        fi
    fi
    if ! clear_pending_marker "$pending_file"; then
        return 1
    fi
    actual_size=$(get_zram_size)
    if [[ "$swap_policy" == "pure" ]]; then
        echo "Zram: ${actual_size:-已启用}（zstd，swappiness=${swappiness}）"
    else
        echo "Zram: ${actual_size:-已启用}（zstd，沿用宿主 swap 策略）"
    fi
    show_swap_status
    return 0
}

setup_zram() {
    local status=0
    local swap_policy="pure"
    local migrate_to_pure=false
    local retract_legacy=false

    ZSWAP_TOUCHED_ROUND=0
    SYSCTL_TOUCHED_ROUND=0
    VM_APPLIED_ROUND=0
    PENDING_WRITTEN_ROUND=0
    ZRAM_STOPPED_ROUND=0
    if non_zram_swap_present; then
        swap_policy="mixed"
        show_swap_status
        awk '
            /^[[:space:]]*(#|$)/ { next }
            NF >= 4 && $3 == "swap" && $1 !~ /^\/dev\/zram/ { print "  fstab swap: " $1 " " $4 }
        ' "$FSTAB" 2>/dev/null || true
        if [[ -e "$FSTAB_MIGRATION_PENDING" ]]; then
            log "本次启动已完成 fstab 迁移；运行中的磁盘 swap 仍在使用，重启后才成为纯 Zram；跳过旧策略撤回" "warn"
        elif ! zram_interactive; then
            if zram_legacy_policy_present; then
                log "无人值守：保留磁盘 swap 与宿主 swap 策略，不迁移；旧版 zswap 纠偏文件/VM sysctl 继承原状态，不修改" "warn"
            else
                log "无人值守：保留磁盘 swap 与宿主 swap 策略，不迁移" "warn"
            fi
        elif fstab_auto_disk_swap_present && confirm_switch_to_pure_zram; then
            migrate_to_pure=true
        elif zram_legacy_policy_present && confirm_retract_legacy_policy; then
            retract_legacy=true
        elif ! fstab_auto_disk_swap_present; then
            log "fstab 没有可迁移的自动启用条目；当前仍有磁盘 swap（可能由 native .swap、卷或云管理器管理）；保持混合，不改这些来源" "warn"
        fi
    fi

    setup_zram_apply "$swap_policy" || status=$?
    if (( status == 0 )) && [[ "$migrate_to_pure" == "true" ]]; then
        local boot_config
        boot_config=$(get_optimal_zram_config)
        if ! prepare_pure_zram_boot_config "${boot_config##*,}"; then
            if rollback_pure_zram_boot_config; then
                log "已恢复本轮开始前的受管开机配置" "warn"
            else
                log "本轮准备的纯 Zram 开机配置回滚不完整，请检查受管文件与备份" "error"
            fi
            return 1
        fi
        if ! migrate_fstab_swap_to_noauto; then
            log "fstab 未完成迁移" "error"
            if rollback_pure_zram_boot_config; then
                log "已恢复本轮开始前的受管开机配置" "warn"
            else
                log "本轮准备的纯 Zram 开机配置回滚不完整，请检查受管文件与备份" "error"
            fi
            return 1
        fi
        echo "已准备纯 Zram 开机配置；当前磁盘 swap 与 VM 运行值未改动，重启后生效"
        return 0
    fi
    if [[ "$retract_legacy" == "true" ]]; then
        if (( status != 0 )); then
            log "Zram 配置未成功，跳过撤回旧 Zram 策略" "warn"
        else
            retract_legacy_zram_policy || return 1
        fi
    fi
    (( status == 0 )) && return 0
    if (( status == 3 )); then
        log "无法确认 Zram 已用交换页；保留待生效配置并等待安全重启" "warn"
        return 1
    fi
    if (( status == 4 )); then
        return 1
    fi

    log "Zram 配置失败，恢复本轮开始前的受管配置与运行值（不 swapoff）" "warn"
    rollback_zram_round "$swap_policy" ||
        log "Zram 回滚未完全成功，请检查备份与运行状态" "error"
    return 1
}

# === 通用系统调优 ===
setup_system_tuning() {
    local temp_file

    temp_file=$(mktemp) || return 1
    if ! cat > "$temp_file" <<'EOF'
# 由 system-optimize.sh 自动生成。
# Headless VPS 在 Kernel Panic 后等待 30 秒自动重启。
kernel.panic = 30
EOF
    then
        log "生成系统 sysctl 配置失败" "error"
        rm -f "$temp_file"
        return 1
    fi

    # 读取当前运行值作为本轮回滚依据；旧快照里的 fs.file-max 仍可被 restore 使用。
    if ! capture_sysctl_values "$temp_file" "$STATE_DIR/system-tuning.previous-runtime"; then
        log "无法保存系统 sysctl 运行值" "error"
        rm -f "$temp_file"
        return 1
    fi
    if [[ ! -f "$STATE_DIR/system-tuning.initial-runtime" ]]; then
        if ! install -m 0600 "$STATE_DIR/system-tuning.previous-runtime" \
            "$STATE_DIR/system-tuning.initial-runtime"; then
            log "无法保存系统 sysctl 初始运行值" "error"
            rm -f "$temp_file"
            return 1
        fi
    fi

    if ! install -D -m 0644 "$temp_file" "$SYSTEM_TUNING_CONFIG"; then
        log "写入系统 sysctl 配置失败：$SYSTEM_TUNING_CONFIG" "error"
        rm -f "$temp_file"
        return 1
    fi
    rm -f "$temp_file"

    if ! sysctl -p "$SYSTEM_TUNING_CONFIG" >/dev/null; then
        restore_managed_file "$SYSTEM_TUNING_CONFIG" previous || true
        restore_sysctl_values "$STATE_DIR/system-tuning.previous-runtime"
        return 1
    fi
}

setup_journald_limits() {
    local temp_file

    temp_file=$(mktemp) || return 1
    if ! cat > "$temp_file" <<'EOF'
# 由 system-optimize.sh 自动生成。
[Journal]
SystemMaxUse=256M
SystemKeepFree=512M
RuntimeMaxUse=64M
EOF
    then
        rm -f -- "$temp_file"
        log "生成 journald 配置失败" "error"
        return 1
    fi

    if [[ -f "$JOURNALD_DROPIN" ]] && cmp -s "$temp_file" "$JOURNALD_DROPIN"; then
        rm -f "$temp_file"
        return 0
    fi

    if ! install -D -m 0644 "$temp_file" "$JOURNALD_DROPIN"; then
        rm -f -- "$temp_file"
        log "写入 journald 配置失败：$JOURNALD_DROPIN" "error"
        return 1
    fi
    rm -f "$temp_file"

    # journald 没有稳定的独立配置校验命令；cat-config 至少确认 drop-in 可被发现。
    if command -v systemd-analyze >/dev/null 2>&1; then
        systemd-analyze cat-config systemd/journald.conf >/dev/null
    fi

    if ! systemctl restart systemd-journald ||
        ! systemctl is-active --quiet systemd-journald; then
        restore_managed_file "$JOURNALD_DROPIN" previous || true
        systemctl restart systemd-journald >/dev/null 2>&1 || true
        return 1
    fi
}

thp_mode_supported() {
    local path="$1"
    local mode="$2"

    awk -v mode="$mode" '{
        for (i = 1; i <= NF; i++) {
            token = $i
            gsub(/[\[\]]/, "", token)
            if (token == mode) { found = 1 }
        }
    } END { exit !found }' "$path"
}

get_active_thp_mode() {
    local path="$1"
    awk '{
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^\[.*\]$/) {
                mode = $i
                gsub(/[\[\]]/, "", mode)
                print mode
                exit
            }
        }
    }' "$path"
}

setup_thp_policy() {
    local enabled_path="$SYSFS_ROOT/kernel/mm/transparent_hugepage/enabled"
    local defrag_path="$SYSFS_ROOT/kernel/mm/transparent_hugepage/defrag"
    local enabled_mode
    local defrag_mode
    local enabled_target
    local defrag_target
    local temp_file

    [[ -e "$enabled_path" ]] || return 0

    enabled_mode=$(get_active_thp_mode "$enabled_path")
    case "$enabled_mode" in always|madvise|never) ;; *) return 1 ;; esac
    enabled_target="$enabled_mode"
    [[ "$enabled_mode" == "always" ]] && enabled_target="madvise"

    defrag_mode=""
    defrag_target=""
    if [[ -e "$defrag_path" ]]; then
        defrag_mode=$(get_active_thp_mode "$defrag_path")
        case "$defrag_mode" in always|defer|defer+madvise|madvise|never) ;; *) return 1 ;; esac
        defrag_target="$defrag_mode"
        case "$defrag_mode" in
            always) defrag_target="defer+madvise" ;;
        esac
        if [[ "$defrag_target" != "$defrag_mode" ]] &&
            ! thp_mode_supported "$defrag_path" "$defrag_target"; then
            log "内核不支持 THP defrag 模式 $defrag_target，跳过写入" "warn"
            return 1
        fi
    fi

    if ! printf '%s\n' "$enabled_mode" > "$STATE_DIR/thp-enabled.previous-runtime"; then
        log "无法写入 THP enabled 运行快照" "error"
        return 1
    fi
    if ! printf '%s\n' "$defrag_mode" > "$STATE_DIR/thp-defrag.previous-runtime"; then
        log "无法写入 THP defrag 运行快照" "error"
        return 1
    fi
    if ! chmod 600 "$STATE_DIR/thp-enabled.previous-runtime" \
        "$STATE_DIR/thp-defrag.previous-runtime"; then
        log "无法设置 THP 运行快照权限" "error"
        return 1
    fi
    if [[ ! -f "$STATE_DIR/thp-enabled.initial-runtime" ]]; then
        if ! cp -a "$STATE_DIR/thp-enabled.previous-runtime" \
            "$STATE_DIR/thp-enabled.initial-runtime" ||
            ! cp -a "$STATE_DIR/thp-defrag.previous-runtime" \
                "$STATE_DIR/thp-defrag.initial-runtime"; then
            log "无法保存 THP 初始运行快照" "error"
            return 1
        fi
    fi

    if ! install -d -m 0755 "$(dirname "$THP_CONFIG")"; then
        log "无法创建 THP 配置目录：$(dirname "$THP_CONFIG")" "error"
        return 1
    fi
    temp_file=$(mktemp) || return 1
    if ! {
        echo "# 由 system-optimize.sh 自动生成。"
        printf 'w- %s - - - - %s\n' "$enabled_path" "$enabled_target"
        if [[ -n "$defrag_target" ]]; then
            printf 'w- %s - - - - %s\n' "$defrag_path" "$defrag_target"
        fi
    } > "$temp_file"; then
        log "无法生成 THP 持久配置" "error"
        rm -f "$temp_file" || true
        return 1
    fi
    if ! install -m 0644 "$temp_file" "$THP_CONFIG"; then
        log "无法写入 THP 持久配置：$THP_CONFIG" "error"
        rm -f "$temp_file" || true
        return 1
    fi
    rm -f "$temp_file" || true

    if ! printf '%s\n' "$enabled_target" > "$enabled_path"; then
        restore_managed_file "$THP_CONFIG" previous || true
        return 1
    fi
    if [[ -n "$defrag_target" ]] &&
        ! printf '%s\n' "$defrag_target" > "$defrag_path"; then
        printf '%s\n' "$enabled_mode" > "$enabled_path" 2>/dev/null || true
        restore_managed_file "$THP_CONFIG" previous || true
        return 1
    fi
}

restore_system_configs() {
    local scope="${1:-previous}"
    local target
    local restored=false
    local runtime_scope="$scope"
    local failed=false
    local unknown=false
    local status
    local thp_value
    local stop_ok=true
    local unit_state=""
    local query_status=0

    case "$scope" in previous | initial) ;;
        *)
            log "恢复范围必须是 previous 或 initial" "error"
            return 1
            ;;
    esac

    # 先停纠偏 unit，避免它在文件恢复后仍按旧配置干预 zswap 运行值。
    # systemctl cat 失败不等于 unit 不存在，改用 LoadState 区分。
    query_status=0
    unit_state=$(systemctl show -p LoadState --value linux-setup-disable-zswap.service 2>/dev/null) || query_status=$?
    if (( query_status != 0 )) || [[ -z "$unit_state" ]]; then
        log "无法确认 linux-setup-disable-zswap.service 状态，跳过停止与 zswap 运行值恢复" "error"
        failed=true
        stop_ok=false
    elif [[ "$unit_state" != "not-found" ]]; then
        if ! systemctl stop linux-setup-disable-zswap.service; then
            log "停止 linux-setup-disable-zswap.service 失败" "error"
            failed=true
            stop_ok=false
        fi
    fi

    # 八个受管文件各自独立恢复，单个失败不阻断其余文件。
    for target in \
        "$ZRAM_CONFIG" \
        "$SYSCTL_CONFIG" \
        "$SYSTEM_TUNING_CONFIG" \
        "$JOURNALD_DROPIN" \
        "$THP_CONFIG" \
        "$ZSWAP_SERVICE_CONFIG" \
        "$ZRAM_SWAP_DROPIN" \
        "$SWAP_TARGET_DROPIN"; do
        status=0
        restore_managed_file "$target" "$scope" || status=$?
        case "$status" in
            0) restored=true ;;
            2) unknown=true ;;
            *) failed=true ;;
        esac
    done

    if [[ "$restored" != "true" ]]; then
        log "没有可恢复的可信配置" "error"
        return 1
    fi

    if ! systemctl daemon-reload; then
        log "恢复后 systemctl daemon-reload 失败" "warn"
        failed=true
    fi

    if [[ "$stop_ok" == "true" ]]; then
        status=0
        restore_zswap_state "$runtime_scope" || status=$?
        case "$status" in
            0) ;;
            2) unknown=true ;;
            *) failed=true ;;
        esac
    else
        log "未能确认纠偏 unit 已停止，跳过 zswap 运行值恢复" "warn"
    fi

    if [[ -f "$SYSCTL_CONFIG" ]]; then
        sysctl -p "$SYSCTL_CONFIG" >/dev/null || log "Zram sysctl 恢复后部分参数应用失败" "warn"
    fi
    if ! zram_sysctl_snapshot_complete "$STATE_DIR/zram.${runtime_scope}-runtime"; then
        log "Zram sysctl 运行快照缺失或不完整，未按完整恢复处理" "warn"
        unknown=true
    else
        status=0
        restore_sysctl_values "$STATE_DIR/zram.${runtime_scope}-runtime" || status=$?
        case "$status" in
            0) ;;
            2) unknown=true ;;
            *) failed=true ;;
        esac
    fi
    if [[ -f "$SYSTEM_TUNING_CONFIG" ]]; then
        sysctl -p "$SYSTEM_TUNING_CONFIG" >/dev/null || log "系统 sysctl 恢复后部分参数应用失败" "warn"
    fi
    status=0
    restore_sysctl_values "$STATE_DIR/system-tuning.${runtime_scope}-runtime" || status=$?
    case "$status" in
        0) ;;
        2)
            log "缺少系统 sysctl 运行快照，跳过" "warn"
            unknown=true
            ;;
        *) failed=true ;;
    esac

    if [[ -e "$SYSFS_ROOT/kernel/mm/transparent_hugepage/enabled" &&
        -f "$STATE_DIR/thp-enabled.${runtime_scope}-runtime" ]]; then
        thp_value=$(cat "$STATE_DIR/thp-enabled.${runtime_scope}-runtime" 2>/dev/null || true)
        if [[ -n "$thp_value" ]] &&
            ! printf '%s\n' "$thp_value" > "$SYSFS_ROOT/kernel/mm/transparent_hugepage/enabled"; then
            log "THP enabled 运行值恢复失败" "warn"
            failed=true
        fi
    fi
    if [[ -e "$SYSFS_ROOT/kernel/mm/transparent_hugepage/defrag" &&
        -f "$STATE_DIR/thp-defrag.${runtime_scope}-runtime" ]]; then
        thp_value=$(cat "$STATE_DIR/thp-defrag.${runtime_scope}-runtime" 2>/dev/null || true)
        if [[ -n "$thp_value" ]] &&
            ! printf '%s\n' "$thp_value" > "$SYSFS_ROOT/kernel/mm/transparent_hugepage/defrag"; then
            log "THP defrag 运行值恢复失败" "warn"
            failed=true
        fi
    fi

    if ! systemctl restart systemd-journald; then
        log "journald 重启失败" "warn"
        failed=true
    fi

    if [[ "$failed" == "true" ]]; then
        log "系统配置恢复部分失败；备份与运行快照已保留，未清除" "error"
        return 2
    fi
    if [[ "$unknown" == "true" ]]; then
        log "部分配置缺少可信的 $scope 状态，已跳过" "warn"
        return 2
    fi

    log "系统配置已恢复到 $scope 状态；linux-setup-disable-zswap.service 未自动启动；Zram 设备大小将在下次安全重启后完全按恢复配置生效" "success"
}

# === 时区配置 ===
setup_timezone() {
    local current_tz
    local choice
    local target_tz
    local -A tz_map=(
        [1]="$DEFAULT_TIMEZONE"
        [2]="UTC"
        [3]="Asia/Tokyo"
        [4]="Europe/London"
        [5]="America/New_York"
    )

    current_tz=$(timedatectl show --property=Timezone --value 2>/dev/null || true)
    current_tz="${current_tz:-未知}"

    read -r -p \
        "时区设置 [1=上海 2=UTC 3=东京 4=伦敦 5=纽约 6=自定义 7=保持当前]（默认 1）: " \
        choice </dev/tty
    choice="${choice:-1}"

    case "$choice" in
        [1-5])
            target_tz="${tz_map[$choice]}"
            ;;
        6)
            read -r -p \
                "输入时区（如 Asia/Shanghai，默认 ${DEFAULT_TIMEZONE}）: " \
                target_tz </dev/tty
            target_tz="${target_tz:-$DEFAULT_TIMEZONE}"

            if ! timedatectl list-timezones | grep -Fxq "$target_tz"; then
                log "无效时区，使用默认时区：${DEFAULT_TIMEZONE}" "warn"
                target_tz="$DEFAULT_TIMEZONE"
            fi
            ;;
        7)
            echo "时区: ${current_tz}（保持不变）"
            return 0
            ;;
        *)
            log "无效选择，使用默认时区：${DEFAULT_TIMEZONE}" "warn"
            target_tz="$DEFAULT_TIMEZONE"
            ;;
    esac

    if [[ "$current_tz" != "$target_tz" ]]; then
        if ! timedatectl set-timezone "$target_tz"; then
            log "设置时区失败" "error"
            return 1
        fi
    fi

    echo "时区: $target_tz"
}

# === Chrony 时间同步 ===
disable_timesyncd() {
    systemctl disable --now systemd-timesyncd >/dev/null 2>&1 || true
}

# 以 chronyd 自报的 Leap status 判定同步状态；查询失败不冒充未同步。
report_chrony_sync() {
    local tracking
    local leap_status

    if ! tracking=$(LC_ALL=C chronyc tracking 2>&1); then
        log "无法查询 Chrony 同步状态" "error"
        return 1
    fi
    leap_status=$(awk -F: '/^Leap status/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}' <<< "$tracking")
    case "$leap_status" in
        Normal | "Insert second" | "Delete second")
            echo "时间同步: Chrony（已同步）"
            ;;
        "Not synchronised")
            echo "时间同步: Chrony（运行中，等待同步）"
            ;;
        *)
            log "Chrony 同步状态无法识别：${leap_status:-空}" "error"
            return 1
            ;;
    esac
}

setup_chrony() {
    if systemctl is-active --quiet chrony; then
        disable_timesyncd
        report_chrony_sync
        return
    fi

    if ! command -v chronyd >/dev/null 2>&1; then
        log "安装 Chrony..." "info"

        if ! apt-get install -y chrony; then
            log "Chrony 安装失败，保留 systemd-timesyncd 状态不变" "error"
            return 1
        fi
    fi

    if ! systemctl enable --now chrony; then
        log "Chrony 启动失败，保留 systemd-timesyncd 状态不变" "error"
        return 1
    fi

    if ! systemctl is-active --quiet chrony; then
        log "Chrony 未处于运行状态" "error"
        return 1
    fi

    disable_timesyncd
    report_chrony_sync
}

# === 主流程 ===
main() {
    local action="${1:-install}"
    local restore_scope="${2:-previous}"

    if (( EUID != 0 )); then
        log "需要 root 权限运行" "error"
        exit 1
    fi

    # 只恢复 fstab 开机条目，不依赖整机优化所需的 apt/swapon/systemctl。
    if [[ "$action" == "restore-swap" ]]; then
        if (( $# != 2 )); then
            log "用法：sudo bash ./system-optimize.sh restore-swap <备份名或路径>" "error"
            exit 1
        fi
        restore_fstab_swap_backup "$2" || exit 1
        return
    fi

    local command_name
    for command_name in apt-cache apt-get awk depmod dpkg dpkg-query fuser modprobe \
        swapon systemctl timedatectl uname cp install dirname sysctl cmp; do
        if ! command -v "$command_name" >/dev/null 2>&1; then
            log "缺少必要命令: $command_name" "error"
            exit 1
        fi
    done

    export SYSTEMD_PAGER=""
    export PAGER=""

    if [[ "$action" == "restore" ]]; then
        if (( $# > 2 )); then
            log "用法：system-optimize.sh restore [initial]" "error"
            exit 1
        fi
        case "$restore_scope" in previous|initial) ;; *)
            log "恢复范围必须是 previous 或 initial" "error"
            exit 1
        esac
        restore_system_configs "$restore_scope"
        return
    fi
    if [[ "$action" != "install" ]]; then
        log "未知命令：$action" "error"
        exit 1
    fi

    wait_for_apt || exit 1
    install -d -m 0700 "$STATE_DIR"
    backup_system_configs || {
        log "系统配置备份失败，拒绝继续修改" "error"
        exit 1
    }

    log "🔧 智能系统优化配置..." "info"

    local degraded=false

    echo
    setup_zram || { log "Zram 配置失败，继续执行后续项目" "warn"; degraded=true; }

    echo
    setup_system_tuning || { log "系统 sysctl 调优失败" "warn"; degraded=true; }
    setup_journald_limits || { log "journald 限额配置失败" "warn"; degraded=true; }
    setup_thp_policy || { log "THP 策略配置失败" "warn"; degraded=true; }

    echo
    setup_timezone || { log "时区配置失败，继续执行后续项目" "warn"; degraded=true; }

    echo
    setup_chrony || { log "Chrony 时间同步配置失败" "warn"; degraded=true; }

    echo
    if [[ "$degraded" == "true" ]]; then
        log "系统优化部分完成" "warn"
        return 2
    fi

    log "✅ 系统优化完成" "info"

    if [[ "${DEBUG:-}" == "1" ]]; then
        echo
        log "=== 当前系统状态 ===" "debug"
        free -h
        swapon --show 2>/dev/null || true
        echo "swappiness: $(cat /proc/sys/vm/swappiness 2>/dev/null || echo "unknown")"
        timedatectl status 2>/dev/null || true
        chronyc tracking 2>/dev/null || true
    fi
}

# 被 source 时只加载常量与函数，不注册 ERR trap、不执行 main。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${LINUX_SETUP_TEST_MODE:-}" == "1" ]]; then
        log "测试模式禁止执行生产主流程：$0" "error"
        exit 1
    fi

    trap 'exit_code=$?; (( exit_code == 2 )) || log "系统优化脚本在第 $LINENO 行执行失败" "error"' ERR

    main "$@"
fi
