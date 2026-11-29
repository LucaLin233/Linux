#!/usr/bin/env bash
# linux-setup:name=自动更新系统与内核
# linux-setup:order=80
# linux-setup:depends=
# linux-setup:enabled=true
# 自动更新系统配置模块
# 功能：每周安全更新系统与内核，必要时自动重启

set -euo pipefail

# === 常量定义 ===
readonly UPDATE_SCRIPT="/root/auto-update.sh"
readonly UPDATE_LOG="/var/log/auto-update.log"
readonly UPDATE_LOCK="/var/lock/auto-update.lock"
readonly UPDATE_LOGROTATE="/etc/logrotate.d/auto-update"

readonly DEFAULT_CRON="0 2 * * 0"
readonly CRON_COMMENT="# Auto-update managed by linux_setup"
readonly STATE_DIR="/var/lib/linux-setup/auto-update"

readonly APT_LOCK_TIMEOUT=1800
readonly APT_LOCK_INTERVAL=10
readonly REBOOT_DELAY=30

# === 日志函数 ===
log() {
    local msg="$1"
    local level="${2:-info}"
    local -A colors=(
        [info]="\033[0;36m"
        [warn]="\033[0;33m"
        [error]="\033[0;31m"
        [success]="\033[0;32m"
        [debug]="\033[0;35m"
    )

    if [[ "$level" == "debug" && "${DEBUG:-}" != "1" ]]; then
        return 0
    fi

    echo -e "${colors[$level]:-\033[0;32m}${msg}\033[0m"
}

debug_log() {
    log "DEBUG: $1" "debug"
}

require_root() {
    if (( EUID != 0 )); then
        log "需要 root 权限运行" "error"
        exit 1
    fi
}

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

backup_managed_cron_entries() {
    local snapshot
    install -d -m 0700 "$STATE_DIR"
    snapshot=$(crontab -l 2>/dev/null | grep -E "$(printf '%s|%s' "$CRON_COMMENT" "$UPDATE_SCRIPT")" || true)
    if [[ ! -e "$STATE_DIR/cron.initial" && ! -e "$STATE_DIR/cron.initial-absent" &&
        ! -e "$STATE_DIR/cron.initial-unknown" ]]; then
        if [[ -n "$snapshot" ]]; then
            install -m 0600 /dev/null "$STATE_DIR/cron.initial-unknown"
        else
            install -m 0600 /dev/null "$STATE_DIR/cron.initial-absent"
        fi
    fi
    rm -f "$STATE_DIR/cron.previous" "$STATE_DIR/cron.previous-absent"
    if [[ -n "$snapshot" ]]; then
        printf '%s
' "$snapshot" > "$STATE_DIR/cron.previous"
        chmod 600 "$STATE_DIR/cron.previous"
    else
        install -m 0600 /dev/null "$STATE_DIR/cron.previous-absent"
    fi
}

# === Cron 配置 ===
validate_cron_expression() {
    local expression="$1"

    [[ "$expression" =~ ^[0-9*/,-]+[[:space:]]+[0-9*/,-]+[[:space:]]+[0-9*/,-]+[[:space:]]+[0-9*/,-]+[[:space:]]+[0-9*/,-]+$ ]]
}

ensure_cron_installed() {
    if ! command -v crontab >/dev/null 2>&1; then
        log "安装 Cron 服务..." "info"

        if ! apt-get install -y cron; then
            log "Cron 服务安装失败" "error"
            return 1
        fi
    fi

    if ! systemctl enable --now cron >/dev/null 2>&1; then
        log "Cron 服务启动失败" "error"
        return 1
    fi

    if ! systemctl is-active --quiet cron; then
        log "Cron 服务未处于运行状态" "error"
        return 1
    fi

    echo "Cron 服务: 运行中"
}

