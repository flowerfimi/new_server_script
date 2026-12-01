#!/bin/bash
# ==============================================================================
# 脚本名称: ipv6_mgr.sh
# 版本: v2.1 (修复默认 IP 漂移问题，增加主 IP 手动锁定功能)
# ==============================================================================

STATE_DIR="/var/lib/ipv6-mgr"
STATE_FILE="${STATE_DIR}/state.conf"
PERSIST_FILE="/etc/ipv6_mgr_persistent.txt"
SERVICE_NAME="ipv6-mgr-restore.service"

# ==============================================================================
# 基础辅助函数
# ==============================================================================

pause_action() {
    echo ""
    read -rp "按任意键返回菜单..." -n 1
    echo ""
}

log_info() {
    echo -e "\033[32m[INFO]\033[0m $1"
}

log_warn() {
    echo -e "\033[33m[WARN]\033[0m $1"
}

log_err() {
    echo -e "\033[31m[ERROR]\033[0m $1"
}

require_command() {
    local command_name="$1"
    local display_name="${2:-$1}"

    if ! command -v "$command_name" >/dev/null 2>&1; then
        log_err "缺少依赖命令: $display_name"
        return 1
    fi
    return 0
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_err "此脚本必须以 root 权限运行。"
        exit 1
    fi
}

ensure_base_dependencies() {
    require_command ip "ip (iproute2)" || return 1
    require_command python3 "python3" || return 1
    return 0
}

ensure_state_storage() {
    mkdir -p "$STATE_DIR" || {
        log_err "无法创建状态目录: $STATE_DIR"
        return 1
    }
    chmod 700 "$STATE_DIR" || true

    if [[ -L "$STATE_FILE" ]]; then
        log_err "检测到非法状态文件软链接: $STATE_FILE"
        return 1
    fi

    if [[ -e "$STATE_FILE" && ! -f "$STATE_FILE" ]]; then
        log_err "检测到非法状态文件类型: $STATE_FILE"
        return 1
    fi

    return 0
}

load_state_file() {
    local key=""
    local value=""

    IFACE=""
    PREFIX=""
    DEFAULT_IP=""

    ensure_state_storage || return 1
    if [[ ! -f "$STATE_FILE" ]]; then
        return 0
    fi

    chmod 600 "$STATE_FILE" || true
    while IFS='=' read -r key value; do
        value="${value%$'\r'}"
        case "$key" in
            IFACE)
                IFACE="$value"
                ;;
            PREFIX)
                PREFIX="$value"
                ;;
            DEFAULT_IP)
                DEFAULT_IP="$value"
                ;;
        esac
    done < "$STATE_FILE"

    validate_or_clear_loaded_state || return 1
    return 0
}

# ==============================================================================
# Python 辅助部分 (保持 v2.0 逻辑不变)
# ==============================================================================
PYTHON_HELPER=$(cat <<'EOF'
import sys
import ipaddress
import random
import re
import os

action = sys.argv[1]

try:
    if action == "calc_capacity":
        net = ipaddress.ip_network(sys.argv[2], strict=False)
        print(net.num_addresses)

    elif action == "gen_ips":
        net = ipaddress.ip_network(sys.argv[2], strict=False)
        count = int(sys.argv[3])
        raw_excludes = sys.stdin.read()
        excludes = set(re.split(r'\s+', raw_excludes))
        
        generated = []
        attempts = 0
        max_attempts = count * 20 
        
        while len(generated) < count and attempts < max_attempts:
            attempts += 1
            rand_int = random.randint(0, net.num_addresses - 1)
            new_ip = str(net[rand_int])
            if new_ip not in excludes and new_ip not in generated:
                generated.append(new_ip)
        for ip in generated:
            print(ip)
            
    elif action == "get_network":
        iface_ip = sys.argv[2]
        net = ipaddress.ip_network(iface_ip, strict=False)
        print(str(net))

    elif action == "normalize_interface":
        iface_ip = ipaddress.ip_interface(sys.argv[2])
        print(str(iface_ip))

    elif action == "filter_ips":
        prefix_str = sys.argv[2]
        net = ipaddress.ip_network(prefix_str, strict=False)
        raw_input = sys.stdin.read()
        raw_ips = re.split(r'\s+', raw_input)
        for item in raw_ips:
            item = item.strip()
            if not item: continue
            try:
                if_obj = ipaddress.ip_interface(item)
                if if_obj.ip in net:
                    print(item)
            except ValueError:
                continue
    
    elif action == "remove_from_persist":
        file_path = sys.argv[2]
        if not os.path.exists(file_path):
            sys.exit(0)
        raw_input = sys.stdin.read()
        to_remove = set(re.split(r'\s+', raw_input))
        new_lines = []
        with open(file_path, 'r') as f:
            for line in f:
                parts = line.strip().split()
                if len(parts) >= 2:
                    ip_cidr = parts[1]
                    if ip_cidr in to_remove:
                        continue
                new_lines.append(line)
        with open(file_path, 'w') as f:
            f.writelines(new_lines)

except Exception as e:
    sys.stderr.write(str(e))
    sys.exit(1)
EOF
)

