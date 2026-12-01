#!/bin/bash
# ========================================
# Fail2Ban SSH 防护一键管理脚本
# 作者: hua hua
# 功能:
#   1. 安装并配置 Fail2Ban（封禁一年累加）
#   2. 查看当前 SSH 防护状态
#   3. 查看 Fail2Ban 日志尾部
#   4. 重启 Fail2Ban 服务
#   5. 今日攻击统计
#   6. 历史累计攻击统计
#   7. 查看详细封禁列表
#   8. 退出脚本
# ========================================

# --- 配置 ---
JAIL_NAME="sshd"
JAIL_LOCAL="/etc/fail2ban/jail.local"
SSHD_CONFIG="/etc/ssh/sshd_config"
# 主日志文件
LOG_FILE="/var/log/fail2ban.log"
# 历史日志文件（支持压缩归档）
LOG_FILES="/var/log/fail2ban.log*"


# --- 检查环境 ---
if [[ $EUID -ne 0 ]]; then
   echo "错误: 此脚本必须以 root 权限运行。"
   exit 1
fi

# --- 核心工具函数 ---

# 检测系统类型
detect_system() {
    if [ -f /etc/debian_version ]; then
        OS_FAMILY="debian"
    elif [ -f /etc/redhat-release ] || [ -f /etc/centos-release ] || \
         [ -f /etc/almalinux-release ] || [ -f /etc/rocky-release ] || \
         [ -f /etc/fedora-release ] || [ -f /etc/amazon-linux-release ]; then
        OS_FAMILY="rhel"
    else
        OS_FAMILY="unknown"
        echo "[WARN] 未识别系统类型，将按常见路径探测 SSH 日志。"
    fi
}

install_fail2ban_packages() {
    if [ "$OS_FAMILY" = "debian" ]; then
        apt-get update -y && apt-get install -y fail2ban
        return
    fi

    if [ "$OS_FAMILY" = "rhel" ]; then
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y epel-release || true
            dnf install -y fail2ban
            return
        fi
        if command -v yum >/dev/null 2>&1; then
            yum install -y epel-release || true
            yum install -y fail2ban
            return
        fi
        echo "[ERROR] 未找到 dnf 或 yum，无法安装 Fail2Ban"
        exit 1
    fi

    echo "[ERROR] 未知系统类型，请手动安装 Fail2Ban"
    exit 1
}

find_sshd_bin() {
    local candidate=""

    for candidate in "$(command -v sshd 2>/dev/null)" /usr/sbin/sshd /usr/local/sbin/sshd /sbin/sshd; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            printf '%s' "$candidate"
            return 0
        fi
    done

    return 1
}

detect_sshd_port_from_file() {
    if [[ ! -f "$SSHD_CONFIG" ]]; then
        return 1
    fi

    awk '
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            if (line == "" || line ~ /^#/) {
                next
            }

            split(line, parts, /[[:space:]]+/)
            if (tolower(parts[1]) == "port" && parts[2] != "") {
                port=parts[2]
            }
        }
        END {
            if (port != "") {
                print port
            } else {
                exit 1
            }
        }
    ' "$SSHD_CONFIG"
}

detect_sshd_port() {
    local sshd_bin=""
    local ssh_port=""

    if sshd_bin="$(find_sshd_bin 2>/dev/null)"; then
        ssh_port="$("$sshd_bin" -T 2>/dev/null | awk '$1=="port"{print $2; exit}')"
        if [[ -n "$ssh_port" ]]; then
            printf '%s' "$ssh_port"
            return 0
        fi
    fi

    ssh_port="$(detect_sshd_port_from_file 2>/dev/null || true)"
    if [[ -n "$ssh_port" ]]; then
        printf '%s' "$ssh_port"
        return 0
    fi

    printf '22'
}