get_cron_schedule() {
    local choice
    local custom_expression

    read -r -p "使用默认时间（每周日凌晨 2 点）？[Y/n]: " choice
    choice="${choice:-Y}"

    if [[ ! "$choice" =~ ^[Nn]$ ]]; then
        echo "$DEFAULT_CRON"
        return 0
    fi

    echo "自定义时间格式：分 时 日 月 周，例如：0 3 * * 1" >&2

    while true; do
        if ! read -r -p "请输入 Cron 表达式: " custom_expression; then
            log "未读取到 Cron 表达式" "error" >&2
            return 1
        fi

        if validate_cron_expression "$custom_expression"; then
            echo "$custom_expression"
            return 0
        fi

        # stdout is the function's result; diagnostics must not leak into crontab.
        log "Cron 表达式格式错误，请重新输入" "warn" >&2
    done
}

has_update_cron() {
    crontab -l 2>/dev/null |
        grep -Fq "$UPDATE_SCRIPT"
}

configure_cron_job() {
    local cron_expression="$1"
    local update_script="$2"
    local temp_cron
    local current_cron

    if ! temp_cron=$(mktemp); then
        log "无法创建 Cron 临时文件" "error"
        return 1
    fi

    current_cron=$(crontab -l 2>/dev/null || true)

    local retained_cron
    retained_cron=$(awk -v comment="$CRON_COMMENT" -v script="$update_script" '
        !index($0, comment) && !index($0, script) { print }
    ' <<< "$current_cron") || {
        rm -f -- "$temp_cron"
        return 1
    }
    if ! printf '%s\n' "$retained_cron" "$CRON_COMMENT" "$cron_expression $update_script" > "$temp_cron"; then
        rm -f -- "$temp_cron"
        log "无法生成自动更新 Cron 配置" "error"
        return 1
    fi

    if ! crontab "$temp_cron"; then
        rm -f "$temp_cron"
        log "自动更新任务配置失败" "error"
        return 1
    fi

    rm -f "$temp_cron"

    echo "自动更新任务: 已配置"
}

# === 日志轮转 ===
# 更新脚本每次写日志都重新打开文件追加，因此用 logrotate 默认的 rename+create 不会丢日志。
render_update_logrotate_rule() {
    cat <<EOF
$UPDATE_LOG {
    weekly
    maxsize 10M
    rotate 4
    compress
    missingok
    notifempty
    create 0600 root root
}
EOF
}

install_update_log_rotation() {
    local staged

    if ! command -v logrotate >/dev/null 2>&1; then
        log "安装 logrotate..." "info"
        if ! apt-get install -y logrotate; then
            log "logrotate 安装失败" "error"
            return 1
        fi
    fi

    staged=$(mktemp) || return 1
    if ! render_update_logrotate_rule > "$staged"; then
        rm -f -- "$staged"
        log "生成日志轮转规则失败" "error"
        return 1
    fi
    # 先在 /tmp 校验规则，损坏的规则不进入 /etc/logrotate.d。
    if ! logrotate -d "$staged" >/dev/null; then
        rm -f -- "$staged"
        log "日志轮转规则校验失败" "error"
        return 1
    fi

    # 备份放在 STATE_DIR：/etc/logrotate.d 中的副本会被 logrotate 当成重复配置。
    install -d -m 0700 "$STATE_DIR" || return 1
    if [[ ! -e "$STATE_DIR/logrotate.initial-backup" && ! -e "$STATE_DIR/logrotate.initial-absent" ]]; then
        if [[ -e "$UPDATE_LOGROTATE" ]]; then
            cp -a -- "$UPDATE_LOGROTATE" "$STATE_DIR/logrotate.initial-backup" || return 1
        else
            install -m 0600 /dev/null "$STATE_DIR/logrotate.initial-absent" || return 1
        fi
    fi
    rm -f -- "$STATE_DIR/logrotate.previous-backup" "$STATE_DIR/logrotate.previous-absent"
    if [[ -e "$UPDATE_LOGROTATE" ]]; then
        cp -a -- "$UPDATE_LOGROTATE" "$STATE_DIR/logrotate.previous-backup" || return 1
    else
        install -m 0600 /dev/null "$STATE_DIR/logrotate.previous-absent" || return 1
    fi

    if ! install -D -m 0644 "$staged" "$UPDATE_LOGROTATE"; then
        rm -f -- "$staged"
        log "写入日志轮转规则失败：$UPDATE_LOGROTATE" "error"
        return 1
    fi
    rm -f -- "$staged"
    echo "日志轮转: $UPDATE_LOG 每周或超过 10M 时轮转，保留 4 份"
}