call_python() {
    python3 -c "$PYTHON_HELPER" "$@"
}

normalize_ipv6_interface() {
    call_python normalize_interface "$1" 2>/dev/null
}

is_safe_iface_name() {
    [[ "$1" =~ ^[[:alnum:]_.:@-]+$ ]]
}

validate_iface_exists() {
    local iface="$1"

    is_safe_iface_name "$iface" || return 1
    ip link show "$iface" >/dev/null 2>&1
}

iface_has_ipv6() {
    local iface="$1"
    local target="$2"
    local normalized_target=""
    local current_ip=""
    local normalized_current=""

    normalized_target="$(normalize_ipv6_interface "$target" || true)"
    [[ -n "$normalized_target" ]] || return 1

    while IFS= read -r current_ip; do
        normalized_current="$(normalize_ipv6_interface "$current_ip" || true)"
        if [[ -n "$normalized_current" && "$normalized_current" == "$normalized_target" ]]; then
            return 0
        fi
    done < <(ip -6 -o addr show dev "$iface" scope global | awk '{print $4}')

    return 1
}

validate_or_clear_loaded_state() {
    local normalized_default_ip=""
    local derived_prefix=""

    if [[ -z "$IFACE" && -z "$DEFAULT_IP" ]]; then
        return 0
    fi

    if ! validate_iface_exists "$IFACE"; then
        log_warn "状态文件中的网卡无效，已忽略旧状态。"
        IFACE=""
        PREFIX=""
        DEFAULT_IP=""
        return 0
    fi

    normalized_default_ip="$(normalize_ipv6_interface "$DEFAULT_IP" || true)"
    if [[ -z "$normalized_default_ip" ]]; then
        log_warn "状态文件中的默认 IPv6 无效，已忽略旧状态。"
        IFACE=""
        PREFIX=""
        DEFAULT_IP=""
        return 0
    fi

    DEFAULT_IP="$normalized_default_ip"
    if ! iface_has_ipv6 "$IFACE" "$DEFAULT_IP"; then
        log_warn "状态文件中的默认 IPv6 当前未绑定在网卡 $IFACE 上，已忽略旧状态。"
        IFACE=""
        PREFIX=""
        DEFAULT_IP=""
        return 0
    fi

    derived_prefix="$(call_python get_network "$DEFAULT_IP" 2>/dev/null || true)"
    if [[ -z "$derived_prefix" ]]; then
        log_warn "无法从状态文件中的默认 IPv6 推导前缀，已忽略旧状态。"
        IFACE=""
        PREFIX=""
        DEFAULT_IP=""
        return 0
    fi

    PREFIX="$derived_prefix"
    return 0
}

# ==============================================================================
# 系统服务管理
# ==============================================================================
ensure_service_installed() {
    require_command systemctl "systemctl" || return 1

    touch "$PERSIST_FILE" || return 1
    chmod 600 "$PERSIST_FILE" || return 1

    if [[ ! -f "/etc/systemd/system/$SERVICE_NAME" ]]; then
        log_info "正在安装开机自启服务..."
        cat > "/etc/systemd/system/$SERVICE_NAME" <<EOF
[Unit]
Description=Restore Manually Added IPv6 Addresses
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c '[[ -f "$PERSIST_FILE" ]] || exit 0; while read -r iface ip _; do [[ -n "\$iface" && -n "\$ip" ]] && ip addr add "\$ip" dev "\$iface" 2>/dev/null || true; done < "$PERSIST_FILE"'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload || return 1
        systemctl enable --now "$SERVICE_NAME" >/dev/null 2>&1 || return 1
        log_info "服务安装完成。"
    fi
}