detect_sshd_systemd_unit() {
    local unit=""
    local load_state=""
    local fragment_path=""
    local unit_path=""

    for unit in ssh.service sshd.service; do
        if command -v systemctl >/dev/null 2>&1; then
            load_state="$(systemctl show -p LoadState --value "$unit" 2>/dev/null | tr -d '\r')"
            fragment_path="$(systemctl show -p FragmentPath --value "$unit" 2>/dev/null | tr -d '\r')"
            if [[ "$load_state" == "loaded" && -n "$fragment_path" && "$fragment_path" != "n/a" ]]; then
                printf '%s' "$unit"
                return 0
            fi
        fi

        for unit_path in \
            "/etc/systemd/system/$unit" \
            "/run/systemd/system/$unit" \
            "/lib/systemd/system/$unit" \
            "/usr/lib/systemd/system/$unit"
        do
            if [[ -f "$unit_path" ]]; then
                printf '%s' "$unit"
                return 0
            fi
        done
    done

    return 1
}

require_systemd_for_fail2ban() {
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
        echo "[ERROR] Fail2Ban 当前仅支持 systemd 服务器。"
        return 1
    fi
    return 0
}

read_log_file() {
    local logfile="$1"

    case "$logfile" in
        *.gz)
            gzip -dc "$logfile" 2>/dev/null || zcat "$logfile" 2>/dev/null
            ;;
        *.bz2)
            bzip2 -dc "$logfile" 2>/dev/null || bzcat "$logfile" 2>/dev/null
            ;;
        *.xz)
            xz -dc "$logfile" 2>/dev/null || xzcat "$logfile" 2>/dev/null
            ;;
        *)
            cat "$logfile" 2>/dev/null
            ;;
    esac
}

extract_found_hosts() {
    sed -n 's/.*Found[[:space:]]\+\([^ ]\+\).*/\1/p'
}

# 将秒数转换为易读的格式 (天/小时/分钟)
seconds_to_readable() {
    local seconds=$1
    if [ "$seconds" -le 0 ]; then
        echo "即将解封"
        return
    fi
    local days=$((seconds / 86400))
    local hours=$(((seconds % 86400) / 3600))
    local mins=$(((seconds % 3600) / 60))
    echo "${days}天${hours}小时${mins}分钟"
}