# === 更新脚本生成 ===
create_update_script() {
    local target="$1"
    cat > "$target" <<EOF || return 1
#!/usr/bin/env bash
# 由 auto-update-setup.sh 自动生成。
# 功能：安全执行系统与内核更新，必要时自动重启。

set -euo pipefail

readonly LOG_FILE="$UPDATE_LOG"
readonly LOCK_FILE="$UPDATE_LOCK"
readonly APT_LOCK_TIMEOUT=$APT_LOCK_TIMEOUT
readonly APT_LOCK_INTERVAL=$APT_LOCK_INTERVAL
readonly REBOOT_DELAY=$REBOOT_DELAY

log() {
    local level="\${1:-info}"
    shift
    local message="\$*"
    local timestamp

    timestamp=\$(date '+%Y-%m-%d %H:%M:%S %Z')
    echo "[\$timestamp] [\$level] \$message" | tee -a "\$LOG_FILE"
}

wait_for_apt_lock() {
    local waited=0
    local lock_files=(
        /var/lib/dpkg/lock-frontend
        /var/lib/dpkg/lock
        /var/lib/apt/lists/lock
        /var/cache/apt/archives/lock
    )

    while fuser "\${lock_files[@]}" >/dev/null 2>&1; do
        if (( waited >= APT_LOCK_TIMEOUT )); then
            log error "APT/dpkg 锁等待超时（\${APT_LOCK_TIMEOUT} 秒），跳过本次更新"
            return 1
        fi

        if (( waited == 0 )); then
            log info "检测到 APT/dpkg 正在被其他任务使用，开始等待锁释放"
        fi

        log info "等待 APT/dpkg 锁释放：\${waited}/\${APT_LOCK_TIMEOUT} 秒"
        sleep "\$APT_LOCK_INTERVAL"
        ((waited += APT_LOCK_INTERVAL))
    done

    return 0
}

run_full_upgrade() {
    log info "更新软件包索引"

    if ! apt-get update; then
        log error "软件包索引更新失败"
        return 1
    fi

    log info "执行完整系统升级（包含内核更新）"

    if DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y \\
        -o Dpkg::Options::=--force-confdef \\
        -o Dpkg::Options::=--force-confold; then
        return 0
    fi

    log warn "完整升级失败，尝试安全修复 dpkg 与依赖关系"

    if ! DEBIAN_FRONTEND=noninteractive dpkg --configure -a; then
        log warn "dpkg --configure -a 执行失败"
    fi

    if ! DEBIAN_FRONTEND=noninteractive apt-get -f install -y \\
        -o Dpkg::Options::=--force-confdef \\
        -o Dpkg::Options::=--force-confold; then
        log error "APT 依赖修复失败"
        return 1
    fi

    log info "再次执行完整系统升级"

    if ! DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y \\
        -o Dpkg::Options::=--force-confdef \\
        -o Dpkg::Options::=--force-confold; then
        log error "完整系统升级重试失败"
        return 1
    fi

    return 0
}

cleanup_packages() {
    log info "清理不再需要的软件包与缓存"

    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y || \\
        log warn "自动清理不再需要的软件包失败"

    apt-get autoclean -y || \\
        log warn "清理 APT 缓存失败"
}

get_installed_kernel_candidates() {
    local current_kernel
    local current_family

    current_kernel=\$(uname -r)
    if [[ "\$current_kernel" == *xanmod* ]]; then
        current_family="xanmod"
    else
        current_family="stock"
    fi

    dpkg-query -W -f='\${binary:Package} \${db:Status-Status}\n' 'linux-image-*' 2>/dev/null |
        awk '\$2 == "installed" {sub(/^linux-image-/, "", \$1); print \$1}' |
        while IFS= read -r kernel; do
            [[ -f "/boot/vmlinuz-\$kernel" ]] || continue
            [[ -f "/boot/initrd.img-\$kernel" ]] || continue
            [[ -d "/lib/modules/\$kernel" ]] || continue

            if [[ "\$current_family" == "xanmod" && "\$kernel" != *xanmod* ]]; then
                continue
            fi
            if [[ "\$current_family" == "stock" && "\$kernel" == *xanmod* ]]; then
                continue
            fi

            printf '%s\n' "\$kernel"
        done
}

get_newer_installed_kernel() {
    local current_kernel
    local kernel
    local newer=""

    current_kernel=\$(uname -r)

    while IFS= read -r kernel; do
        dpkg --compare-versions "\$kernel" gt "\$current_kernel" 2>/dev/null || continue
        if [[ -z "\$newer" ]] || dpkg --compare-versions "\$kernel" gt "\$newer"; then
            newer="\$kernel"
        fi
    done < <(get_installed_kernel_candidates)

    [[ -n "\$newer" ]] || return 1
    printf '%s\n' "\$newer"
}

reboot_if_required() {
    local current_kernel
    local newer_kernel=""
    local reason=""

    current_kernel=\$(uname -r)

    if [[ -f /var/run/reboot-required ]]; then
        reason="系统标记需要重启"
    fi

    newer_kernel=\$(get_newer_installed_kernel || true)
    if [[ -n "\$newer_kernel" ]]; then
        [[ -n "\$reason" ]] && reason+="；"
        reason+="同分支已安装更高版本内核：\${newer_kernel}（当前：\${current_kernel}）"
    fi

    if [[ -z "\$reason" ]]; then
        log info "更新完成，无需重启"
        return 0
    fi

    log warn "\$reason"
    log warn "系统将在 \${REBOOT_DELAY} 秒后自动重启以应用更新"
    sync
    sleep "\$REBOOT_DELAY"
    log warn "正在自动重启系统"
    systemctl reboot --message="Auto-update applied system updates" || reboot
}

main() {
    touch "\$LOG_FILE"
    chmod 600 "\$LOG_FILE" 2>/dev/null || true

    # 文件描述符 9 用于 flock；防止 Cron、手动执行及残留任务重叠。
    exec 9>"\$LOCK_FILE"

    if ! flock -n 9; then
        log warn "已有自动更新任务正在运行，跳过本次任务"
        exit 0
    fi

    log info "========== 自动系统更新开始 =========="
    log info "当前内核：\$(uname -r)"

    if ! wait_for_apt_lock; then
        exit 1
    fi

    if ! run_full_upgrade; then
        log error "系统更新失败，请查看日志：\$LOG_FILE"
        exit 1
    fi

    cleanup_packages
    reboot_if_required

    log info "========== 自动系统更新完成 =========="
}

trap 'exit_code=\$?; if (( exit_code != 0 )); then log error "自动更新异常退出，行号：\$LINENO，退出码：\$exit_code"; fi' EXIT

main "\$@"
EOF

    if ! chmod 700 "$target" || ! bash -n "$target"; then
        log "更新脚本创建或语法验证失败" "error"
        return 1
    fi
}