# ==============================================================================
# 核心修复：更智能的检测与手动锁定逻辑
# ==============================================================================

load_state() {
    load_state_file || return 1
    if [[ -z "$IFACE" || -z "$PREFIX" || -z "$DEFAULT_IP" ]]; then
        auto_detect_network || return 1
    else
        if ! ip link show "$IFACE" >/dev/null 2>&1; then
            log_warn "原记录网卡 $IFACE 不存在，重新检测..."
            auto_detect_network || return 1
        fi
    fi

    [[ -n "$IFACE" && -n "$PREFIX" && -n "$DEFAULT_IP" ]]
}

save_state() {
    local tmp_file=""

    ensure_state_storage || return 1
    tmp_file="$(mktemp "${STATE_DIR}/state.XXXXXX")" || {
        log_err "无法创建状态临时文件。"
        return 1
    }
    chmod 600 "$tmp_file" || true

    cat > "$tmp_file" <<EOF
IFACE=$IFACE
PREFIX=$PREFIX
DEFAULT_IP=$DEFAULT_IP
EOF
    mv -f "$tmp_file" "$STATE_FILE" || {
        rm -f "$tmp_file"
        log_err "写入状态文件失败: $STATE_FILE"
        return 1
    }
    chmod 600 "$STATE_FILE" || true
}

auto_detect_network() {
    log_info "正在检测网络环境..."
    
    # 1. 先找网卡
    local candidate_iface
    candidate_iface=$(ip -6 -o addr show scope global | grep -v " lo" | head -n 1 | awk '{print $2}')
    
    if [[ -z "$candidate_iface" ]]; then
        log_warn "未自动发现 Global IPv6 网卡。"
        manual_input_network || return 1
        return 0
    fi
    
    IFACE="$candidate_iface"
    echo "检测到网卡: $IFACE"
    
    # 2. 列出该网卡下所有 Global IPv6
    # 存入数组
    local ip_list
    ip_list=$(ip -6 -o addr show dev "$IFACE" scope global | awk '{print $4}')
    local ip_count
    ip_count=$(echo "$ip_list" | wc -l)
    
    # 3. 智能判断
    if [[ "$ip_count" -eq 1 ]]; then
        # 只有一个 IP，毫无疑问就是它
        DEFAULT_IP=$(echo "$ip_list" | head -n 1)
        log_info "仅发现一个 IPv6 地址，自动设为默认保护地址: $DEFAULT_IP"
    else
        # 【关键修复】发现多个 IP，必须让用户确认谁是“正宫”
        local user_input=""
        echo "----------------------------------------------------"
        echo -e "\033[33m[注意] 发现当前网卡绑定了 $ip_count 个 IPv6 地址。\033[0m"
        echo "为了防止误删主 IP，请从下方列表中指定哪一个是【默认保留地址】(Default IP)。"
        echo "该地址在执行“全部删除”操作时将被保护。"
        echo "----------------------------------------------------"
        echo "检测到的 IP 列表 (前 5 个):"
        echo "$ip_list" | head -n 5 | nl -w2 -s". "
        if [[ "$ip_count" -gt 5 ]]; then echo "    ... (剩余隐藏)"; fi
        echo "----------------------------------------------------"
        
        # 尝试推荐最短的 IP（通常手动设定的 IP 比较短，如 ::a）
        local shortest_ip
        shortest_ip=$(echo "$ip_list" | awk '{ print length, $0 }' | sort -n | head -n 1 | awk '{print $2}')
        
        echo "推荐选择: $shortest_ip (因为它是最短的)"
        while true; do
            read -rp "请输入你要保护的完整 IPv6 地址（需带前缀，留空使用推荐值）: " user_input
            
            if [[ -z "$user_input" ]]; then
                DEFAULT_IP="$shortest_ip"
                break
            fi
            if echo "$ip_list" | grep -Fxq "$user_input"; then
                DEFAULT_IP="$user_input"
                break
            fi
            log_warn "输入的 IPv6 不在上方列表中，请直接粘贴完整地址（含前缀）。"
        done
        
        log_info "已锁定默认保护地址: $DEFAULT_IP"
    fi
    
    # 4. 推导前缀
    PREFIX=$(call_python get_network "$DEFAULT_IP")
    echo "自动推导子网前缀: $PREFIX"
    
    save_state || return 1
    return 0
}