# [已升级] 获取 IP 封禁剩余时间，精确处理累进封禁
get_ip_remaining() {
    local ip=$1
    local now_ts=$(date +%s)

    local log_entry=$(awk -v ip="$ip" '!/Restore/ && $(NF-1) == "Ban" && $NF == ip' "$LOG_FILE" 2>/dev/null | tail -1)
    if [ -z "$log_entry" ]; then
        echo "未知 (无法从日志找到封禁记录)"
        return
    fi

    local ban_datetime=$(echo "$log_entry" | awk '{print $1" "$2}' | cut -d',' -f1)
    local ban_ts=$(date -d "$ban_datetime" +%s 2>/dev/null)
    if ! [[ "$ban_ts" =~ ^[0-9]+$ ]]; then
        echo "未知 (日期解析失败)"
        return
    fi

    local base_bantime=31536000
    local increment="false"
    local factor=2
    local maxtime=157680000

    if [ -f "$JAIL_LOCAL" ]; then
        local config_bantime=$(grep -E "^\s*bantime\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        if [[ "$config_bantime" =~ ^-?[0-9]+$ ]]; then
            base_bantime=$config_bantime
        fi
        local config_increment=$(grep -E "^\s*bantime.increment\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        if [[ "$config_increment" == "true" ]]; then
            increment="true"
        fi
        local config_factor=$(grep -E "^\s*bantime.factor\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        if [[ "$config_factor" =~ ^[0-9]+$ ]]; then
            factor=$config_factor
        fi
        local config_maxtime=$(grep -E "^\s*bantime.maxtime\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        if [[ "$config_maxtime" =~ ^[0-9]+$ ]]; then
            maxtime=$config_maxtime
        fi
    fi

    if [ "$base_bantime" = "-1" ]; then
        echo "永久封禁"
        return
    fi

    local final_bantime=$base_bantime
    if [ "$increment" == "true" ]; then
        local ban_count=$(awk -v ip="$ip" '!/Restore/ && $(NF-1) == "Ban" && $NF == ip { c++ } END { print c+0 }' "$LOG_FILE" 2>/dev/null)
        if [ "$ban_count" -gt 1 ]; then
            for ((i=1; i<ban_count; i++)); do
                if [ "$final_bantime" -ge "$maxtime" ]; then
                    final_bantime=$maxtime
                    break
                fi
                final_bantime=$((final_bantime * factor))
                [ "$final_bantime" -gt "$maxtime" ] && final_bantime=$maxtime
            done
        fi
    fi

    local unban_ts=$((ban_ts + final_bantime))
    local remaining_seconds=$((unban_ts - now_ts))
    local readable_remaining=$(seconds_to_readable $remaining_seconds)
    local unban_date=$(date -d @"$unban_ts" "+%Y-%m-%d %H:%M:%S")

    echo "$ip → 剩余: $readable_remaining (解封: $unban_date)"
}

validate_fail2ban_config() {
    if command -v fail2ban-client >/dev/null 2>&1; then
        fail2ban-client -t >/dev/null 2>&1 || return 1
    fi
    return 0
}

wait_for_fail2ban_ready() {
    local attempt=0

    while [ "$attempt" -lt 10 ]; do
        if command -v fail2ban-client >/dev/null 2>&1; then
            if fail2ban-client ping >/dev/null 2>&1 && fail2ban-client status "$JAIL_NAME" >/dev/null 2>&1; then
                return 0
            fi
        elif command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet fail2ban; then
                return 0
            fi
        fi

        sleep 1
        attempt=$((attempt + 1))
    done

    return 1
}

# --- 菜单功能函数 ---

# 1. 安装并配置 Fail2Ban
install_fail2ban() {
    local ssh_port=""
    local ssh_unit=""

    detect_system
    echo "=============================="
    echo "[INFO] 开始安装 Fail2Ban..."
    echo "=============================="

    require_systemd_for_fail2ban || return 1
    install_fail2ban_packages

    if [ -f "$JAIL_LOCAL" ]; then
        cp "$JAIL_LOCAL" "${JAIL_LOCAL}.bak_$(date +%F_%T)"
        echo "[INFO] 旧配置已备份至 ${JAIL_LOCAL}.bak_..."
    fi

    ssh_port="$(detect_sshd_port)"
    ssh_unit="$(detect_sshd_systemd_unit)" || {
        echo "[ERROR] 未能识别当前 SSH 的 systemd unit（ssh.service / sshd.service）。"
        return 1
    }

    echo "[INFO] 写入新配置文件..."
    cat > "$JAIL_LOCAL" <<EOF
[DEFAULT]
bantime = 31536000
findtime = 600
maxretry = 5
bantime.increment = true
bantime.factor = 2
bantime.maxtime = 157680000
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
filter = sshd
port = ${ssh_port}
backend = systemd
journalmatch = _SYSTEMD_UNIT=${ssh_unit}
EOF

    echo "[INFO] 校验 Fail2Ban 配置..."
    validate_fail2ban_config || {
        echo "[ERROR] Fail2Ban 配置校验失败，请检查 $JAIL_LOCAL"
        return 1
    }

    echo "[INFO] 启动并设置 Fail2Ban 开机自启..."
    systemctl enable fail2ban || return 1
    systemctl restart fail2ban || return 1

    if ! wait_for_fail2ban_ready; then
        echo "[ERROR] Fail2Ban 未能成功启动，请检查 systemctl status fail2ban 和 journalctl -u fail2ban"
        return 1
    fi

    echo "=============================="
    echo "安装完成！当前状态："
    fail2ban-client status "$JAIL_NAME" || return 1
    echo "=============================="
}

# 2. 查看当前 SSH 防护状态
view_status() {
    echo "=============================="
    echo "[INFO] 当前 SSH 防护状态："
    echo "=============================="
    fail2ban-client status "$JAIL_NAME" 2>/dev/null || echo "[WARN] Fail2Ban 服务未运行或 '$JAIL_NAME' 监狱不存在。"
}

# 3. 查看 Fail2Ban 日志尾部
view_logs() {
    echo "=============================="
    echo "[INFO] 最近 50 行 Fail2Ban 日志："
    echo "=============================="
    if [ -f "$LOG_FILE" ]; then
        tail -n 50 "$LOG_FILE"
    else
        echo "[WARN] 日志文件不存在: $LOG_FILE"
    fi
}

# 4. 重启 Fail2Ban 服务
restart_service() {
    echo "[INFO] 正在重启 Fail2Ban 服务..."
    require_systemd_for_fail2ban || return 1
    systemctl restart fail2ban
    sleep 2
    systemctl status fail2ban --no-pager -l | grep "Active:"
}

# 5. 今日攻击统计
attack_stats_today() {
    echo "=============================="
    echo "[INFO] 今日攻击统计 (基于 Fail2Ban 日志)"
    echo "=============================="

    if [ ! -f "$LOG_FILE" ]; then
        echo "[WARN] 日志文件不存在：$LOG_FILE"
        return
    fi

    # 获取今日日期，格式：YYYY-MM-DD
    local TODAY=$(date +"%Y-%m-%d")

    # 统计今日 Found 次数
    local FAIL_COUNT=$(grep "$TODAY" "$LOG_FILE" | grep "Found" | wc -l)
    echo "今日尝试失败次数: ${FAIL_COUNT}"
    echo ""
    echo "今日失败 IP 排行 (Top 10):"
    grep "$TODAY" "$LOG_FILE" | grep "Found" \
        | extract_found_hosts \
        | sort | uniq -c | sort -nr | head -n 10 \
        | awk '{printf "    %-15s %s 次\n", $2, $1}'
}

# 6. 历史累计攻击统计
attack_stats_total() {
    echo "=============================="
    echo "[INFO] 历史累计攻击统计 (基于 Fail2Ban 日志)"
    echo "=============================="

    # 使用 LOG_FILES 支持压缩归档日志
    local TOTAL_COUNT=$(_read_all_logs | grep "Found" | wc -l)
    echo "历史尝试失败总次数: ${TOTAL_COUNT}"
    echo ""
    echo "历史失败 IP 排行 (Top 10):"
    _read_all_logs | grep "Found" \
        | extract_found_hosts \
        | sort | uniq -c | sort -nr | head -n 10 \
        | awk '{printf "    %-15s %s 次\n", $2, $1}'
}

# 辅助函数：按从旧到新顺序读取所有日志文件（包括压缩归档，主日志排最后）
_read_all_logs() {
    local logfile
    while IFS= read -r logfile; do
        if [ -f "$logfile" ]; then
            read_log_file "$logfile"
        fi
    done < <(ls -1tr $LOG_FILES 2>/dev/null | grep -Fxv "$LOG_FILE" || true)
    if [ -f "$LOG_FILE" ]; then
        read_log_file "$LOG_FILE"
    fi
}

# 7. 查看详细封禁列表
view_detailed_ban_list() {
    echo "=============================="
    echo "[INFO] 详细封禁列表"
    echo "=============================="
    echo "正在分析日志，请稍候..."

    mapfile -t banned_ips < <(
        fail2ban-client status "$JAIL_NAME" 2>/dev/null \
        | grep "Banned IP list:" \
        | sed 's/.*Banned IP list:[[:space:]]*//' \
        | tr ' ' '\n' \
        | sed '/^[[:space:]]*$/d' \
        | sort -u
    )

    if [ ${#banned_ips[@]} -eq 0 ]; then
        echo "当前没有被封禁的IP。"
        return
    fi

    declare -a ip_info_list
    for ip in "${banned_ips[@]}"; do
        # 获取用于排序的信息: unban_ts|ban_ts|formatted_output
        local info_line=$(_get_ip_sortable_info "$ip")
        if [ -n "$info_line" ]; then
            ip_info_list+=("$info_line")
        fi
    done

    echo ""
    echo "--- 即将解封的IP (Top 10) ---"
    IFS=$'\n'
    local sorted_by_unban=($(sort -t'|' -k1,1n <<<"${ip_info_list[*]}"))
    unset IFS
    if [ ${#sorted_by_unban[@]} -eq 0 ]; then
        echo "无"
    else
        for ((i=0; i<${#sorted_by_unban[@]} && i<10; i++)); do
            echo "${sorted_by_unban[i]}" | cut -d'|' -f3
        done
    fi

    echo ""
    echo "--- 最近被封禁的IP (Last 10) ---"
    IFS=$'\n'
    local sorted_by_ban=($(sort -t'|' -k2,2nr <<<"${ip_info_list[*]}"))
    unset IFS
    if [ ${#sorted_by_ban[@]} -eq 0 ]; then
        echo "无"
    else
        for ((i=0; i<${#sorted_by_ban[@]} && i<10; i++)); do
            echo "${sorted_by_ban[i]}" | cut -d'|' -f3
        done
    fi
}

# 详细列表功能的辅助函数，返回带时间戳的信息用于排序
_get_ip_sortable_info() {
    local ip=$1
    local now_ts=$(date +%s)

    # 从所有日志文件中搜索最后一条Ban记录
    local log_entry=$(_read_all_logs | awk -v ip="$ip" '!/Restore/ && $(NF-1) == "Ban" && $NF == ip' | tail -1)
    [ -z "$log_entry" ] && return

    local ban_datetime=$(echo "$log_entry" | awk '{print $1" "$2}' | cut -d',' -f1)
    local ban_ts=$(date -d "$ban_datetime" +%s 2>/dev/null)
    ! [[ "$ban_ts" =~ ^[0-9]+$ ]] && return

    local base_bantime=31536000
    local increment="false"
    local factor=2
    local maxtime=157680000

    if [ -f "$JAIL_LOCAL" ]; then
        local config_bantime=$(grep -E "^\s*bantime\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        [[ "$config_bantime" =~ ^-?[0-9]+$ ]] && base_bantime=$config_bantime
        local config_increment=$(grep -E "^\s*bantime.increment\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        [[ "$config_increment" == "true" ]] && increment="true"
        local config_factor=$(grep -E "^\s*bantime.factor\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        [[ "$config_factor" =~ ^[0-9]+$ ]] && factor=$config_factor
        local config_maxtime=$(grep -E "^\s*bantime.maxtime\s*=" "$JAIL_LOCAL" | awk '{print $3}' | tail -n 1)
        [[ "$config_maxtime" =~ ^[0-9]+$ ]] && maxtime=$config_maxtime
    fi

    if [ "$base_bantime" = "-1" ]; then
        echo "9999999999|$ban_ts|$ip → 剩余: 永久封禁"
        return
    fi

    local final_bantime=$base_bantime
    if [ "$increment" == "true" ]; then
        # 从所有日志文件中统计Ban次数
        local ban_count=$(_read_all_logs | awk -v ip="$ip" '!/Restore/ && $(NF-1) == "Ban" && $NF == ip { c++ } END { print c+0 }')
        if [ "$ban_count" -gt 1 ]; then
            for ((i=1; i<ban_count; i++)); do
                if [ "$final_bantime" -ge "$maxtime" ]; then
                    final_bantime=$maxtime
                    break
                fi
                final_bantime=$((final_bantime * factor))
                [ "$final_bantime" -gt "$maxtime" ] && final_bantime=$maxtime
            done
        fi
    fi

    local unban_ts=$((ban_ts + final_bantime))
    local remaining_seconds=$((unban_ts - now_ts))
    local readable_remaining=$(seconds_to_readable $remaining_seconds)
    local unban_date=$(date -d @"$unban_ts" "+%Y-%m-%d %H:%M:%S")
    local formatted_output="$ip → 剩余: $readable_remaining (解封: $unban_date)"
    echo "$unban_ts|$ban_ts|$formatted_output"
}

# --- 主菜单 ---
show_menu() {
    local choice=""
    while true; do
        clear
        echo "============================================="
        echo "      Fail2Ban SSH 防护一键管理脚本 (v2.0)"
        echo "============================================="
        echo " 1. 安装并配置 Fail2Ban"
        echo " 2. 查看 SSH 防护状态"
        echo " 3. 查看 Fail2Ban 日志尾部"
        echo " 4. 重启 Fail2Ban 服务"
        echo " 5. 今日攻击统计"
        echo " 6. 历史累计攻击统计"
        echo " 7. 查看详细封禁列表"
        echo " 8. 退出脚本"
        echo "---------------------------------------------"
        read -r -p "请输入选项 [1-8]: " choice || exit 0

        case "$choice" in
            1) install_fail2ban || true ;;
            2) view_status || true ;;
            3) view_logs || true ;;
            4) restart_service || true ;;
            5) attack_stats_today || true ;;
            6) attack_stats_total || true ;;
            7) view_detailed_ban_list || true ;;
            8) echo "退出脚本。"; exit 0 ;;
            *) echo "无效选项，请输入 1-8 之间的数字。"; sleep 1; continue ;;
        esac

        echo ""
        read -r -p "按 Enter 键返回主菜单..." _ || exit 0
    done
}

# --- 脚本入口 ---
show_menu