install_update_schedule() (
    local cron_schedule="$1" update_script="$2" stage
    stage=$(mktemp -d "${update_script}.stage.XXXXXX") || return 1
    trap 'rm -f -- "$stage/script" "$stage/previous"; rmdir -- "$stage"' EXIT

    create_update_script "$stage/script" || return 1
    if [[ -e "$update_script" || -L "$update_script" ]]; then
        if [[ ! -f "$update_script" && ! -L "$update_script" ]]; then
            log "更新脚本路径不是普通文件：$update_script" "error"
            return 1
        fi
        cp -a -- "$update_script" "$stage/previous" || return 1
    fi
    mv -fT -- "$stage/script" "$update_script" || return 1

    if ! configure_cron_job "$cron_schedule" "$update_script"; then
        if [[ -e "$stage/previous" || -L "$stage/previous" ]]; then
            mv -fT -- "$stage/previous" "$update_script" || {
                log "无法恢复原更新脚本，请从 ${update_script}.previous-backup 恢复" "error"
                return 1
            }
        elif ! rm -f -- "$update_script"; then
            log "无法删除新生成的更新脚本：$update_script" "error"
        fi
        return 1
    fi

    echo "更新脚本: 已创建并通过语法检查（$update_script）"
)

# === 摘要 ===
show_update_summary() {
    local cron_line
    local cron_schedule="未配置"

    echo
    log "🎯 自动更新摘要：" "info"

    if cron_line=$(crontab -l 2>/dev/null |
        grep -F "$UPDATE_SCRIPT" |
        head -n 1); then
        cron_schedule=$(awk '{print $1, $2, $3, $4, $5}' <<< "$cron_line")
    fi

    if [[ "$cron_schedule" == "$DEFAULT_CRON" ]]; then
        echo "  执行时间: 每周日凌晨 2 点"
    elif [[ "$cron_schedule" != "未配置" ]]; then
        echo "  执行时间: 自定义（$cron_schedule）"
    else
        echo "  执行时间: 未配置"
    fi

    [[ -x "$UPDATE_SCRIPT" ]] &&
        echo "  更新脚本: 已创建" ||
        echo "  更新脚本: 未找到"

    systemctl is-active --quiet cron &&
        echo "  Cron 服务: 运行中" ||
        echo "  Cron 服务: 未运行"

    echo "  APT 锁等待: 最长 $((APT_LOCK_TIMEOUT / 60)) 分钟"
    echo "  更新方式: apt-get full-upgrade（包含内核更新）"
    echo "  自动重启: 检测到需重启或新内核后，等待 ${REBOOT_DELAY} 秒"
    echo "  更新日志: $UPDATE_LOG（每周或超过 10M 轮转，保留 4 份）"
}