manual_input_network() {
    local input_iface=""
    local input_default_ip=""
    local normalized_default_ip=""

    echo "请手动输入网络信息："
    read -rp "请输入网卡名称 (如 eth0): " input_iface
    read -rp "请输入默认保留 IPv6 地址 (如 2607:...::a/64): " input_default_ip
    
    if ! validate_iface_exists "$input_iface"; then
        log_err "网卡不存在。"
        return 1
    fi

    normalized_default_ip="$(normalize_ipv6_interface "$input_default_ip" || true)"
    if [[ -z "$normalized_default_ip" ]]; then
        log_err "IPv6 地址格式无效，必须包含前缀，例如 2607:...::a/64。"
        return 1
    fi

    if ! iface_has_ipv6 "$input_iface" "$normalized_default_ip"; then
        log_err "该 IPv6 地址当前未绑定在网卡 $input_iface 上。"
        return 1
    fi

    IFACE="$input_iface"
    DEFAULT_IP="$normalized_default_ip"
    PREFIX=$(call_python get_network "$DEFAULT_IP")
    save_state || return 1
    log_info "配置已保存。前缀推导为: $PREFIX"
    return 0
}

reset_state() {
    rm -f "$STATE_FILE"
    IFACE=""
    PREFIX=""
    DEFAULT_IP=""
    echo "---------------------------------------------"
    log_info "检测信息已重置。"
    echo "下次执行操作时，脚本会重新扫描网络。"
    echo "如果当前有多个 IP，届时请务必准确指定原来的主 IP。"
    echo "---------------------------------------------"
}

get_current_subnet_ips() {
    ip -6 -o addr show dev "$IFACE" scope global | awk '{print $4}' | call_python filter_ips "$PREFIX"
}

# ==============================================================================
# 菜单功能实现
# ==============================================================================

show_status() {
    load_state || return 1
    echo "---------------------------------------------"
    echo "网卡: $IFACE | 前缀: $PREFIX"
    echo -e "默认保留地址 (受保护): \033[32m${DEFAULT_IP:-(未设定)}\033[0m"
    
    local valid_ips_list
    valid_ips_list=$(get_current_subnet_ips)
    
    local current_count
    if [[ -z "$valid_ips_list" ]]; then current_count=0; else current_count=$(echo "$valid_ips_list" | wc -l); fi
    
    local persist_count=0
    if [[ -f "$PERSIST_FILE" ]]; then
        persist_count=$(grep -c "^$IFACE " "$PERSIST_FILE" || true)
    fi
    
    echo "当前已绑定: $current_count (其中约 $persist_count 个为永久生效)"
    
    if [[ "$current_count" -gt 0 ]]; then
        echo "---------------------------------------------"
        echo "详细地址列表 (前 10 个)："
        echo "$valid_ips_list" | head -n 10
        if [[ "$current_count" -gt 10 ]]; then echo "... (剩余 $(($current_count - 10)) 个已隐藏) ..."; fi
    fi
    echo "---------------------------------------------"
}