# === 主流程 ===
main() {
    require_root

    # 最小安装入口：只补日志轮转规则，不改 Cron 时间、不执行更新。
    if [[ "${1:-}" == "log-rotate" ]]; then
        install_update_log_rotation
        return
    fi

    local command
    for command in apt-get crontab flock fuser systemctl mktemp find sort dpkg install cp; do
        if ! command -v "$command" >/dev/null 2>&1; then
            log "缺少必要命令: $command" "error"
            exit 1
        fi
    done

    log "🔄 配置自动更新系统..." "info"

    echo
    echo "功能说明："
    echo "  - 按计划执行完整系统更新，包含内核更新"
    echo "  - APT 被占用时最多等待 $((APT_LOCK_TIMEOUT / 60)) 分钟"
    echo "  - 更新完成且需要重启时，等待 ${REBOOT_DELAY} 秒自动重启"
    echo "  - 不会强杀 apt/dpkg 进程、删除锁文件或强制删除软件包"

    echo
    ensure_cron_installed || exit 1
    if [[ -f "$UPDATE_SCRIPT" ]] && grep -Fq '由 auto-update-setup.sh 自动生成' "$UPDATE_SCRIPT" &&
        [[ ! -e "${UPDATE_SCRIPT}.initial-backup" && ! -e "${UPDATE_SCRIPT}.initial-absent" &&
            ! -e "${UPDATE_SCRIPT}.initial-unknown" ]]; then
        install -m 0600 /dev/null "${UPDATE_SCRIPT}.initial-unknown"
    fi
    backup_managed_file "$UPDATE_SCRIPT" || exit 1
    backup_managed_cron_entries || exit 1

    echo
    local cron_schedule
    cron_schedule=$(get_cron_schedule) || exit 1

    if has_update_cron; then
        echo "检测到现有自动更新任务，将自动替换为新配置。"
    fi

    install_update_schedule "$cron_schedule" "$UPDATE_SCRIPT" || exit 1
    install_update_log_rotation || exit 1

    show_update_summary

    echo
    log "✅ 自动更新系统配置完成" "success"
    echo "常用命令："
    echo "  手动更新: $UPDATE_SCRIPT"
    echo "  查看日志: tail -f $UPDATE_LOG"
    echo "  查看任务: crontab -l"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    trap 'log "自动更新配置脚本在第 $LINENO 行执行失败" "error"' ERR
    main "$@"
fi