add_ipv6() {
    load_state || return 1
    echo "---------------------------------------------"
    echo " 1. 临时生效 (重启后消失)"
    echo " 2. 永久生效 (重启后自动恢复)"
    read -rp "请选择模式 [1/2] (默认 1): " mode_choice
    local is_persist=0
    if [[ "$mode_choice" == "2" ]]; then
        is_persist=1
        ensure_service_installed || return 1
    else
        log_info "已选择：临时模式"
    fi

    echo "---------------------------------------------"
    read -rp "请输入新增数量 (默认 100): " count_in
    local count=${count_in:-100}
    
    local valid_ips_list
    valid_ips_list=$(get_current_subnet_ips)
    local max_capacity
    max_capacity=$(call_python calc_capacity "$PREFIX")
    
    local current_count
    if [[ -z "$valid_ips_list" ]]; then current_count=0; else current_count=$(echo "$valid_ips_list" | wc -l); fi
    
    local available
    if [ ${#max_capacity} -gt 6 ]; then available=999999; else available=$((max_capacity - current_count)); fi
    
    if [[ "$count" -gt "$available" ]]; then count=$available; fi
    if [[ "$count" -le 0 ]]; then log_warn "空间已满"; return; fi
    
    log_info "正在生成 $count 个 IPv6 地址..."
    
    local existing_ips_clean
    existing_ips_clean=$(echo "$valid_ips_list" | cut -d/ -f1)
    local new_ips_list
    new_ips_list=$(echo "$existing_ips_clean" | call_python gen_ips "$PREFIX" "$count")
    
    local added_count=0
    local mask_len=$(echo "$PREFIX" | cut -d/ -f2)
    local persist_buffer=""

    for ip_addr in $new_ips_list; do
        local full_ip="${ip_addr}/${mask_len}"
        if ip addr add "$full_ip" dev "$IFACE"; then
            ((added_count++))
            # 保护逻辑：如果之前没定默认IP，这里定一个（但 v2.1 主要靠开头的手动指定）
            if [[ -z "$DEFAULT_IP" ]]; then DEFAULT_IP="$full_ip"; save_state; fi
            
            if [[ "$is_persist" -eq 1 ]]; then
                persist_buffer="${persist_buffer}${IFACE} ${full_ip}"$'\n'
            fi
        fi
    done
    
    if [[ "$is_persist" -eq 1 && -n "$persist_buffer" ]]; then
        echo -n "$persist_buffer" >> "$PERSIST_FILE"
        log_info "已将新增 IP 加入开机自启列表。"
    fi
    
    log_info "成功新增 $added_count 个地址。"
}

del_ipv6() {
    load_state || return 1
    local valid_ips_list
    valid_ips_list=$(get_current_subnet_ips)
    
    # 筛选逻辑：严格剔除 DEFAULT_IP
    local removable_ips=""
    local removable_count=0
    IFS=$'\n'
    for ip_cidr in $valid_ips_list; do
        # 只有不等于 DEFAULT_IP 才加入删除列表
        if [[ "$ip_cidr" != "$DEFAULT_IP" ]]; then
            removable_ips="${removable_ips}${ip_cidr}"$'\n'
            ((removable_count++))
        fi
    done
    unset IFS
    
    if [[ "$removable_count" -eq 0 ]]; then 
        log_warn "无可删除 IP (仅剩默认保护地址: $DEFAULT_IP)。"
        return
    fi
    
    echo "---------------------------------------------"
    echo -e "受保护的主地址: \033[32m$DEFAULT_IP\033[0m (不会被删除)"
    echo "可删除数量: $removable_count"
    read -rp "请输入删除数量 (默认全删): " count_in
    local count=${count_in:-$removable_count}
    if [[ "$count" -gt "$removable_count" ]]; then count=$removable_count; fi
    
    log_info "正在删除 $count 个地址..."
    
    local deleted_num=0
    local deleted_ips_buffer=""
    
    IFS=$'\n'
    for ip_cidr in $removable_ips; do
        if [[ "$deleted_num" -ge "$count" ]]; then break; fi
        ip_cidr=$(echo "$ip_cidr" | tr -d '[:space:]')
        if [[ -n "$ip_cidr" ]]; then
            if ip addr del "$ip_cidr" dev "$IFACE"; then
                ((deleted_num++))
                deleted_ips_buffer="${deleted_ips_buffer}${ip_cidr}"$'\n'
            else
                log_err "删除 $ip_cidr 失败"
            fi
        fi
    done
    unset IFS
    
    if [[ -n "$deleted_ips_buffer" && -f "$PERSIST_FILE" ]]; then
        echo "正在更新永久生效列表..."
        echo -n "$deleted_ips_buffer" | call_python remove_from_persist "$PERSIST_FILE"
    fi
    
    log_info "已删除 $deleted_num 个地址。"
}

# ==============================================================================
# 主循环
# ==============================================================================

require_root
ensure_base_dependencies || exit 1

while true; do
    clear
    echo "============================================="
    echo "   IPv6 地址管理脚本 (v2.1)"
    echo "============================================="
    echo " 1. 查看当前 IPv6 绑定情况"
    echo " 2. 新增 IPv6 地址 (支持永久/临时)"
    echo " 3. 删除 IPv6 地址"
    echo " 4. 重置自动检测信息 (修复默认IP需用此项)"
    echo " 5. 退出脚本"
    echo "---------------------------------------------"
    read -rp "请输入选项 [1-5]: " choice
    
    case "$choice" in
        1) show_status; pause_action ;;
        2) add_ipv6; pause_action ;;
        3) del_ipv6; pause_action ;;
        4) reset_state; pause_action ;;
        5) exit 0 ;;
        *) echo "无效选项"; sleep 1 ;;
    esac
done
