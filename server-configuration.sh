#!/usr/bin/env bash
set +x
set -uo pipefail

# Server bootstrap script based on:
# https://www.ifimi.cn/posts/server-configuration/
#
# 使用示例:
# 1) 交互菜单（推荐）:
#    bash server-configuration.sh
# 2) 引导式一键配置:
#    bash server-configuration.sh --guided
# 3) 命令行任务模式:
#    bash server-configuration.sh --baseline --ssh-port 22
#    bash server-configuration.sh --all --acme-email xxx@xxx.com \
#      --domain example.com --cf-token TOKEN --cf-account-id ACCOUNT_ID

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CURRENT_DIR="$(pwd)"
TIMESTAMP="$(date +%Y%m%d%H%M%S)"

SUBSCRIPTS_DIR="${SCRIPT_DIR}/subscripts"
SSH_KEY_LOGIN_SCRIPT="${SUBSCRIPTS_DIR}/ssh-key-login.sh"
FAIL2BAN_MANAGER_SCRIPT="${SUBSCRIPTS_DIR}/fail2ban-manager.sh"
IPV6_MANAGER_SCRIPT="${SUBSCRIPTS_DIR}/ipv6-manager.sh"

PKG_MANAGER=""
APT_UPDATED=0
APT_LOCK_TIMEOUT="${APT_LOCK_TIMEOUT:-600}"

SSH_PORT="22"
SSH_PORT_EXPLICIT=0
SSHD_CONFIG="/etc/ssh/sshd_config"
ALLOW_IPS=""

RUN_FAIL2BAN=0
RUN_TCP_TUNING=0
RUN_IPV6_CHECK=0
RUN_DOCKER=0
RUN_ACME=0
RUN_CF_CERT=0
RUN_CF_REPAIR=0
RUN_SELF_SIGNED=0
RUN_NGINX_DIRS=0
RUN_NGINX_DOCKER=0
RUN_SSH_KEY_LOGIN=0
RUN_INSTALL_CERT=0

ACME_EMAIL="${ACME_EMAIL:-xxx@xxx.com}"
DOMAIN="${DOMAIN:-example.com}"
CF_TOKEN="${CF_TOKEN:-YOUR_CF_API_TOKEN}"
CF_ACCOUNT_ID="${CF_ACCOUNT_ID:-YOUR_CF_ACCOUNT_ID}"
SELFSIGNED_CN="${SELFSIGNED_CN:-fake.local}"
SSH_KEY_NAME="${SSH_KEY_NAME:-id_rsa}"
SSH_HOST_ALIAS="${SSH_HOST_ALIAS:-}"
SSH_SERVER_IP="${SSH_SERVER_IP:-服务器公网IP}"
CERT_INSTALL_DOMAIN="${CERT_INSTALL_DOMAIN:-}"
CERT_INSTALL_KEY_FILE="${CERT_INSTALL_KEY_FILE:-}"
CERT_INSTALL_FULLCHAIN_FILE="${CERT_INSTALL_FULLCHAIN_FILE:-}"
DEFAULT_CERT_RELOAD_CMD="docker exec nginx nginx -s reload"
CERT_RELOAD_CMD="${CERT_RELOAD_CMD:-$DEFAULT_CERT_RELOAD_CMD}"
NGINX_DOCKER_NETWORK_MODE="${NGINX_DOCKER_NETWORK_MODE:-}"

RUN_GUIDED=0
COPY_SELFSIGNED_TO_WWWSSL=1
FORCE_SELF_SIGNED=0
FORCE_REPLACE_NGINX=0
NO_REPLACE_NGINX=0
CONFIGURE_NGINX_LOGROTATE=1
NGINX_LOGROTATE_FILE="/etc/logrotate.d/nginx"
FAILURES=()

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

require_direct_root_user() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "必须直接以 root 用户运行此脚本。"
  fi

  if [[ -n "${SUDO_UID:-}" && "${SUDO_UID}" != "0" ]]; then
    die "必须直接以 root 用户运行此脚本；不支持普通用户通过 sudo 执行。"
  fi

  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    die "必须直接以 root 用户运行此脚本；不支持普通用户通过 sudo 执行。"
  fi

  if [[ "$(id -un 2>/dev/null)" != "root" ]]; then
    die "必须直接以 root 用户运行此脚本。"
  fi
}

usage() {
  cat <<EOF
用法: bash ${SCRIPT_NAME} [选项]

注意:
  - 必须直接以 root 用户运行此脚本
  - 不支持普通用户通过 sudo 执行

不带参数:
  - 打开数字交互菜单
  - 选项 11 打开 fail2ban-manager.sh 管理面板
  - 选项 12 打开 ipv6-manager.sh 管理面板
  - 会将 subscripts 目录中的子脚本同步为主脚本内嵌的最新版本

任务选项:
  --guided                   引导式一键配置（询问参数后执行）
  --baseline                 执行基础配置（Fail2ban + TCP 优化）
  --all                      执行全部内置配置任务
  --with-fail2ban            安装并配置 Fail2ban
  --with-tcp                 通过 tcpx.sh 执行 TCP 优化
  --check-ipv6               检测 IPv6 支持并提示（不运行 ipv6-manager.sh）
  --with-docker              安装 Docker
  --with-acme                安装 acme.sh
  --repair-cf-credentials    核对并迁移指定域名已有证书的 Cloudflare 凭据
  --issue-cert               通过 Cloudflare DNS 申请泛域名证书
  --self-signed              在 /root/cert 生成自签证书（已有有效证书时复用，默认复制到 /www/ssl/selfsigned.*）
  --force-self-signed        强制重新生成自签证书（用于主动轮换）
  --nginx-dirs               初始化 Nginx 目录并补齐缺失模板，保留已有配置和站点
  --with-nginx-docker        使用 Docker Compose 部署 Nginx
  --nginx-bridge-network     部署 Nginx 时使用 bridge 网络（默认）
  --nginx-host-network       部署 Nginx 时使用 host 网络
  --force-replace-nginx      部署 Nginx 时强制替换同名容器 nginx
  --no-replace-nginx         部署 Nginx 时不替换同名容器（默认）
  --nginx-logrotate          部署 Nginx 时配置日志自动轮转（默认: 每周或满 100M 切分，保留 365 天）
  --no-nginx-logrotate       部署 Nginx 时不配置日志自动轮转
  --with-ssh-key-login       配置 SSH 密钥登录
  --install-issued-cert      安装已申请的域名证书到 /www/ssl 并执行 reloadcmd
  --no-copy-selfsigned       自签证书只生成在 /root/cert，不复制到 /www/ssl
  --copy-selfsigned          自签证书生成后复制到 /www/ssl（默认）

参数:
  --ssh-port <port>          SSH 端口（默认: 自动探测，失败时回退 22）
  --allow-ip "<cidr...>"     Fail2ban 额外白名单网段
  --ssh-key-name <name>      SSH 密钥文件名；可传 id_rsa、name 或 id_rsa_name（默认: id_rsa）
  --ssh-host-alias <alias>   本地 SSH config 的 Host 别名（默认: 自动使用 <公网IPv4>-<name>，失败时回退 my-server）
  --ssh-server-ip <ip>       服务器公网 IP（必须为合法公网 IPv4）
  --acme-email <email>       acme.sh 邮箱（默认: xxx@xxx.com）
  --domain <domain>          根域名（默认: example.com）
  --cf-token <token>         Cloudflare API Token
  --cf-account-id <id>       Cloudflare Account ID
  --selfsigned-cn <cn>       自签证书 CN（默认: fake.local）
  --cert-domain <domain>     安装证书时使用的域名（默认: 优先使用已签发/当前 DOMAIN）
  --cert-key-file <path>     安装证书时的 --key-file 输出路径
  --cert-fullchain-file <p>  安装证书时的 --fullchain-file 输出路径
  --cert-reloadcmd <cmd>     nginx 容器运行时的重载命令（默认: docker exec nginx nginx -s reload）
  -h, --help                 显示此帮助
EOF
}

pause_return() {
  echo ""
  read -r -p "按回车继续..." _
}

clear_screen() {
  if command -v clear >/dev/null 2>&1; then
    clear
  fi
}

backup_file_if_exists() {
  local file="$1"
  local backup_path=""
  if [[ -f "$file" ]]; then
    backup_path="$(mktemp "${file}.bak.${TIMESTAMP}.XXXXXX")" || return 1
    if ! cp -p -- "$file" "$backup_path"; then
      rm -f -- "$backup_path"
      return 1
    fi
    log "已备份 ${file} -> ${backup_path}"
  fi
  if [[ -n "${2:-}" ]]; then
    printf -v "$2" '%s' "$backup_path"
  fi
}

reset_task_flags() {
  RUN_FAIL2BAN=0
  RUN_TCP_TUNING=0
  RUN_IPV6_CHECK=0
  RUN_DOCKER=0
  RUN_ACME=0
  RUN_CF_CERT=0
  RUN_CF_REPAIR=0
  RUN_SELF_SIGNED=0
  RUN_NGINX_DIRS=0
  RUN_NGINX_DOCKER=0
  RUN_SSH_KEY_LOGIN=0
  RUN_INSTALL_CERT=0
}

any_task_selected() {
  if [[ "${RUN_FAIL2BAN}" -eq 1 || "${RUN_TCP_TUNING}" -eq 1 || "${RUN_IPV6_CHECK}" -eq 1 || \
        "${RUN_DOCKER}" -eq 1 || "${RUN_ACME}" -eq 1 || "${RUN_CF_CERT}" -eq 1 || "${RUN_CF_REPAIR}" -eq 1 || \
        "${RUN_SELF_SIGNED}" -eq 1 || "${RUN_NGINX_DIRS}" -eq 1 || \
        "${RUN_NGINX_DOCKER}" -eq 1 || "${RUN_SSH_KEY_LOGIN}" -eq 1 || \
        "${RUN_INSTALL_CERT}" -eq 1 ]]; then
    return 0
  fi
  return 1
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    warn "请直接使用 root 用户运行。"
    return 1
  fi
  return 0
}

detect_pkg_manager() {
  if [[ -n "${PKG_MANAGER}" ]]; then
    return 0
  fi

  if command -v apt-get >/dev/null 2>&1; then
    PKG_MANAGER="apt"
  elif command -v dnf >/dev/null 2>&1; then
    PKG_MANAGER="dnf"
  elif command -v yum >/dev/null 2>&1; then
    PKG_MANAGER="yum"
  else
    warn "不支持的包管理器，需为 apt/dnf/yum。"
    return 1
  fi

  log "检测到包管理器: ${PKG_MANAGER}"
  return 0
}

install_packages() {
  local pkgs=("$@")
  case "${PKG_MANAGER}" in
    apt)
      if [[ "${APT_UPDATED}" -eq 0 ]]; then
        apt-get -o DPkg::Lock::Timeout="${APT_LOCK_TIMEOUT}" update -y || return 1
        APT_UPDATED=1
      fi
      DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout="${APT_LOCK_TIMEOUT}" install -y "${pkgs[@]}" || return 1
      ;;
    dnf)
      dnf install -y "${pkgs[@]}" || return 1
      ;;
    yum)
      yum install -y "${pkgs[@]}" || return 1
      ;;
    *)
      warn "install_packages() 在 detect_pkg_manager() 之前被调用。"
      return 1
      ;;
  esac
  return 0
}

find_sshd_bin() {
  local candidate=""

  for candidate in "$(command -v sshd 2>/dev/null)" /usr/sbin/sshd /usr/local/sbin/sshd /sbin/sshd; do
    if [[ -n "${candidate}" && -x "${candidate}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done

  return 1
}

detect_sshd_port_from_file() {
  if [[ ! -f "${SSHD_CONFIG}" ]]; then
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
  ' "${SSHD_CONFIG}"
}

detect_sshd_socket_ports() {
  local unit listeners ports=""
  command -v systemctl >/dev/null 2>&1 || return 1
  for unit in ssh.socket sshd.socket; do
    systemctl is-active --quiet "$unit" 2>/dev/null || continue
    listeners="$(systemctl show "$unit" --property=Listen --value 2>/dev/null)" || return 2
    ports="$(printf '%s\n' "$listeners" | grep -oE '[^[:space:]]+ \(Stream\)' |
      sed -E 's/ \(Stream\)//; s/.*://' | awk '/^[0-9]+$/ && $1>0 && $1<65536' | sort -nu | paste -sd, -)"
    if [[ -z "$ports" ]]; then
      warn "活动 SSH socket 的监听端口无法解析，请显式传入 --ssh-port。"
      return 2
    fi
    printf '%s' "$ports"
    return 0
  done
  return 1
}

detect_sshd_port() {
  local sshd_bin="" ssh_port="" socket_rc=0
  if [[ "${SSH_PORT_EXPLICIT}" -eq 1 ]]; then
    [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && ((10#$SSH_PORT > 0 && 10#$SSH_PORT < 65536)) || return 1
    printf '%s' "$SSH_PORT"
    return 0
  fi
  ssh_port="$(detect_sshd_socket_ports)" && { printf '%s' "$ssh_port"; return 0; }
  socket_rc=$?
  [[ "$socket_rc" -eq 2 ]] && return 1
  if sshd_bin="$(find_sshd_bin 2>/dev/null)"; then
    ssh_port="$("${sshd_bin}" -T -f "$SSHD_CONFIG" 2>/dev/null | awk '$1=="port"{print $2}' | sort -nu | paste -sd, -)"
    if [[ -n "$ssh_port" ]]; then
      printf '%s' "$ssh_port"
      return 0
    fi
    warn "sshd -T 失败，请检查 Include 配置或显式传入 --ssh-port。"
    return 1
  fi
  if grep -Eiq '^[[:space:]]*Include[[:space:]]' "$SSHD_CONFIG" 2>/dev/null; then
    warn "缺少 sshd，无法解析 Include；请显式传入 --ssh-port。"
    return 1
  fi
  ssh_port="$(detect_sshd_port_from_file 2>/dev/null || true)"
  printf '%s' "${ssh_port:-22}"
}

detect_sshd_systemd_unit() {
  local unit=""
  local load_state=""
  local fragment_path=""
  local unit_path=""

  for unit in ssh.service sshd.service; do
    if command -v systemctl >/dev/null 2>&1; then
      load_state="$(systemctl show -p LoadState --value "${unit}" 2>/dev/null | tr -d '\r')"
      fragment_path="$(systemctl show -p FragmentPath --value "${unit}" 2>/dev/null | tr -d '\r')"
      if [[ "${load_state}" == "loaded" && -n "${fragment_path}" && "${fragment_path}" != "n/a" ]]; then
        printf '%s' "${unit}"
        return 0
      fi
    fi

    for unit_path in \
      "/etc/systemd/system/${unit}" \
      "/run/systemd/system/${unit}" \
      "/lib/systemd/system/${unit}" \
      "/usr/lib/systemd/system/${unit}"
    do
      if [[ -f "${unit_path}" ]]; then
        printf '%s' "${unit}"
        return 0
      fi
    done
  done

  return 1
}

require_systemd_for_fail2ban() {
  if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
    warn "Fail2ban 当前仅支持 systemd 服务器。"
    return 1
  fi
  return 0
}

write_default_fail2ban_manager() {
  local target_path="${1:-${FAIL2BAN_MANAGER_SCRIPT}}"

  cat > "${target_path}" <<'__FAIL2BAN_MANAGER__'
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
__FAIL2BAN_MANAGER__
  chmod +x "${target_path}" || return 1
  return 0
}
write_default_ipv6_manager() {
  local target_path="${1:-${IPV6_MANAGER_SCRIPT}}"

  cat > "${target_path}" <<'__IPV6_MANAGER__'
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
__IPV6_MANAGER__
  chmod +x "${target_path}" || return 1
  return 0
}
write_default_ssh_key_login() {
  local target_path="${1:-${SSH_KEY_LOGIN_SCRIPT}}"

  cat > "${target_path}" <<'__SSH_KEY_LOGIN__'
#!/usr/bin/env bash
set -uo pipefail

SCRIPT_NAME="$(basename "$0")"
TIMESTAMP="$(date +%Y%m%d%H%M%S)"
SSHD_CONFIG="/etc/ssh/sshd_config"
DEFAULT_SSH_SERVER_IP="服务器公网IP"
DEFAULT_SSH_HOST_ALIAS="my-server"

SSH_PORT="${SSH_PORT:-22}"
SSH_KEY_NAME="${SSH_KEY_NAME:-id_rsa}"
SSH_HOST_ALIAS="${SSH_HOST_ALIAS:-}"
SSH_SERVER_IP="${SSH_SERVER_IP:-${DEFAULT_SSH_SERVER_IP}}"
SSH_KEY_SHORT_NAME=""
PARSED_ANY_ARG=0
SSH_PORT_EXPLICIT=0

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<EOF
用法: bash ${SCRIPT_NAME} [选项]

选项:
  --ssh-port <port>          SSH 端口（默认: 自动探测，失败时回退 22）
  --ssh-key-name <name>      SSH 密钥文件名；可传 id_rsa、name 或 id_rsa_name（默认: id_rsa）
  --ssh-host-alias <alias>   本地 SSH config 的 Host 别名（默认: 自动使用 <公网IPv4>-<name>，失败时回退 my-server）
  --ssh-server-ip <ip>       服务器公网 IP（必须为合法公网 IPv4）
  -h, --help                 显示此帮助
EOF
}

prompt_with_default() {
  local prompt="$1"
  local default_value="$2"
  local input=""

  read -r -p "${prompt} [${default_value}]: " input
  if [[ -z "${input}" ]]; then
    printf '%s' "${default_value}"
  else
    printf '%s' "${input}"
  fi
}

normalize_ssh_key_name() {
  if [[ -z "${SSH_KEY_NAME// }" ]]; then
    die "密钥文件名不能为空。"
  fi

  if [[ "${SSH_KEY_NAME}" == "id_rsa" ]]; then
    SSH_KEY_SHORT_NAME=""
  elif [[ "${SSH_KEY_NAME}" == id_rsa_* ]]; then
    SSH_KEY_SHORT_NAME="${SSH_KEY_NAME#id_rsa_}"
  else
    SSH_KEY_SHORT_NAME="${SSH_KEY_NAME}"
    SSH_KEY_NAME="id_rsa_${SSH_KEY_NAME}"
  fi

  if [[ "${SSH_KEY_NAME}" != "id_rsa" && -z "${SSH_KEY_SHORT_NAME// }" ]]; then
    die "密钥文件名不能为空。"
  fi
}

build_default_ssh_host_alias() {
  if [[ -z "${SSH_KEY_SHORT_NAME// }" ]]; then
    return 1
  fi

  if ! is_public_ipv4 "${SSH_SERVER_IP}"; then
    return 1
  fi

  printf '%s-%s' "${SSH_SERVER_IP}" "${SSH_KEY_SHORT_NAME}"
}

ensure_ssh_host_alias_default() {
  local derived_alias=""

  if [[ -n "${SSH_HOST_ALIAS// }" ]]; then
    return 0
  fi

  derived_alias="$(build_default_ssh_host_alias || true)"
  if [[ -n "${derived_alias}" ]]; then
    SSH_HOST_ALIAS="${derived_alias}"
    return 0
  fi

  SSH_HOST_ALIAS="${DEFAULT_SSH_HOST_ALIAS}"
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "请使用 root 权限运行（或使用 sudo）。"
  fi
}

is_ipv4() {
  local ip="$1"
  local octet=""
  local -a octets=()
  local IFS='.'

  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r -a octets <<< "${ip}"
  for octet in "${octets[@]}"; do
    [[ -n "${octet}" ]] || return 1
    (( octet >= 0 && octet <= 255 )) || return 1
  done
  return 0
}

is_public_ipv4() {
  local ip="$1"
  local -a octets=()
  local first=0
  local second=0
  local third=0
  local IFS='.'

  is_ipv4 "${ip}" || return 1
  read -r -a octets <<< "${ip}"
  first="${octets[0]}"
  second="${octets[1]}"
  third="${octets[2]}"

  if (( first == 0 || first == 10 || first == 127 || first >= 224 )); then
    return 1
  fi
  if (( first == 169 && second == 254 )); then
    return 1
  fi
  if (( first == 172 && second >= 16 && second <= 31 )); then
    return 1
  fi
  if (( first == 192 && second == 168 )); then
    return 1
  fi
  if (( first == 100 && second >= 64 && second <= 127 )); then
    return 1
  fi
  if (( first == 198 && (second == 18 || second == 19) )); then
    return 1
  fi
  if (( first == 192 && second == 0 && third == 2 )); then
    return 1
  fi
  if (( first == 198 && second == 51 && third == 100 )); then
    return 1
  fi
  if (( first == 203 && second == 0 && third == 113 )); then
    return 1
  fi

  return 0
}

fetch_public_ipv4_via_http() {
  local candidate=""
  local url=""

  if command -v curl >/dev/null 2>&1; then
    for url in \
      "https://api.ipify.org" \
      "https://checkip.amazonaws.com" \
      "https://ifconfig.me/ip" \
      "https://api.ident.me" \
      "https://ipv4.icanhazip.com"
    do
      candidate="$(curl -4fsS --max-time 5 "${url}" 2>/dev/null | tr -d '\r' | awk 'NF { print $1; exit }')"
      if is_public_ipv4 "${candidate}"; then
        printf '%s' "${candidate}"
        return 0
      fi
    done
  fi

  if command -v wget >/dev/null 2>&1; then
    for url in \
      "https://api.ipify.org" \
      "https://checkip.amazonaws.com" \
      "https://ifconfig.me/ip" \
      "https://api.ident.me" \
      "https://ipv4.icanhazip.com"
    do
      candidate="$(wget -4 -qO- --timeout=5 "${url}" 2>/dev/null | tr -d '\r' | awk 'NF { print $1; exit }')"
      if is_public_ipv4 "${candidate}"; then
        printf '%s' "${candidate}"
        return 0
      fi
    done
  fi

  return 1
}

detect_public_ipv4() {
  local candidate=""

  candidate="$(fetch_public_ipv4_via_http || true)"
  if is_public_ipv4 "${candidate}"; then
    printf '%s' "${candidate}"
    return 0
  fi

  if command -v ip >/dev/null 2>&1; then
    candidate="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}')"
    if is_public_ipv4 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi

    candidate="$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4, parts, "/"); print parts[1]; exit}')"
    if is_public_ipv4 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi
  fi

  if command -v hostname >/dev/null 2>&1; then
    candidate="$(hostname -I 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}$/) {print $i; exit}}')"
    if is_public_ipv4 "${candidate}"; then
      printf '%s' "${candidate}"
      return 0
    fi
  fi

  return 1
}

resolve_ssh_server_ip() {
  local detected_ip=""
  local input=""

  if [[ -n "${SSH_SERVER_IP// }" && "${SSH_SERVER_IP}" != "${DEFAULT_SSH_SERVER_IP}" ]]; then
    if ! is_public_ipv4 "${SSH_SERVER_IP}"; then
      die "--ssh-server-ip 必须是合法公网 IPv4，当前值: ${SSH_SERVER_IP}"
    fi
    return 0
  fi

  detected_ip="$(detect_public_ipv4 || true)"
  if is_public_ipv4 "${detected_ip}"; then
    SSH_SERVER_IP="${detected_ip}"
    log "已自动检测到公网 IPv4: ${SSH_SERVER_IP}"
    return 0
  fi

  if [[ -t 0 ]]; then
    while true; do
      input="$(prompt_with_default "未能自动检测到公网 IPv4，请输入服务器公网 IP" "${DEFAULT_SSH_SERVER_IP}")"
      if [[ "${input}" == "${DEFAULT_SSH_SERVER_IP}" ]]; then
        SSH_SERVER_IP="${DEFAULT_SSH_SERVER_IP}"
        return 0
      fi
      if is_public_ipv4 "${input}"; then
        SSH_SERVER_IP="${input}"
        return 0
      fi
      warn "输入值不是合法公网 IPv4，请重新输入。"
    done
  else
    SSH_SERVER_IP="${DEFAULT_SSH_SERVER_IP}"
    warn "未能自动检测到公网 IPv4，已回退为占位值 ${DEFAULT_SSH_SERVER_IP}。"
  fi
}

find_sshd_bin() {
  local candidate=""

  for candidate in "$(command -v sshd 2>/dev/null)" /usr/sbin/sshd /usr/local/sbin/sshd /sbin/sshd; do
    if [[ -n "${candidate}" && -x "${candidate}" ]]; then
      printf '%s' "${candidate}"
      return 0
    fi
  done

  return 1
}

detect_sshd_port_from_file() {
  if [[ ! -f "${SSHD_CONFIG}" ]]; then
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
  ' "${SSHD_CONFIG}"
}

detect_sshd_socket_ports() {
  local unit listeners ports=""
  command -v systemctl >/dev/null 2>&1 || return 1
  for unit in ssh.socket sshd.socket; do
    systemctl is-active --quiet "$unit" 2>/dev/null || continue
    listeners="$(systemctl show "$unit" --property=Listen --value 2>/dev/null)" || return 2
    ports="$(printf '%s\n' "$listeners" | grep -oE '[^[:space:]]+ \(Stream\)' |
      sed -E 's/ \(Stream\)//; s/.*://' | awk '/^[0-9]+$/ && $1>0 && $1<65536' | sort -nu | paste -sd, -)"
    if [[ -z "$ports" ]]; then
      warn "活动 SSH socket 的监听端口无法解析，请显式传入 --ssh-port。"
      return 2
    fi
    printf '%s' "$ports"
    return 0
  done
  return 1
}

detect_sshd_port() {
  local sshd_bin=""
  local ssh_port="" socket_rc=0
  ssh_port="$(detect_sshd_socket_ports)" && { printf '%s' "${ssh_port%%,*}"; return 0; }
  socket_rc=$?
  [[ "$socket_rc" -eq 2 ]] && return 1

  if sshd_bin="$(find_sshd_bin 2>/dev/null)"; then
    ssh_port="$("${sshd_bin}" -T -f "$SSHD_CONFIG" 2>/dev/null | awk '$1=="port"{print $2; exit}')"
    if [[ -n "${ssh_port}" ]]; then
      printf '%s' "${ssh_port}"
      return 0
    fi
  fi

  detect_sshd_port_from_file
}

resolve_ssh_port() {
  local detected_port=""

  if [[ "${SSH_PORT_EXPLICIT}" -eq 1 ]]; then
    return 0
  fi

  detected_port="$(detect_sshd_port 2>/dev/null || true)"
  if [[ -n "${detected_port}" ]]; then
    SSH_PORT="${detected_port}"
    log "已自动检测到 SSH 端口: ${SSH_PORT}"
    return 0
  fi

  SSH_PORT="22"
  warn "未能自动检测到 SSH 端口，已回退为 22。"
}

backup_file() {
  local file="$1"
  local backup_path=""
  backup_path="$(mktemp "${file}.bak.${TIMESTAMP}.XXXXXX")" || return 1

  cp -p "${file}" "${backup_path}" || return 1
  printf '%s' "${backup_path}"
}

get_pubkey_auth_status_from_file() {
  if [[ ! -f "${SSHD_CONFIG}" ]]; then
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
      if (tolower(parts[1]) == "pubkeyauthentication" && parts[2] != "") {
        value=tolower(parts[2])
      }
    }
    END {
      if (value != "") {
        print value
      } else {
        exit 1
      }
    }
  ' "${SSHD_CONFIG}"
}

get_pubkey_auth_status() {
  local sshd_bin=""
  local status=""

  if sshd_bin="$(find_sshd_bin 2>/dev/null)"; then
    status="$("${sshd_bin}" -T -f "$SSHD_CONFIG" 2>/dev/null | awk '$1=="pubkeyauthentication"{print tolower($2); exit}')"
    if [[ -n "${status}" ]]; then
      printf '%s' "${status}"
      return 0
    fi
  fi

  get_pubkey_auth_status_from_file
}

write_pubkey_auth_to_sshd_config() {
  local temp_file="${SSHD_CONFIG}.tmp.${TIMESTAMP}"

  awk '
    BEGIN {
      inserted=0
    }
    {
      line=$0
      trimmed=line
      sub(/^[[:space:]]+/, "", trimmed)
      lower=tolower(trimmed)

      if (!inserted && lower ~ /^match[[:space:]]+/) {
        print "PubkeyAuthentication yes"
        print ""
        inserted=1
      }

      if (!inserted && lower ~ /^#?[[:space:]]*pubkeyauthentication[[:space:]]+/) {
        next
      }

      print line
    }
    END {
      if (!inserted) {
        print "PubkeyAuthentication yes"
      }
    }
  ' "${SSHD_CONFIG}" > "${temp_file}" || return 1

  mv "${temp_file}" "${SSHD_CONFIG}" || return 1
}

validate_sshd_config() {
  local sshd_bin=""

  if ! sshd_bin="$(find_sshd_bin 2>/dev/null)"; then
    warn "未找到 sshd，可继续执行，但无法校验 SSH 配置语法。"
    return 0
  fi

  "${sshd_bin}" -t -f "${SSHD_CONFIG}" >/dev/null 2>&1
}

reload_sshd_service() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl reload sshd >/dev/null 2>&1; then
      log "已执行: systemctl reload sshd"
      return 0
    fi
    if systemctl reload ssh >/dev/null 2>&1; then
      log "已执行: systemctl reload ssh"
      return 0
    fi
    if systemctl restart sshd >/dev/null 2>&1; then
      log "已执行: systemctl restart sshd"
      return 0
    fi
    if systemctl restart ssh >/dev/null 2>&1; then
      log "已执行: systemctl restart ssh"
      return 0
    fi
  fi

  if command -v service >/dev/null 2>&1; then
    if service sshd reload >/dev/null 2>&1; then
      log "已执行: service sshd reload"
      return 0
    fi
    if service ssh reload >/dev/null 2>&1; then
      log "已执行: service ssh reload"
      return 0
    fi
    if service sshd restart >/dev/null 2>&1; then
      log "已执行: service sshd restart"
      return 0
    fi
    if service ssh restart >/dev/null 2>&1; then
      log "已执行: service ssh restart"
      return 0
    fi
  fi

  warn "已写入 PubkeyAuthentication yes，但未能自动重载 SSH 服务，请手动重载 sshd/ssh。"
  return 0
}

ensure_pubkey_authentication_enabled() {
  local current_status=""
  local backup_path=""

  current_status="$(get_pubkey_auth_status 2>/dev/null || true)"
  if [[ "${current_status}" == "yes" ]]; then
    log "检测到 PubkeyAuthentication 已开启。"
    return 0
  fi

  if [[ ! -f "${SSHD_CONFIG}" ]]; then
    die "未找到 ${SSHD_CONFIG}，无法自动开启 PubkeyAuthentication。"
  fi

  backup_path="$(backup_file "${SSHD_CONFIG}")" || die "备份 ${SSHD_CONFIG} 失败。"
  log "检测到 PubkeyAuthentication 当前值为 ${current_status:-unknown}，已备份配置到 ${backup_path}。"

  write_pubkey_auth_to_sshd_config || die "写入 PubkeyAuthentication yes 失败。"

  if ! validate_sshd_config; then
    cp -a "${backup_path}" "${SSHD_CONFIG}" || true
    die "sshd 配置校验失败，已恢复原配置。"
  fi

  reload_sshd_service || return 1
  current_status="$(get_pubkey_auth_status 2>/dev/null || true)"
  if [[ "${current_status}" != "yes" ]]; then
    die "已尝试开启 PubkeyAuthentication，但最终生效值仍为 ${current_status:-unknown}。请检查其他 sshd 配置文件（如 Include / sshd_config.d）。"
  fi
  log "PubkeyAuthentication 不是 yes，已自动开启。"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    PARSED_ANY_ARG=1
    case "$1" in
      --ssh-port)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-port"
        SSH_PORT="$2"
        SSH_PORT_EXPLICIT=1
        shift 2
        ;;
      --ssh-key-name)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-key-name"
        SSH_KEY_NAME="$2"
        shift 2
        ;;
      --ssh-host-alias)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-host-alias"
        SSH_HOST_ALIAS="$2"
        shift 2
        ;;
      --ssh-server-ip)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-server-ip"
        SSH_SERVER_IP="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "未知选项: $1"
        ;;
    esac
  done
}

should_prompt_inputs() {
  [[ "${PARSED_ANY_ARG}" -eq 0 ]]
}

prompt_ssh_key_name() {
  local input=""

  read -r -p "密钥文件名（回车使用默认值 ${SSH_KEY_NAME}）: " input
  if [[ -z "${input}" ]]; then
    printf '%s' "${SSH_KEY_NAME}"
  else
    printf '%s' "${input}"
  fi
}

collect_ssh_key_inputs() {
  SSH_KEY_NAME="$(prompt_ssh_key_name)"
  normalize_ssh_key_name
  if [[ -z "${SSH_HOST_ALIAS// }" ]]; then
    ensure_ssh_host_alias_default
  fi
  SSH_HOST_ALIAS="$(prompt_with_default "本地 SSH Host 别名" "${SSH_HOST_ALIAS}")"
}

print_ssh_client_tips() {
  local ssh_command=""
  local key_file_path=""
  key_file_path="~/.ssh/${SSH_KEY_NAME}"

  echo ""
  echo "下一步提示："
  echo "将私钥 ${SSH_KEY_NAME} 放到本地机器的 ~/.ssh 目录。"
  echo ""

  ssh_command="ssh"
  if [[ "${SSH_KEY_NAME}" != "id_rsa" ]]; then
    ssh_command+=" -i ${key_file_path}"
  fi
  if [[ "${SSH_PORT}" != "22" ]]; then
    ssh_command+=" -p ${SSH_PORT}"
  fi
  ssh_command+=" root@${SSH_SERVER_IP}"

  echo "可直接使用以下命令连接服务器："
  echo "${ssh_command}"
  echo ""
  echo "如需使用 SSH Host 别名，再在 ~/.ssh/config 文件末尾添加以下配置："
  cat <<EOF
Host ${SSH_HOST_ALIAS}
  HostName ${SSH_SERVER_IP}
  Port ${SSH_PORT}
  User root
  IdentityFile ${key_file_path}
EOF
}

merge_authorized_key() (
  umask 077
  local target="$1" pub="$2" temp line fingerprint backup
  [[ ! -L "$target" ]] || { warn "authorized_keys 为符号链接，请人工核对。"; return 1; }
  fingerprint="$(ssh-keygen -lf "$pub" 2>/dev/null | awk '{print $2}')" || return 1
  [[ -n "$fingerprint" && "$fingerprint" != *$'\n'* ]] || return 1
  if [[ -f "$target" ]] && ssh-keygen -lf "$target" 2>/dev/null | awk -v fp="$fingerprint" '$2 == fp { found=1 } END { exit !found }'; then
    chmod 600 "$target" || return 1
    log "authorized_keys 中已存在该公钥，跳过追加。"
    return 0
  fi
  temp="$(mktemp "${target}.tmp.XXXXXX")" || return 1
  trap 'rm -f -- "$temp"' EXIT
  if [[ -f "$target" ]]; then
    backup="$(backup_file "$target")" || return 1
    chmod 600 "$backup" || return 1
    cat "$target" > "$temp" || return 1
    if [[ -s "$target" && -n "$(tail -c 1 "$target")" ]]; then
      printf '\n' >> "$temp" || return 1
    fi
  fi
  cat "$pub" >> "$temp" || return 1
  printf '\n' >> "$temp" || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    ssh-keygen -lf /dev/stdin <<< "$line" >/dev/null 2>&1 || {
      warn "合并后的 authorized_keys 含无效公钥，保留原文件。"; return 1;
    }
  done < "$temp"
  chmod 600 "$temp" || return 1
  mv -f -- "$temp" "$target" || return 1
  log "公钥已安全合并到 ${target}"
)

configure_ssh_key_login() {
  local ssh_dir=""
  local key_path=""
  local pub_path=""

  if [[ -z "${SSH_KEY_NAME// }" ]]; then
    die "密钥文件名不能为空。"
  fi

  ssh_dir="${HOME}/.ssh"
  key_path="${ssh_dir}/${SSH_KEY_NAME}"
  pub_path="${key_path}.pub"

  mkdir -p "${ssh_dir}" || return 1
  chmod 700 "${ssh_dir}" || true

  if [[ -f "${key_path}" ]]; then
    warn "检测到密钥已存在: ${key_path}。将复用现有密钥。"
    if [[ ! -f "${pub_path}" ]]; then
      log "检测到私钥存在但公钥缺失，正在重新导出公钥..."
      ssh-keygen -y -f "${key_path}" > "${pub_path}" || die "根据现有私钥导出公钥失败: ${key_path}"
      chmod 644 "${pub_path}" || true
    fi
  elif [[ -f "${pub_path}" ]]; then
    die "检测到仅有公钥文件 ${pub_path}，缺少私钥 ${key_path}，无法继续。请恢复私钥或删除现有公钥后重试。"
  else
    ssh-keygen -t rsa -b 4096 -f "${key_path}" -N "" || return 1
  fi

  if [[ ! -f "${pub_path}" ]]; then
    die "公钥不存在: ${pub_path}"
  fi

  chmod 600 "${key_path}" || true
  merge_authorized_key "${ssh_dir}/authorized_keys" "$pub_path" || return 1

  print_ssh_client_tips
}

main() {
  require_root
  parse_args "$@"
  normalize_ssh_key_name
  resolve_ssh_port
  resolve_ssh_server_ip

  if should_prompt_inputs; then
    if [[ -t 0 ]]; then
      collect_ssh_key_inputs
    else
      die "缺少 SSH 密钥参数，且当前不是交互终端。请显式传入 --ssh-key-name；如需自定义别名再传 --ssh-host-alias，如需覆盖自动检测结果再传 --ssh-server-ip。"
    fi
  else
    ensure_ssh_host_alias_default
  fi

  ensure_pubkey_authentication_enabled
  configure_ssh_key_login
}

main "$@"
__SSH_KEY_LOGIN__
  chmod +x "${target_path}" || return 1
  return 0
}
sync_embedded_script() {
  local target_path="$1"
  local script_label="$2"
  local writer_function="$3"
  local tmp_file=""
  local existed_before=0

  if [[ -f "${target_path}" ]]; then
    existed_before=1
  fi

  if command -v mktemp >/dev/null 2>&1; then
    tmp_file="$(mktemp "${SUBSCRIPTS_DIR}/.${script_label}.XXXXXX")" || {
      warn "创建临时脚本失败: ${script_label}"
      return 1
    }
  else
    tmp_file="${SUBSCRIPTS_DIR}/.${script_label}.tmp.$$"
    : > "${tmp_file}" || {
      warn "创建临时脚本失败: ${script_label}"
      return 1
    }
  fi

  if ! "${writer_function}" "${tmp_file}"; then
    rm -f "${tmp_file}" || true
    warn "写入临时脚本失败: ${script_label}"
    return 1
  fi

  if [[ -f "${target_path}" ]] && cmp -s "${target_path}" "${tmp_file}"; then
    rm -f "${tmp_file}" || true
    if [[ ! -x "${target_path}" ]]; then
      chmod +x "${target_path}" || warn "无法为 ${script_label} 设置执行权限。"
    fi
    return 0
  fi

  if ! mv -f "${tmp_file}" "${target_path}"; then
    rm -f "${tmp_file}" || true
    warn "同步脚本失败: ${script_label}"
    return 1
  fi

  chmod +x "${target_path}" || warn "无法为 ${script_label} 设置执行权限。"
  if [[ "${existed_before}" -eq 1 ]]; then
    log "已同步更新 ${script_label}"
  else
    log "已写入 ${script_label}"
  fi
  return 10
}
ensure_helper_scripts() {
  local synced_any=0
  local rc=0

  mkdir -p "${SUBSCRIPTS_DIR}" || {
    warn "创建 subscripts 目录失败: ${SUBSCRIPTS_DIR}"
    return 1
  }

  sync_embedded_script "${FAIL2BAN_MANAGER_SCRIPT}" "fail2ban-manager.sh" write_default_fail2ban_manager
  rc=$?
  if [[ "${rc}" -eq 10 ]]; then
    synced_any=1
  elif [[ "${rc}" -ne 0 ]]; then
    return 1
  fi

  sync_embedded_script "${IPV6_MANAGER_SCRIPT}" "ipv6-manager.sh" write_default_ipv6_manager
  rc=$?
  if [[ "${rc}" -eq 10 ]]; then
    synced_any=1
  elif [[ "${rc}" -ne 0 ]]; then
    return 1
  fi

  sync_embedded_script "${SSH_KEY_LOGIN_SCRIPT}" "ssh-key-login.sh" write_default_ssh_key_login
  rc=$?
  if [[ "${rc}" -eq 10 ]]; then
    synced_any=1
  elif [[ "${rc}" -ne 0 ]]; then
    return 1
  fi

  if [[ "${synced_any}" -eq 1 ]]; then
    log "subscripts 已与主脚本内嵌源码同步。"
  fi

  return 0
}

launch_child_script() {
  local script_path="$1"
  local script_label="$2"

  require_root || return 1
  ensure_helper_scripts || warn "辅助脚本同步失败，将尝试继续执行。"

  if [[ ! -f "${script_path}" ]]; then
    warn "未找到脚本 ${script_label}: ${script_path}"
    return 1
  fi

  log "开始运行 ${script_label}..."
  bash "${script_path}"
  return $?
}

run_fail2ban_manager_script() {
  launch_child_script "${FAIL2BAN_MANAGER_SCRIPT}" "fail2ban-manager.sh"
}

run_ipv6_manager_script() {
  launch_child_script "${IPV6_MANAGER_SCRIPT}" "ipv6-manager.sh"
}

check_ipv6_support_and_hint() {
  local has_global_ipv6=0
  local ipv6_kernel_enabled=0

  ensure_helper_scripts || warn "辅助脚本同步失败，仍继续进行 IPv6 检测。"

  if command -v ip >/dev/null 2>&1; then
    if ip -6 -o addr show scope global 2>/dev/null | grep -q 'inet6'; then
      has_global_ipv6=1
    fi
  fi

  if [[ -f /proc/net/if_inet6 ]]; then
    ipv6_kernel_enabled=1
  fi
  if command -v sysctl >/dev/null 2>&1; then
    if sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null | grep -qx '0'; then
      ipv6_kernel_enabled=1
    fi
  fi

  if [[ "${has_global_ipv6}" -eq 1 ]]; then
    log "检测结果: 当前机器已启用并分配了全局 IPv6。"
    log "已准备好 IPv6 管理脚本: ${IPV6_MANAGER_SCRIPT}"
    log "如需管理 IPv6，请手动运行: bash ${IPV6_MANAGER_SCRIPT}"
    return 0
  fi

  if [[ "${ipv6_kernel_enabled}" -eq 1 ]]; then
    warn "检测结果: 内核支持 IPv6，但暂未检测到全局 IPv6 地址。"
    log "已准备好 IPv6 管理脚本: ${IPV6_MANAGER_SCRIPT}"
    log "如后续开通 IPv6，可手动运行: bash ${IPV6_MANAGER_SCRIPT}"
    return 0
  fi

  warn "检测结果: 未检测到 IPv6 支持。"
  log "已准备好 IPv6 管理脚本: ${IPV6_MANAGER_SCRIPT}"
  log "后续若启用 IPv6，仍可手动运行该脚本进行管理。"
  return 0
}

ensure_fail2ban_installed() {
  if command -v fail2ban-client >/dev/null 2>&1; then
    return 0
  fi

  detect_pkg_manager || return 1
  case "${PKG_MANAGER}" in
    apt)
      install_packages fail2ban || return 1
      ;;
    dnf|yum)
      install_packages epel-release || true
      install_packages fail2ban || return 1
      ;;
    *)
      return 1
      ;;
  esac
  return 0
}

configure_fail2ban() {
  local ssh_port=""
  local ssh_unit=""
  local ignore_ips=""
  local jail_file=""

  require_root || return 1
  log "开始配置 Fail2ban..."

  require_systemd_for_fail2ban || return 1
  ensure_fail2ban_installed || return 1

  ssh_port="$(detect_sshd_port)" || return 1
  ssh_unit="$(detect_sshd_systemd_unit)" || {
    warn "未能识别当前 SSH 的 systemd unit（ssh.service / sshd.service）。"
    return 1
  }
  ignore_ips="127.0.0.1/8 ::1"
  if [[ -n "${ALLOW_IPS// }" ]]; then
    ignore_ips="${ignore_ips} ${ALLOW_IPS}"
  fi

  jail_file="/etc/fail2ban/jail.local"
  backup_file_if_exists "${jail_file}" || return 1

  cat >"${jail_file}" <<EOF
[DEFAULT]
bantime = 31536000
findtime = 600
maxretry = 5
bantime.increment = true
bantime.factor = 2
bantime.maxtime = 157680000
ignoreip = ${ignore_ips}

[sshd]
enabled = true
port = ${ssh_port}
filter = sshd
backend = systemd
journalmatch = _SYSTEMD_UNIT=${ssh_unit}
EOF

  if command -v fail2ban-client >/dev/null 2>&1; then
    fail2ban-client -t >/dev/null 2>&1 || {
      warn "Fail2ban 配置校验失败，请检查 ${jail_file}"
      return 1
    }
  fi

  systemctl enable --now fail2ban || return 1
  systemctl restart fail2ban || return 1

  if command -v fail2ban-client >/dev/null 2>&1; then
    local attempt=0

    while [[ "${attempt}" -lt 10 ]]; do
      if fail2ban-client ping >/dev/null 2>&1 && fail2ban-client status sshd >/dev/null 2>&1; then
        break
      fi
      sleep 1
      attempt=$((attempt + 1))
    done

    fail2ban-client status sshd || {
      warn "Fail2ban 未能成功启动 sshd jail，请检查 systemctl status fail2ban 和 journalctl -u fail2ban。"
      return 1
    }
  fi

  log "Fail2ban 配置完成。"
  return 0
}

apply_tcp_tuning() {
  require_root || return 1

  log "开始通过 tcpx.sh 执行 TCP 优化..."
  if ! command -v apt-get >/dev/null 2>&1; then
    warn "tcpx 流程需要 apt-get（仅支持 Debian/Ubuntu）。"
    return 1
  fi

  detect_pkg_manager || return 1
  install_packages ca-certificates wget || return 1
  update-ca-certificates || return 1

  wget -O /tmp/tcpx.sh "https://github.com/ylx2016/Linux-NetSpeed/raw/master/tcpx.sh" || return 1
  chmod +x /tmp/tcpx.sh || return 1

  log "即将启动 tcpx.sh，请在菜单中选择 BBR 原版内核 + FQ。"
  /tmp/tcpx.sh || return 1

  log "tcpx.sh 执行完成。"
  return 0
}

install_docker() {
  require_root || return 1

  log "开始安装 Docker..."
  if command -v docker >/dev/null 2>&1; then
    log "Docker 已安装，跳过。"
    return 0
  fi

  detect_pkg_manager || return 1
  install_packages curl ca-certificates || return 1
  curl -fsSL https://get.docker.com | sh || return 1

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now docker || return 1
  fi

  log "Docker 安装完成。"
  return 0
}

acme_installed() {
  if [[ -x "${HOME}/.acme.sh/acme.sh" ]]; then
    return 0
  fi
  if command -v acme.sh >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

get_acme_bin() {
  if [[ -x "${HOME}/.acme.sh/acme.sh" ]]; then
    printf '%s' "${HOME}/.acme.sh/acme.sh"
    return 0
  fi
  if command -v acme.sh >/dev/null 2>&1; then
    command -v acme.sh
    return 0
  fi
  return 1
}

is_placeholder_domain() {
  [[ "$1" == "example.com" ]]
}

validate_acme_email() {
  local email="$1"

  if [[ -z "${email// }" ]]; then
    warn "acme.sh 邮箱不能为空。"
    return 1
  fi
  if ! [[ "${email}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
    warn "acme.sh 邮箱格式无效: ${email}"
    return 1
  fi
  return 0
}

validate_domain_input() {
  local domain="$1"

  if [[ -z "${domain// }" ]]; then
    warn "域名不能为空。"
    return 1
  fi
  if is_placeholder_domain "${domain}"; then
    warn "域名仍是占位值 example.com，请替换成真实域名。"
    return 1
  fi
  if [[ "${domain}" =~ [[:space:]] ]]; then
    warn "域名不能包含空格: ${domain}"
    return 1
  fi
  return 0
}

get_existing_acme_cert_domains() {
  local acme_bin=""

  if ! acme_installed; then
    return 0
  fi

  acme_bin="$(get_acme_bin)" || return 0
  "${acme_bin}" --list 2>/dev/null \
    | awk 'NR>1 && NF {print $1}' \
    | sed '/^[[:space:]]*$/d' \
    | sort -u
  return 0
}

show_existing_acme_certificates() {
  local domains=()
  local idx=0

  mapfile -t domains < <(get_existing_acme_cert_domains)
  if [[ "${#domains[@]}" -eq 0 ]]; then
    warn "当前未检测到已申请的域名证书。"
    return 1
  fi

  echo "当前已申请的域名证书列表:"
  for idx in "${!domains[@]}"; do
    printf ' %2d. %s\n' "$((idx + 1))" "${domains[$idx]}"
  done
  return 0
}

select_acme_cert_domain() {
  local default_domain="${1:-}"
  local domains=()
  local choice=""
  local manual_input=""
  local idx=0

  mapfile -t domains < <(get_existing_acme_cert_domains)

  if [[ ! -t 0 ]]; then
    if [[ -n "${default_domain// }" ]]; then
      printf '%s' "${default_domain}"
      return 0
    fi
    if [[ "${#domains[@]}" -eq 1 ]]; then
      printf '%s' "${domains[0]}"
      return 0
    fi
    warn "非交互模式下无法选择证书域名，请通过 --cert-domain 指定。"
    return 1
  fi

  if [[ "${#domains[@]}" -gt 0 ]]; then
    echo "可选已申请域名证书:" >&2
    for idx in "${!domains[@]}"; do
      printf ' %2d. %s\n' "$((idx + 1))" "${domains[$idx]}" >&2
    done
    echo "  0. 手动输入其他域名" >&2
  fi

  while true; do
    if [[ "${#domains[@]}" -eq 0 ]]; then
      if [[ -n "${default_domain// }" ]]; then
        manual_input="$(prompt_with_default "证书域名" "${default_domain}")"
      else
        manual_input="$(prompt_optional "证书域名")"
      fi
      if [[ -n "${manual_input// }" ]]; then
        printf '%s' "${manual_input}"
        return 0
      fi
      echo "证书域名不能为空。" >&2
      continue
    fi

    if [[ -n "${default_domain// }" ]]; then
      if ! read -r -p "请选择证书序号（直接回车使用默认域名 ${default_domain}）: " choice; then
        warn "读取输入失败，请通过 --cert-domain 指定证书域名。"
        return 1
      fi
      if [[ -z "${choice// }" ]]; then
        printf '%s' "${default_domain}"
        return 0
      fi
    else
      if ! read -r -p "请选择证书序号: " choice; then
        warn "读取输入失败，请通过 --cert-domain 指定证书域名。"
        return 1
      fi
    fi

    if [[ "${choice}" == "0" ]]; then
      if [[ -n "${default_domain// }" ]]; then
        manual_input="$(prompt_with_default "证书域名" "${default_domain}")"
      else
        manual_input="$(prompt_optional "证书域名")"
      fi
      if [[ -n "${manual_input// }" ]]; then
        printf '%s' "${manual_input}"
        return 0
      fi
      echo "证书域名不能为空。" >&2
      continue
    fi

    if [[ "${choice}" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#domains[@]} )); then
      printf '%s' "${domains[$((choice - 1))]}"
      return 0
    fi

    echo "无效输入，请重试。" >&2
  done
}

collect_cert_install_inputs() {
  local default_domain="${1:-}"
  local default_key=""
  local default_fullchain=""

  if [[ -z "${default_domain// }" || "${default_domain}" == "example.com" ]]; then
    default_domain="${DOMAIN}"
  fi
  if [[ "${default_domain}" == "example.com" ]]; then
    default_domain=""
  fi

  CERT_INSTALL_DOMAIN="$(select_acme_cert_domain "${default_domain}")" || return 1
  if [[ -z "${CERT_INSTALL_DOMAIN// }" ]]; then
    warn "证书域名不能为空。"
    return 1
  fi

  default_key="/www/ssl/${CERT_INSTALL_DOMAIN}.key.pem"
  default_fullchain="/www/ssl/${CERT_INSTALL_DOMAIN}.cert.pem"
  CERT_INSTALL_KEY_FILE="$(prompt_with_default "私钥输出路径（--key-file）" "${default_key}")"
  CERT_INSTALL_FULLCHAIN_FILE="$(prompt_with_default "证书输出路径（--fullchain-file）" "${default_fullchain}")"
  if nginx_container_running; then
    CERT_RELOAD_CMD="$(prompt_with_default "重载命令（--reloadcmd）" "${CERT_RELOAD_CMD}")"
  fi
  return 0
}

install_acme() {
  local acme_bin=""

  require_root || return 1

  log "开始安装 acme.sh..."
  if acme_installed; then
    log "acme.sh 已安装，跳过安装。"
    acme_bin="$(get_acme_bin)" || return 1
    if [[ -n "${acme_bin// }" ]]; then
      ln -sf "${acme_bin}" /usr/local/bin/acme.sh || true
    fi
    log "acme.sh 已就绪。"
    return 0
  fi

  if [[ -z "${ACME_EMAIL// }" ]]; then
    warn "acme.sh 邮箱不能为空。"
    return 1
  fi
  validate_acme_email "${ACME_EMAIL}" || return 1

  detect_pkg_manager || return 1
  install_packages curl socat || return 1

  curl -fsSL https://get.acme.sh | sh -s email="${ACME_EMAIL}" || return 1

  acme_bin="$(get_acme_bin)" || return 1
  ln -sf "${acme_bin}" /usr/local/bin/acme.sh || return 1
  log "acme.sh 已就绪。"
  return 0
}

resolve_cf_zone() (
  set +x
  CF_TOKEN="$CF_TOKEN" CF_ACCOUNT_ID="$CF_ACCOUNT_ID" CF_DOMAIN="$DOMAIN" python3 - <<'PY'
import json, os, re, sys, urllib.request, urllib.parse
domain = os.environ['CF_DOMAIN']
token = os.environ['CF_TOKEN']
account = os.environ['CF_ACCOUNT_ID']
if not re.fullmatch(r'[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?', domain) or '.' not in domain or any(not x or len(x)>63 or x.startswith('-') or x.endswith('-') for x in domain.split('.')):
    sys.exit('域名格式无效；请提供小写根域名。')
if not re.fullmatch(r'[A-Za-z0-9_-]+', token) or not re.fullmatch(r'[a-fA-F0-9]{32}', account):
    sys.exit('Cloudflare 凭据格式无效。')
def get(path):
    req = urllib.request.Request('https://api.cloudflare.com/client/v4/' + path,
        headers={'Authorization': 'Bearer ' + token})
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            data = json.load(response)
        if data.get('success') is not True:
            raise ValueError()
        return data['result']
    except Exception:
        sys.exit('Cloudflare Zone 查询失败，请检查 Token 权限和网络。')
zones = get('zones?' + urllib.parse.urlencode({'name': domain, 'per_page': 50}))
if len(zones) != 1 or zones[0].get('name') != domain:
    sys.exit('必须提供 Token 可访问的 Zone 根域名；仅申请根域名及其泛域名。')
zone = zones[0]
if not re.fullmatch(r'[a-fA-F0-9]{32}', zone.get('id', '')):
    sys.exit('Cloudflare 返回的 Zone ID 无效。')
checked = get('zones/' + zone['id'])
if checked.get('name') != domain or checked.get('id') != zone['id'] or checked.get('account', {}).get('id') != account:
    sys.exit('Cloudflare Zone 与 Account ID 不匹配。')
print(zone['id'])
PY
)

audit_cf_credentials() {
  python3 - "${HOME}/.acme.sh" <<'PY'
import pathlib, re, sys
home = pathlib.Path(sys.argv[1])
for conf in sorted(home.glob('*/*.conf')):
    if conf.is_symlink() or conf.parent.is_symlink():
        sys.exit('证书配置为符号链接，请人工核对。')
    text = conf.read_text()
    if re.search(r'^Le_Webroot=.*dns_cf', text, re.M):
        conf.chmod(0o600)
        complete = all(re.search(r'^' + k + r"=['\"]?[^'\"\n]+", text, re.M) for k in ('CF_Token', 'CF_Account_ID', 'CF_Zone_ID'))
        print(('凭据独立保存（归属需 API 核对）: ' if complete else '待迁移旧凭据: ') + conf.parent.name)
account = home / 'account.conf'
if account.is_file():
    if account.is_symlink():
        sys.exit('account.conf 为符号链接，请人工核对。')
    account.chmod(0o600)
PY
}

save_cf_domain_credentials() (
  set +x
  umask 077
  CF_TOKEN="$CF_TOKEN" CF_ACCOUNT_ID="$CF_ACCOUNT_ID" CF_ZONE_ID="$CF_ZONE_ID" \
    python3 - "${HOME}/.acme.sh" "$DOMAIN" "${1:-required}" <<'PY'
import os, pathlib, re, shlex, sys, tempfile
home, domain, mode = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
values = {k: os.environ[e] for k, e in [('CF_Token','CF_TOKEN'),('CF_Account_ID','CF_ACCOUNT_ID'),('CF_Zone_ID','CF_ZONE_ID')]}
configs = [home / suffix / (domain + '.conf') for suffix in (domain, domain + '_ecc')]
pending = []
for conf in configs:
    if not conf.is_file():
        continue
    if conf.is_symlink() or conf.parent.is_symlink():
        sys.exit('凭据配置为符号链接，请人工核对。')
    text = conf.read_text()
    def field(name):
        matches = re.findall(r'^' + name + r'=(.*)$', text, re.M)
        if len(matches) != 1:
            return None
        parsed = shlex.split(matches[0])
        return parsed[0] if len(parsed) == 1 else ''
    if field('Le_Domain') != domain or field('Le_Alt') != '*.' + domain or field('Le_Webroot') != 'dns_cf':
        sys.exit('已有证书配置不是目标根域名及泛域名的 dns_cf 配置，请人工核对并重新申请。')
    pending.append((conf, text))
if not pending and mode == 'required':
    sys.exit('未找到对应的已有证书配置。')
for conf, text in pending:
    conf.chmod(0o600)
    # Preserve a unique recovery point; never execute the shell configuration.
    fd, backup = tempfile.mkstemp(prefix=conf.name + '.bak.', dir=conf.parent)
    with os.fdopen(fd, 'w') as out:
        out.write(text)
    lines = [line for line in text.splitlines() if not re.match(r'^(?:SAVED_)?CF_(?:Token|Account_ID|Zone_ID|Key|Email)=', line)]
    lines.extend(k + '=' + shlex.quote(v) for k, v in values.items())
    updated = '\n'.join(lines) + '\n'
    fd, temp = tempfile.mkstemp(prefix=conf.name + '.tmp.', dir=conf.parent)
    try:
        with os.fdopen(fd, 'w') as out:
            out.write(updated)
            out.flush()
            os.fsync(out.fileno())
        os.replace(temp, conf)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)
PY
)

prepare_cf_credentials() {
  require_root || return 1
  validate_domain_input "$DOMAIN" || return 1
  if ! command -v python3 >/dev/null 2>&1; then
    detect_pkg_manager || return 1
    install_packages python3 || return 1
  fi
  CF_ZONE_ID="$(resolve_cf_zone)" || return 1
  audit_cf_credentials || return 1
}

repair_cf_credentials() {
  prepare_cf_credentials || return 1
  save_cf_domain_credentials required || return 1
  log "已核对 Zone/Account 并迁移 ${DOMAIN} 的凭据，无需等待续期窗口。"
}

issue_cf_cert() {
  local acme_bin="" rc=0
  prepare_cf_credentials || return 1
  if ! acme_installed; then
    install_acme || return 1
  fi
  acme_bin="$(get_acme_bin)" || return 1
  save_cf_domain_credentials optional || return 1
  (
    set +x
    umask 077
    export CF_Token="$CF_TOKEN" CF_Account_ID="$CF_ACCOUNT_ID" CF_Zone_ID="$CF_ZONE_ID"
    export OUTPUT_INSECURE=0
    unset CF_Key CF_Email
    "${acme_bin}" --issue --server letsencrypt --dns dns_cf --keylength ec-256 --debug 0 --log-level 1 \
      --config-home "${HOME}/.acme.sh" --cert-home "${HOME}/.acme.sh" \
      -d "$DOMAIN" -d "*.$DOMAIN"
  ) || rc=$?
  # acme.sh returns 2 when an unchanged certificate is not due for renewal.
  [[ "$rc" -eq 0 || "$rc" -eq 2 ]] || return "$rc"
  save_cf_domain_credentials required || return 1
  CERT_INSTALL_DOMAIN="$DOMAIN"
  log "证书申请处理完成，独立凭据已保存（包含未到续期窗口的证书）。"
}

write_cert_reload_hook() {
  local hook="${HOME}/.acme.sh/nginx-cert-reload.sh"
  local temp=""
  backup_file_if_exists "$hook" || return 1
  temp="$(mktemp "${hook}.tmp.XXXXXX")" || return 1
  if ! cat > "$temp" <<'__CERT_RELOAD_HOOK__'
#!/usr/bin/env bash
set -uo pipefail
domain="$1"
cert="$2"
custom="$3"

# An installed wildcard certificate can be ready for renewal before any sites use it.
nginx_cert_hosts() {
  awk -v domain="$1" -v relative="$2" '
    function unquote(value) {
      if (value ~ /^".*"$/ || value ~ /^\047.*\047$/) {
        return substr(value, 2, length(value) - 2)
      }
      return value
    }
    function read_directive(directive, fields, count, i, name, prefix_length, path) {
      sub(/^[[:space:]]+/, "", directive)
      count = split(directive, fields, /[[:space:]]+/)
      if (fields[1] == "ssl_certificate") {
        path = unquote(fields[2])
        if (path == "/etc/nginx/ssl/" relative || path == "ssl/" relative ||
            path == "./ssl/" relative || index(path, "$")) {
          verify = 1
        }
      } else if (fields[1] == "server_name") {
        for (i = 2; i <= count; i++) {
          name = tolower(unquote(fields[i]))
          if (name == "*." domain || name == "." domain) {
            hosts["acme-cert-check." domain] = 1
          } else {
            prefix_length = length(name) - length(domain) - 1
            if (prefix_length > 0 && substr(name, prefix_length + 1) == "." domain &&
                substr(name, 1, prefix_length) ~ /^[a-z0-9-]+$/) {
              hosts[name] = 1
            }
          }
        }
      }
    }
    BEGIN { domain = tolower(domain) }
    {
      sub(/#.*/, "")
      pending = pending " " $0
      while (match(pending, /[;{}]/)) {
        if (substr(pending, RSTART, 1) == ";") {
          read_directive(substr(pending, 1, RSTART - 1))
        }
        pending = substr(pending, RSTART + 1)
      }
    }
    END {
      if (verify) {
        print domain
        for (host in hosts) print host
      }
    }
  '
}

hosts=("$domain")
ssl_dir="/www/ssl/"
relative="${cert#"$ssl_dir"}"
if [[ "$cert" == "$ssl_dir"* && "$relative" =~ ^[a-zA-Z0-9._/-]+$ ]]; then
  # -T tests the config and dumps it; keep the dump off the terminal.
  config="$(docker exec nginx nginx -T)" || exit 1
  names="$(printf '%s\n' "$config" | nginx_cert_hosts "$domain" "$relative")" || exit 1
  if [[ -n "$names" ]]; then
    mapfile -t hosts <<< "$names"
  else
    hosts=()
  fi
else
  docker exec nginx nginx -t || exit 1
fi

expected="$(openssl x509 -in "$cert" -noout -fingerprint -sha256)" || exit 1
[[ -n "$expected" ]] || exit 1
bash -c "$custom" || exit 1
if [[ "${#hosts[@]}" -eq 0 ]]; then
  printf '正式证书已保存为备用，续期会更新证书文件并重载 Nginx: %s\n' "$domain"
  exit 0
fi

for attempt in 1 2 3 4 5; do
  for host in "${hosts[@]}"; do
    actual="$(timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$host" </dev/null 2>/dev/null |
      openssl x509 -noout -fingerprint -sha256 2>/dev/null)" || actual=""
    if [[ "$actual" == "$expected" ]]; then
      printf 'Nginx 已加载目标证书: %s\n' "$host"
      exit 0
    fi
  done
  sleep 1
done
printf 'Nginx 实际证书与安装文件不一致，请检查站点、监听地址及端口。\n' >&2
exit 1
__CERT_RELOAD_HOOK__
  then
    rm -f -- "$temp"
    return 1
  fi
  if ! chmod 700 "$temp" || ! mv -f -- "$temp" "$hook"; then
    rm -f -- "$temp"
    return 1
  fi
  printf -v CERT_VERIFIED_RELOAD_CMD 'bash %q %q %q %q' "$hook" "$1" "$2" "$3"
}

nginx_container_running() {
  local status=""
  command -v docker >/dev/null 2>&1 || return 1
  status="$(docker container inspect --format '{{.State.Status}}' nginx 2>/dev/null)" || return 1
  [[ "$status" == "running" ]]
}

install_domain_cert() {
  local acme_bin=""
  local install_domain=""
  local key_file=""
  local fullchain_file=""
  local reload_cmd=""
  local -a cert_args=() reload_args=()

  require_root || return 1

  if ! acme_installed; then
    warn "未检测到 acme.sh，先尝试安装。"
    install_acme || return 1
  fi
  acme_bin="$(get_acme_bin)" || return 1

  install_domain="${CERT_INSTALL_DOMAIN:-${DOMAIN}}"
  if [[ -z "${install_domain// }" || "${install_domain}" == "example.com" ]]; then
    install_domain="$(select_acme_cert_domain "")" || return 1
  fi

  [[ "$install_domain" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || return 1
  if [[ -f "${HOME}/.acme.sh/${install_domain}_ecc/${install_domain}.conf" ]]; then
    cert_args+=(--ecc)
  elif [[ ! -f "${HOME}/.acme.sh/${install_domain}/${install_domain}.conf" ]]; then
    warn "未找到目标证书配置。"; return 1
  fi
  key_file="${CERT_INSTALL_KEY_FILE:-/www/ssl/${install_domain}.key.pem}"
  fullchain_file="${CERT_INSTALL_FULLCHAIN_FILE:-/www/ssl/${install_domain}.cert.pem}"
  reload_cmd="${CERT_RELOAD_CMD:-$DEFAULT_CERT_RELOAD_CMD}"

  mkdir -p "$(dirname "${key_file}")" || return 1
  mkdir -p "$(dirname "${fullchain_file}")" || return 1

  if nginx_container_running; then
    command -v openssl >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || {
      warn "证书生效验证需要 openssl 和 timeout。"
      return 1
    }
    write_cert_reload_hook "$install_domain" "$fullchain_file" "$reload_cmd" || return 1
    reload_args=(--reloadcmd "$CERT_VERIFIED_RELOAD_CMD")
  else
    log "未检测到运行中的 nginx 容器。本次只安装证书文件，跳过重载命令。"
  fi
  [[ ! -f "$key_file" ]] || chmod 600 "$key_file" || return 1
  backup_file_if_exists "$key_file" || return 1
  backup_file_if_exists "$fullchain_file" || return 1
  (
    umask 077
    "${acme_bin}" --install-cert "${cert_args[@]}" \
      --config-home "${HOME}/.acme.sh" --cert-home "${HOME}/.acme.sh" -d "${install_domain}" \
      --key-file "${key_file}" \
      --fullchain-file "${fullchain_file}" \
      "${reload_args[@]}"
  ) || return 1
  chmod 600 "$key_file" || return 1

  CERT_INSTALL_DOMAIN="${install_domain}"
  CERT_INSTALL_KEY_FILE="${key_file}"
  CERT_INSTALL_FULLCHAIN_FILE="${fullchain_file}"
  CERT_RELOAD_CMD="${reload_cmd}"

  log "证书安装完成: domain=${install_domain}, key=${key_file}, cert=${fullchain_file}"
  return 0
}

install_issued_cert_with_defaults() {
  local CERT_INSTALL_DOMAIN="$1"
  local CERT_INSTALL_KEY_FILE="" CERT_INSTALL_FULLCHAIN_FILE=""
  local CERT_RELOAD_CMD="$DEFAULT_CERT_RELOAD_CMD"
  install_domain_cert
}

self_signed_cert_pair_valid() {
  local crt="$1"
  local key="$2"
  local crt_pub=""
  local key_pub=""

  [[ -f "${crt}" && -s "${crt}" && -f "${key}" && -s "${key}" ]] || return 1
  openssl x509 -in "${crt}" -noout -checkend 0 >/dev/null 2>&1 || return 1
  crt_pub="$(openssl x509 -in "${crt}" -noout -pubkey 2>/dev/null)" || return 1
  key_pub="$(openssl pkey -in "${key}" -pubout 2>/dev/null)" || return 1
  [[ -n "${crt_pub}" && "${crt_pub}" == "${key_pub}" ]]
}

install_self_signed_cert_pair() (
  local source_crt="$1" source_key="$2" target_crt="$3" target_key="$4"
  local path staging key_backup=""

  for path in "$target_key" "$target_crt"; do
    if [[ -L "$path" || ( -e "$path" && ! -f "$path" ) ]]; then
      warn "自签证书目标不是普通文件，请人工核对: ${path}"
      return 1
    fi
  done

  staging="$(mktemp -d "${target_crt%/*}/.selfsigned.XXXXXX")" || return 1
  trap 'rm -f -- "$staging/key.pem" "$staging/cert.pem" "$staging/previous.key"; rmdir -- "$staging"' EXIT
  cp -- "$source_key" "$staging/key.pem" || return 1
  cp -- "$source_crt" "$staging/cert.pem" || return 1
  chmod 600 "$staging/key.pem" || return 1
  chmod 644 "$staging/cert.pem" || return 1
  if ! self_signed_cert_pair_valid "$staging/cert.pem" "$staging/key.pem"; then
    warn "暂存的自签证书与私钥未通过校验，目标文件保持原样。"
    return 1
  fi

  backup_file_if_exists "$target_key" key_backup || return 1
  backup_file_if_exists "$target_crt" || return 1
  if [[ -n "$key_backup" ]]; then
    chmod 600 "$key_backup" || return 1
    cp -p -- "$key_backup" "$staging/previous.key" || return 1
  fi
  mv -fT -- "$staging/key.pem" "$target_key" || return 1
  if mv -fT -- "$staging/cert.pem" "$target_crt"; then
    return 0
  fi

  # A failed rename leaves the old certificate in place. Roll back the key.
  if [[ -n "$key_backup" ]]; then
    if ! mv -fT -- "$staging/previous.key" "$target_key"; then
      warn "恢复旧私钥失败，请从备份 ${key_backup} 恢复后再重载 Nginx。"
      return 1
    fi
  elif ! rm -f -- "$target_key"; then
    warn "清理未完成安装的私钥失败，请检查 ${target_key}。"
    return 1
  fi
  warn "替换自签证书失败，已恢复此前的文件状态。"
  return 1
)

generate_self_signed_cert() {
  require_root || return 1
  detect_pkg_manager || return 1
  install_packages openssl || return 1
  generate_self_signed_cert_files
}

generate_self_signed_cert_files() (
  local safe_cn=""
  local output_dir="/root/cert"
  local key_path=""
  local crt_path=""
  local target_key="/www/ssl/selfsigned.key.pem"
  local target_crt="/www/ssl/selfsigned.cert.pem"
  local staging="${output_dir}/.selfsigned.lock"

  safe_cn="${SELFSIGNED_CN//[^a-zA-Z0-9._-]/_}"
  mkdir -p "${output_dir}" || return 1
  if ! (umask 077; mkdir -- "$staging"); then
    warn "无法取得自签证书写入锁，请检查 ${staging}。"
    return 1
  fi
  trap 'rm -f -- "$staging/cert.pem" "$staging/key.pem"; rmdir -- "$staging"' EXIT
  key_path="${output_dir}/selfsigned.${safe_cn}.key.pem"
  crt_path="${output_dir}/selfsigned.${safe_cn}.cert.pem"

  if [[ "${FORCE_SELF_SIGNED}" -eq 0 ]]; then
    if [[ "${COPY_SELFSIGNED_TO_WWWSSL}" -eq 1 ]] && self_signed_cert_pair_valid "${target_crt}" "${target_key}"; then
      chmod 600 "${target_key}" || true
      chmod 644 "${target_crt}" || true
      log "检测到已有有效自签证书，保留复用: ${target_crt}（如需轮换请传入 --force-self-signed）。"
      return 0
    fi
    if self_signed_cert_pair_valid "${crt_path}" "${key_path}"; then
      chmod 600 "${key_path}" || true
      chmod 644 "${crt_path}" || true
      if [[ "${COPY_SELFSIGNED_TO_WWWSSL}" -eq 1 ]]; then
        mkdir -p /www/ssl || return 1
        install_self_signed_cert_pair "$crt_path" "$key_path" "$target_crt" "$target_key" || return 1
        log "已复用已有自签证书并同步到: ${target_crt} 与 ${target_key}"
      else
        log "检测到已有有效自签证书，保留复用: ${crt_path}（如需轮换请传入 --force-self-signed）。"
      fi
      return 0
    fi
  fi

  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout "$staging/key.pem" \
    -out "$staging/cert.pem" \
    -subj "/CN=${SELFSIGNED_CN}" || return 1

  install_self_signed_cert_pair "$staging/cert.pem" "$staging/key.pem" "$crt_path" "$key_path" || return 1

  if [[ "${COPY_SELFSIGNED_TO_WWWSSL}" -eq 1 ]]; then
    mkdir -p /www/ssl || return 1
    install_self_signed_cert_pair "$staging/cert.pem" "$staging/key.pem" "$target_crt" "$target_key" || return 1
    log "已复制到: ${target_crt} 与 ${target_key}"
  else
    log "按用户选择，不复制到 /www/ssl。"
  fi

  log "自签证书已生成: ${crt_path}"
  return 0
)

write_nginx_template_files() (
  local staging file existing=0
  [[ -e /root/nginx/nginx.conf || -L /root/nginx/nginx.conf ]] && existing=1
  compgen -G '/root/nginx/conf.d/*.conf' >/dev/null && existing=1
  staging="$(mktemp -d /root/nginx/.templates.XXXXXX)" || return 1
  trap 'rm -rf -- "$staging"' EXIT
  mkdir -p "$staging/conf.d" "$staging/html" || return 1
  local nginx_compose_file="$staging/compose.yaml"
  resolve_nginx_docker_network_mode || return 1

  cat > "${staging}/nginx.conf" <<'__NGINX_MAIN__'
user www-data;
worker_processes auto;
worker_cpu_affinity auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log;
include /etc/nginx/modules-enabled/*.conf;

events {
  worker_connections 768;
  # multi_accept on;
}

http {

  map $http_upgrade $connection_upgrade {
    default upgrade;
    '' close;
  }

  ##
  # Basic Settings
  ##

  sendfile on;
  tcp_nopush on;
  types_hash_max_size 2048;
  server_tokens build; # Recommended practice is to turn this off

  # server_names_hash_bucket_size 64;
  # server_name_in_redirect off;

  include /etc/nginx/mime.types;
  default_type application/octet-stream;

  ##
  # SSL Settings
  ##

  ssl_session_timeout 1d;
  ssl_session_cache shared:SSL:10m;
  ssl_protocols TLSv1.2 TLSv1.3; # Dropping SSLv3 (POODLE), TLS 1.0, 1.1
  ssl_prefer_server_ciphers off; # Don't force server cipher order.

  ##
  # Logging Settings
  ##

  access_log /var/log/nginx/access.log;

  ##
  # Gzip Settings
  ##

  gzip on;

  # gzip_vary on;
  # gzip_proxied any;
  # gzip_comp_level 6;
  # gzip_buffers 16 8k;
  # gzip_http_version 1.1;
  # gzip_types text/plain text/css application/json application/javascript text/xml application/xml application/xml+rss text/javascript;

  ##
  # Virtual Host Configs
  ##

  include /etc/nginx/conf.d/*.conf;
  # include /etc/nginx/sites-enabled/*;

}


#mail {
#  # See sample authentication script at:
#  # http://wiki.nginx.org/ImapAuthenticateWithApachePhpScript
#
#  # auth_http localhost/auth.php;
#  # pop3_capabilities "TOP" "USER";
#  # imap_capabilities "IMAP4rev1" "UIDPLUS";
#
#  server {
#    listen     localhost:110;
#    protocol   pop3;
#    proxy      on;
#  }
#
#  server {
#    listen     localhost:143;
#    protocol   imap;
#    proxy      on;
#  }
#}
__NGINX_MAIN__

  cat > "${staging}/conf.d/default.conf" <<'__NGINX_DEFAULT__'
server {
    listen       80;
    server_name  localhost;

    #access_log  /var/log/nginx/host.access.log  main;

    location / {
        root   /usr/share/nginx/html;
        index  index.html index.htm;
    }

    #error_page  404              /404.html;

    # redirect server error pages to the static page /50x.html
    #
    error_page   500 502 503 504  /50x.html;
    location = /50x.html {
        root   /usr/share/nginx/html;
    }

    # proxy the PHP scripts to Apache listening on 127.0.0.1:80
    #
    #location ~ \.php$ {
    #    proxy_pass   http://127.0.0.1;
    #}

    # pass the PHP scripts to FastCGI server listening on 127.0.0.1:9000
    #
    #location ~ \.php$ {
    #    root           html;
    #    fastcgi_pass   127.0.0.1:9000;
    #    fastcgi_index  index.php;
    #    fastcgi_param  SCRIPT_FILENAME  /scripts$fastcgi_script_name;
    #    include        fastcgi_params;
    #}

    # deny access to .htaccess files, if Apache's document root
    # concurs with nginx's one
    #
    #location ~ /\.ht {
    #    deny  all;
    #}
}
__NGINX_DEFAULT__

  cat > "${staging}/conf.d/redirect.conf" <<'__NGINX_REDIRECT__'
# =====================
# HTTP 重定向到 HTTPS
# =====================
server {
    listen 80 default_server;
    server_name _;

    location / {
        return 301 https://$host$request_uri;  # 强制重定向到 HTTPS
    }
}

# =====================
# 未知域名返回 404
# =====================
server {
    listen 443 ssl default_server;
    http2 on;
    server_name _;

    ssl_certificate /etc/nginx/ssl/selfsigned.cert.pem;
    ssl_certificate_key /etc/nginx/ssl/selfsigned.key.pem;

    location / {
        return 404;
    }
}
__NGINX_REDIRECT__

  if [[ "${NGINX_DOCKER_NETWORK_MODE}" == "host" ]]; then
    cat > "${staging}/conf.d/example.conf" <<'__NGINX_EXAMPLE_HOST__'
# =====================
# example.com 站点示例（host 网络）
# =====================
server {
    listen 443 ssl;
    http2 on;
    server_name example.com www.example.com;

    # 初始化阶段默认先使用自签证书，后续可替换成正式证书：
    # ssl_certificate /etc/nginx/ssl/example.com.cert.pem;
    # ssl_certificate_key /etc/nginx/ssl/example.com.key.pem;
    # 默认加载初始化阶段的自签证书
    ssl_certificate /etc/nginx/ssl/selfsigned.cert.pem;
    # 默认加载初始化阶段的自签证书私钥
    ssl_certificate_key /etc/nginx/ssl/selfsigned.key.pem;

    location / {
        proxy_pass http://localhost:65432;
        # 与上游保持 HTTP/1.1，便于 WebSocket 与长连接正常工作
        proxy_http_version 1.1;
        # 保留客户端 Host
        proxy_set_header Host $host;
        # 透传客户端真实 IP
        proxy_set_header X-Real-IP $remote_addr;
        # 追加完整转发链路 IP
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        # 告诉上游原始协议是 HTTPS
        proxy_set_header X-Forwarded-Proto $scheme;
        # 透传 Upgrade 头，支持 WebSocket
        proxy_set_header Upgrade $http_upgrade;
        # 根据 Upgrade 状态设置 Connection
        proxy_set_header Connection $connection_upgrade;
    }
}
__NGINX_EXAMPLE_HOST__
  else
    cat > "${staging}/conf.d/example.conf" <<'__NGINX_EXAMPLE_BRIDGE__'
# =====================
# example.com 站点示例（bridge 网络）
# =====================
server {
    listen 443 ssl;
    http2 on;
    server_name example.com www.example.com;

    # 初始化阶段默认先使用自签证书，后续可替换成正式证书：
    # ssl_certificate /etc/nginx/ssl/example.com.cert.pem;
    # ssl_certificate_key /etc/nginx/ssl/example.com.key.pem;
    # 默认加载初始化阶段的自签证书
    ssl_certificate /etc/nginx/ssl/selfsigned.cert.pem;
    # 默认加载初始化阶段的自签证书私钥
    ssl_certificate_key /etc/nginx/ssl/selfsigned.key.pem;

    location / {
        proxy_pass http://host.docker.internal:65432;
        # 与上游保持 HTTP/1.1，便于 WebSocket 与长连接正常工作
        proxy_http_version 1.1;
        # 保留客户端 Host
        proxy_set_header Host $host;
        # 透传客户端真实 IP
        proxy_set_header X-Real-IP $remote_addr;
        # 追加完整转发链路 IP
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        # 告诉上游原始协议是 HTTPS
        proxy_set_header X-Forwarded-Proto $scheme;
        # 透传 Upgrade 头，支持 WebSocket
        proxy_set_header Upgrade $http_upgrade;
        # 根据 Upgrade 状态设置 Connection
        proxy_set_header Connection $connection_upgrade;
    }
}
__NGINX_EXAMPLE_BRIDGE__
  fi

  cat > "${staging}/html/index.html" <<'__NGINX_INDEX__'
<!DOCTYPE html>
<html>
<head>
<title>Welcome to nginx!</title>
<style>
html { color-scheme: light dark; }
body { width: 35em; margin: 0 auto;
font-family: Tahoma, Verdana, Arial, sans-serif; }
</style>
</head>
<body>
<h1>Welcome to nginx!</h1>
<p>If you see this page, the nginx web server is successfully installed and
working. Further configuration is required.</p>

<p>For online documentation and support please refer to
<a href="http://nginx.org/">nginx.org</a>.<br/>
Commercial support is available at
<a href="http://nginx.com/">nginx.com</a>.</p>

<p><em>Thank you for using nginx.</em></p>
</body>
</html>
__NGINX_INDEX__

  {
    cat <<'__NGINX_COMPOSE_HEAD__'
services:
  nginx:
    image: nginx:latest
    container_name: nginx
    restart: unless-stopped
__NGINX_COMPOSE_HEAD__

    if [[ "${NGINX_DOCKER_NETWORK_MODE}" == "host" ]]; then
      cat <<'__NGINX_COMPOSE_HOST__'
    network_mode: host
__NGINX_COMPOSE_HOST__
    else
      cat <<'__NGINX_COMPOSE_BRIDGE__'
    ports:
      - "80:80"
      - "443:443"
    extra_hosts:
      - "host.docker.internal:host-gateway"
__NGINX_COMPOSE_BRIDGE__
    fi

    cat <<'__NGINX_COMPOSE_TAIL__'
    volumes:
      - /root/nginx/log:/var/log/nginx
      - /root/nginx/nginx.conf:/etc/nginx/nginx.conf:ro
      - /root/nginx/conf.d:/etc/nginx/conf.d:ro
      - /www/ssl:/etc/nginx/ssl:ro
      - /root/nginx/html:/usr/share/nginx/html:ro
      - /root/cert:/etc/nginx/cert:ro
__NGINX_COMPOSE_TAIL__
  } > "${nginx_compose_file}" || return 1

  local -a created=()
  for file in nginx.conf conf.d/default.conf conf.d/redirect.conf conf.d/example.conf html/index.html compose.yaml; do
    [[ -e "/root/nginx/$file" || -L "/root/nginx/$file" ]] && continue
    [[ "$existing" -eq 1 && "$file" == conf.d/* ]] && continue
    cp -n "$staging/$file" "/root/nginx/$file" || return 1
    created+=("$file")
  done
  if [[ "${#created[@]}" -eq 0 ]]; then
    log "Nginx 模板文件已齐全，保留已有配置（网络模式: ${NGINX_DOCKER_NETWORK_MODE}）。"
  else
    log "已补齐 Nginx 缺失模板（${created[*]}），保留已有配置（网络模式: ${NGINX_DOCKER_NETWORK_MODE}）。"
  fi
  return 0
)

normalize_nginx_docker_network_mode() {
  local mode="${1:-}"
  mode="$(printf '%s' "${mode}" | tr '[:upper:]' '[:lower:]')"

  case "${mode}" in
    bridge|host)
      printf '%s' "${mode}"
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

detect_nginx_docker_network_mode_from_compose() {
  local nginx_compose_file="/root/nginx/compose.yaml"

  if [[ ! -f "${nginx_compose_file}" ]]; then
    return 1
  fi

  awk '
    /^[[:space:]]*(#|$)/ { next }
    {
      match($0, /^[[:space:]]*/)
      indent = RLENGTH
      line = substr($0, indent + 1)
    }
    indent == 0 {
      in_services = (line ~ /^services:[[:space:]]*(#.*)?$/)
      svc_indent = -1
      in_nginx = 0
      next
    }
    !in_services { next }
    svc_indent < 0 {
      svc_indent = indent
    }
    indent == svc_indent {
      in_nginx = (line ~ /^nginx:[[:space:]]*(#.*)?$/)
      next
    }
    indent < svc_indent {
      in_services = 0
      in_nginx = 0
      next
    }
    in_nginx {
      if (line ~ /^network_mode:[[:space:]]*["\047]?host["\047]?([[:space:]]*#.*)?$/) {
        found_host = 1
      } else if (line ~ /^ports:[[:space:]]*(#.*)?$/) {
        found_ports = 1
      }
    }
    END {
      if (found_host) {
        printf "host"
      } else if (found_ports) {
        printf "bridge"
      } else {
        exit 1
      }
    }
  ' "${nginx_compose_file}"
}

resolve_nginx_docker_network_mode() {
  local normalized=""
  local detected=""

  if [[ -n "${NGINX_DOCKER_NETWORK_MODE}" ]]; then
    normalized="$(normalize_nginx_docker_network_mode "${NGINX_DOCKER_NETWORK_MODE}")" || {
      warn "不支持的 Nginx Docker 网络模式: ${NGINX_DOCKER_NETWORK_MODE}。仅支持 bridge 或 host。"
      return 1
    }
    NGINX_DOCKER_NETWORK_MODE="${normalized}"
    return 0
  fi

  detected="$(detect_nginx_docker_network_mode_from_compose || true)"
  if [[ -n "${detected}" ]]; then
    NGINX_DOCKER_NETWORK_MODE="${detected}"
    return 0
  fi

  NGINX_DOCKER_NETWORK_MODE="bridge"
  return 0
}

prompt_nginx_docker_network_mode() {
  local input=""
  local normalized=""

  resolve_nginx_docker_network_mode || return 1

  while true; do
    input="$(prompt_with_default "Nginx Docker 网络模式（bridge/host）" "${NGINX_DOCKER_NETWORK_MODE}")"
    normalized="$(normalize_nginx_docker_network_mode "${input}")" || {
      warn "无效网络模式: ${input}。请输入 bridge 或 host。"
      continue
    }
    NGINX_DOCKER_NETWORK_MODE="${normalized}"
    return 0
  done
}

docker_compose_available() {
  if docker compose version >/dev/null 2>&1; then
    return 0
  fi
  if command -v docker-compose >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

run_nginx_compose() {
  local nginx_compose_file="/root/nginx/compose.yaml"

  if docker compose version >/dev/null 2>&1; then
    docker compose -p nginx -f "${nginx_compose_file}" "$@"
    return $?
  fi

  if command -v docker-compose >/dev/null 2>&1; then
    docker-compose -p nginx -f "${nginx_compose_file}" "$@"
    return $?
  fi

  warn "未检测到 docker compose，请确认 Docker Compose 已安装。"
  return 1
}

nginx_container_managed_by_compose() {
  local compose_project=""
  local compose_service=""

  compose_project="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' nginx 2>/dev/null || true)"
  compose_service="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.service" }}' nginx 2>/dev/null || true)"

  local compose_files
  compose_files="$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' nginx 2>/dev/null)" || return 1
  [[ "${compose_project}" == "nginx" && "${compose_service}" == "nginx" && "$compose_files" == /root/nginx/compose.yaml ]]
}

prepare_nginx_dirs() {
  require_root || return 1

  resolve_nginx_docker_network_mode || return 1

  mkdir -p /root/nginx/log /root/nginx/conf.d /root/nginx/html /www/ssl /root/cert || return 1
  write_nginx_template_files || return 1
  log "Nginx 目录初始化完成。"
  return 0
}

prompt_nginx_logrotate() {
  local default_choice="Y"
  if [[ "${CONFIGURE_NGINX_LOGROTATE}" -eq 0 ]]; then
    default_choice="N"
  fi

  if prompt_yes_no "部署 Nginx 时，是否配置日志自动轮转（/etc/logrotate.d/nginx：每周或满 100M 切分、压缩并保留 365 天）？" "${default_choice}"; then
    CONFIGURE_NGINX_LOGROTATE=1
  else
    CONFIGURE_NGINX_LOGROTATE=0
  fi
}

configure_nginx_logrotate() {
  require_root || return 1

  local tmp_file="" backup_path="" docker_bin="" had_existing=0 target_dir=""

  if ! command -v logrotate >/dev/null 2>&1; then
    log "未检测到 logrotate，正在安装..."
    detect_pkg_manager || return 1
    install_packages logrotate || return 1
  fi

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    if systemctl list-unit-files logrotate.timer 2>/dev/null | grep -q '^logrotate\.timer'; then
      systemctl enable --now logrotate.timer >/dev/null 2>&1 || warn "启用 logrotate.timer 失败，请手动检查定时轮转状态。"
    fi
  fi

  docker_bin="$(command -v docker 2>/dev/null || true)"
  [[ -n "${docker_bin}" ]] || docker_bin="/usr/bin/docker"

  mkdir -p /root/nginx/log || return 1
  target_dir="$(dirname "${NGINX_LOGROTATE_FILE}")"
  mkdir -p "${target_dir}" || return 1

  tmp_file="$(mktemp "/root/nginx/.logrotate-nginx.tmp.${TIMESTAMP}.XXXXXX")" || return 1
  cat > "${tmp_file}" <<EOF
/root/nginx/log/*.log {
    su root root
    weekly
    maxsize 100M
    maxage 365
    rotate 400
    missingok
    notifempty
    compress
    delaycompress
    dateext
    dateformat -%Y%m%d-%H%M%S
    create 0644 root root
    sharedscripts
    postrotate
        ${docker_bin} exec nginx nginx -s reopen >/dev/null 2>&1 || true
    endscript
}
EOF

  if ! logrotate -d "${tmp_file}" >/dev/null 2>&1; then
    rm -f -- "${tmp_file}"
    warn "生成的 Nginx logrotate 配置预检未通过，已取消写入。"
    return 1
  fi

  if [[ -f "${NGINX_LOGROTATE_FILE}" ]] && cmp -s "${tmp_file}" "${NGINX_LOGROTATE_FILE}"; then
    rm -f -- "${tmp_file}"
    chmod 0644 "${NGINX_LOGROTATE_FILE}" || return 1
    log "Nginx 日志轮转配置已是最新: ${NGINX_LOGROTATE_FILE}"
    return 0
  fi

  if [[ -f "${NGINX_LOGROTATE_FILE}" ]]; then
    had_existing=1
    backup_path="$(mktemp "/root/nginx/logrotate-nginx.bak.${TIMESTAMP}.XXXXXX")" || {
      rm -f -- "${tmp_file}"
      return 1
    }
    if ! cp -p -- "${NGINX_LOGROTATE_FILE}" "${backup_path}"; then
      rm -f -- "${tmp_file}" "${backup_path}"
      return 1
    fi
    log "已备份 ${NGINX_LOGROTATE_FILE} -> ${backup_path}"
  fi

  if ! install -m 0644 "${tmp_file}" "${NGINX_LOGROTATE_FILE}"; then
    rm -f -- "${tmp_file}"
    warn "写入 ${NGINX_LOGROTATE_FILE} 失败。"
    return 1
  fi
  rm -f -- "${tmp_file}"

  if ! logrotate -d "${NGINX_LOGROTATE_FILE}" >/dev/null 2>&1; then
    warn "写入后的 ${NGINX_LOGROTATE_FILE} 校验失败，正在回滚..."
    if [[ "${had_existing}" -eq 1 && -n "${backup_path}" && -f "${backup_path}" ]]; then
      cp -p -- "${backup_path}" "${NGINX_LOGROTATE_FILE}" || true
    else
      rm -f -- "${NGINX_LOGROTATE_FILE}"
    fi
    return 1
  fi

  log "已配置 Nginx 日志自动轮转: ${NGINX_LOGROTATE_FILE}（weekly + maxsize 100M，最多保留 365 天）"
  return 0
}

deploy_nginx_docker() {
  require_root || return 1
  local replace_container=0 existing_mode="" compose_services=""

  if ! command -v docker >/dev/null 2>&1; then
    log "未检测到 Docker，先尝试安装..."
    install_docker || return 1
  fi

  if ! docker_compose_available; then
    warn "未检测到 Docker Compose，请先安装带 compose 插件的 Docker。"
    return 1
  fi

  local containers
  containers="$(docker ps -a --format '{{.Names}}')" || return 1

  if printf '%s\n' "$containers" | grep -Fxq "nginx"; then
    if nginx_container_managed_by_compose; then
      log "检测到现有 nginx 属于当前 Compose 项目，将保留配置并更新服务。"
    elif [[ "${FORCE_REPLACE_NGINX}" -eq 1 ]]; then
      replace_container=1
    elif [[ "${NO_REPLACE_NGINX}" -eq 0 && -t 0 ]]; then
      if prompt_yes_no "检测到已存在 nginx 容器，是否替换？" "N"; then
        replace_container=1
      else
        warn "你选择了不替换现有 nginx 容器，本次部署已跳过。"
        return 1
      fi
    else
      warn "检测到已存在 nginx 容器，默认不替换。可使用 --force-replace-nginx 强制替换。"
      return 1
    fi
  fi

  existing_mode="$(detect_nginx_docker_network_mode_from_compose || true)"
  if [[ -f /root/nginx/compose.yaml && -n "$NGINX_DOCKER_NETWORK_MODE" && "$existing_mode" != "$NGINX_DOCKER_NETWORK_MODE" ]]; then
    warn "已有 compose.yaml 保持原样；请先人工调整网络模式后再部署。"
    return 1
  fi
  prepare_nginx_dirs || return 1
  compose_services="$(run_nginx_compose config --services)" || return 1
  if ! grep -Fxq nginx <<< "$compose_services"; then
    warn "当前 compose.yaml 缺少 nginx 服务，已停止部署。"
    return 1
  fi
  if ! run_nginx_compose run --rm -T --no-deps --entrypoint nginx nginx -t; then
    warn "Nginx 配置预检失败，已停止部署。"
    return 1
  fi
  if [[ "$replace_container" -eq 1 ]]; then
    docker rm -f nginx >/dev/null 2>&1 || return 1
  fi
  run_nginx_compose up -d nginx || return 1

  if nginx_container_running && docker exec nginx nginx -t >/dev/null 2>&1; then
    log "Nginx Docker Compose 服务已启动（网络模式: ${NGINX_DOCKER_NETWORK_MODE}）。"
    if [[ "${CONFIGURE_NGINX_LOGROTATE}" -eq 1 ]]; then
      configure_nginx_logrotate || return 1
    else
      log "已按参数跳过 Nginx 日志自动轮转配置。"
    fi
    return 0
  fi

  warn "Nginx Compose 启动命令已执行，但未检测到运行状态。"
  return 1
}

run_ssh_key_login_script() {
  local interactive_mode="${1:-0}"
  local -a child_args=()

  require_root || return 1
  ensure_helper_scripts || warn "辅助脚本同步失败，将尝试继续执行。"

  if [[ ! -f "${SSH_KEY_LOGIN_SCRIPT}" ]]; then
    warn "未找到脚本 ssh-key-login.sh: ${SSH_KEY_LOGIN_SCRIPT}"
    return 1
  fi

  log "开始运行 ssh-key-login.sh..."
  if [[ "${interactive_mode}" == "1" ]]; then
    bash "${SSH_KEY_LOGIN_SCRIPT}"
    return $?
  fi

  if [[ "${SSH_PORT_EXPLICIT}" -eq 1 ]]; then
    child_args+=(--ssh-port "${SSH_PORT}")
  fi
  child_args+=(--ssh-key-name "${SSH_KEY_NAME}")
  if [[ -n "${SSH_HOST_ALIAS// }" ]]; then
    child_args+=(--ssh-host-alias "${SSH_HOST_ALIAS}")
  fi
  child_args+=(--ssh-server-ip "${SSH_SERVER_IP}")

  bash "${SSH_KEY_LOGIN_SCRIPT}" "${child_args[@]}"
  return $?
}

run_task() {
  local label="$1"
  shift
  local rc=0

  log "开始: ${label}"
  "$@" && rc=0 || rc=$?
  if [[ "${rc}" -eq 0 ]]; then
    log "完成: ${label}"
    return 0
  fi

  warn "失败 (${rc}): ${label}。继续执行下一项。"
  FAILURES+=("${label} (退出码 ${rc})")
  return 0
}

print_summary() {
  echo ""
  if [[ "${#FAILURES[@]}" -eq 0 ]]; then
    log "汇总: 已执行任务全部成功。"
    return 0
  fi

  warn "汇总: 共 ${#FAILURES[@]} 项失败:"
  local item=""
  for item in "${FAILURES[@]}"; do
    warn "  - ${item}"
  done
  return 1
}

prompt_with_default() {
  local prompt="$1"
  local default_value="$2"
  local input=""
  read -r -p "${prompt}（默认: ${default_value}）: " input
  if [[ -z "${input// }" ]]; then
    printf '%s' "${default_value}"
  else
    printf '%s' "${input}"
  fi
}

prompt_optional() {
  local prompt="$1"
  local input=""
  read -r -p "${prompt}: " input
  printf '%s' "${input}"
}

prompt_cf_token() {
  local input=""
  read -r -s -p "Cloudflare API Token（输入隐藏，回车保留已有值）: " input || return 1
  printf '\n' >&2
  printf '%s' "${input:-${CF_TOKEN}}"
}

prompt_yes_no() {
  local prompt="$1"
  local default_answer="$2"
  local input=""
  local normalized=""

  while true; do
    if [[ "${default_answer}" == "Y" ]]; then
      read -r -p "${prompt}（回车默认 'y'）[y/n]: " input
      input="${input:-Y}"
    else
      read -r -p "${prompt}（回车默认 'n'）[y/n]: " input
      input="${input:-N}"
    fi

    normalized="$(printf '%s' "${input}" | tr '[:upper:]' '[:lower:]')"
    case "${normalized}" in
      y|yes) return 0 ;;
      n|no) return 1 ;;
      *) echo "请输入 y 或 n。" ;;
    esac
  done
}

run_interactive_cf_cert_tasks() {
  local install_after_issue=0
  if prompt_yes_no "申请成功后是否按默认路径安装证书（nginx 容器运行时会重载）？" "Y"; then
    install_after_issue=1
  fi

  FAILURES=()
  run_task "申请 Cloudflare 泛域名证书" issue_cf_cert
  if [[ "$install_after_issue" -eq 1 && "${#FAILURES[@]}" -eq 0 ]]; then
    run_task "配置域名证书到 /www/ssl" install_issued_cert_with_defaults "$DOMAIN"
  fi
  print_summary
}

run_selected_tasks() {
  local failures_before=0 cert_install_ready=1
  if [[ "${RUN_CF_CERT}" -eq 1 ]]; then
    RUN_ACME=1
  fi

  if ! any_task_selected; then
    warn "未选择任何任务。"
    return 1
  fi

  FAILURES=()

  if [[ "${RUN_FAIL2BAN}" -eq 1 ]]; then
    run_task "安装并配置 Fail2ban" configure_fail2ban
  fi
  if [[ "${RUN_TCP_TUNING}" -eq 1 ]]; then
    run_task "TCP 优化（tcpx.sh）" apply_tcp_tuning
  fi
  if [[ "${RUN_IPV6_CHECK}" -eq 1 ]]; then
    run_task "检测 IPv6 支持并提示" check_ipv6_support_and_hint
  fi
  if [[ "${RUN_DOCKER}" -eq 1 ]]; then
    run_task "安装 Docker" install_docker
  fi
  if [[ "${RUN_ACME}" -eq 1 ]]; then
    run_task "安装 acme.sh" install_acme
  fi
  if [[ "${RUN_SELF_SIGNED}" -eq 1 ]]; then
    run_task "生成自签证书" generate_self_signed_cert
  fi
  if [[ "${RUN_CF_REPAIR}" -eq 1 ]]; then
    run_task "迁移 Cloudflare 证书凭据" repair_cf_credentials
  fi
  if [[ "${RUN_CF_CERT}" -eq 1 ]]; then
    failures_before="${#FAILURES[@]}"
    run_task "申请 Cloudflare 泛域名证书" issue_cf_cert
    [[ "${#FAILURES[@]}" -eq "$failures_before" ]] || cert_install_ready=0
  fi
  if [[ "${RUN_NGINX_DIRS}" -eq 1 && "${RUN_NGINX_DOCKER}" -eq 0 ]]; then
    run_task "初始化 Nginx 目录并写入配置文件" prepare_nginx_dirs
  fi
  if [[ "${RUN_NGINX_DOCKER}" -eq 1 ]]; then
    failures_before="${#FAILURES[@]}"
    run_task "部署 Nginx Docker Compose 服务" deploy_nginx_docker
    [[ "${#FAILURES[@]}" -eq "$failures_before" ]] || cert_install_ready=0
  fi
  if [[ "${RUN_INSTALL_CERT}" -eq 1 ]]; then
    if [[ "$cert_install_ready" -eq 1 ]]; then
      run_task "配置域名证书到 /www/ssl" install_domain_cert
    else
      warn "证书申请或 Nginx 部署未完成，已跳过本次证书安装。"
    fi
  fi
  if [[ "${RUN_SSH_KEY_LOGIN}" -eq 1 ]]; then
    run_task "配置 SSH 密钥登录" run_ssh_key_login_script
  fi

  print_summary
  return $?
}

run_guided_setup() {
  local enable_acme_flow=0
  local issue_domain_cert=0
  local install_cert_after_nginx=0
  local guided_ssh_port=""
  local failures_before=0 cert_install_ready=1

  clear_screen
  echo "============================================="
  echo "  引导式一键配置"
  echo "============================================="
  echo "将按以下顺序执行："
  echo "1) 安装并配置 Fail2ban"
  echo "2) TCP 优化"
  echo "3) 检测 IPv6（仅提示，不运行脚本）"
  echo "4) 安装 Docker"
  echo "5) 安装 acme.sh（可选）"
  echo "6) 申请自签名证书"
  echo "7) 申请域名证书（可选）"
  echo "8) 在 Docker 中配置 Nginx"
  echo "9) 配置域名证书到 /www/ssl（可选）"
  echo ""
  echo "请填写参数（直接回车使用默认值）。"
  echo ""

  if [[ "$SSH_PORT_EXPLICIT" -eq 1 ]]; then
    SSH_PORT="$(prompt_with_default "SSH 端口" "$SSH_PORT")"
  else
    guided_ssh_port="$(prompt_optional "SSH 端口（留空自动探测）")"
    if [[ -n "${guided_ssh_port//[[:space:]]/}" ]]; then
      SSH_PORT="$guided_ssh_port"
      SSH_PORT_EXPLICIT=1
    fi
  fi
  ALLOW_IPS="$(prompt_optional "Fail2ban 额外白名单 IP/CIDR（可选）")"
  SELFSIGNED_CN="$(prompt_with_default "自签证书 CN" "${SELFSIGNED_CN}")"
  if prompt_yes_no "自签证书生成后，是否复制到 /www/ssl/selfsigned.cert.pem 和 /www/ssl/selfsigned.key.pem？" "Y"; then
    COPY_SELFSIGNED_TO_WWWSSL=1
  else
    COPY_SELFSIGNED_TO_WWWSSL=0
    warn "你选择了不复制到 /www/ssl，默认 Nginx SSL 配置可能无法直接启动。"
  fi
  prompt_nginx_docker_network_mode || return 1
  prompt_nginx_logrotate

  if prompt_yes_no "是否启用 ACME 域名证书流程（安装 acme.sh / 申请域名证书 / 配置证书）？" "N"; then
    enable_acme_flow=1
    if ! acme_installed; then
      ACME_EMAIL="$(prompt_with_default "acme.sh 邮箱（未安装时需要）" "${ACME_EMAIL}")"
    fi

    if prompt_yes_no "是否同时申请 Cloudflare 泛域名证书？" "N"; then
      issue_domain_cert=1
      DOMAIN="$(prompt_with_default "根域名" "${DOMAIN}")"
      CF_TOKEN="$(prompt_cf_token)" || return 1
      CF_ACCOUNT_ID="$(prompt_with_default "Cloudflare Account ID" "${CF_ACCOUNT_ID}")"

      if prompt_yes_no "是否在最后按默认路径安装本次申请的证书（nginx 容器运行时会重载）？" "Y"; then
        install_cert_after_nginx=1
      fi
    else
      warn "你选择了不申请域名证书，本次将跳过“配置证书”。"
    fi
  fi

  FAILURES=()

  run_task "1. 安装并配置 Fail2ban" configure_fail2ban
  run_task "2. TCP 优化（tcpx.sh）" apply_tcp_tuning
  run_task "3. 检测 IPv6 支持并提示" check_ipv6_support_and_hint
  run_task "4. 安装 Docker" install_docker

  if [[ "${enable_acme_flow}" -eq 1 ]]; then
    run_task "5. 安装 acme.sh" install_acme
  fi

  run_task "6. 申请自签名证书" generate_self_signed_cert

  if [[ "${enable_acme_flow}" -eq 1 && "${issue_domain_cert}" -eq 1 ]]; then
    failures_before="${#FAILURES[@]}"
    run_task "7. 申请域名证书" issue_cf_cert
    [[ "${#FAILURES[@]}" -eq "$failures_before" ]] || cert_install_ready=0
  fi

  failures_before="${#FAILURES[@]}"
  run_task "8. 在 Docker 中配置 Nginx" deploy_nginx_docker
  [[ "${#FAILURES[@]}" -eq "$failures_before" ]] || cert_install_ready=0

  if [[ "${enable_acme_flow}" -eq 1 && "${issue_domain_cert}" -eq 1 && "${install_cert_after_nginx}" -eq 1 ]]; then
    if [[ "$cert_install_ready" -eq 1 ]]; then
      run_task "9. 配置域名证书到 /www/ssl" install_issued_cert_with_defaults "$DOMAIN"
    else
      warn "证书申请或 Nginx 部署未完成，已跳过本次证书安装。"
    fi
  fi

  print_summary
  return $?
}

show_interactive_menu() {
  local choice=""

  while true; do
    clear_screen
    cat <<'EOF'
=============================================
  服务器配置菜单
=============================================
 1. 安装并配置 Fail2ban            |  2. TCP 优化（运行 tcpx.sh）
 3. IPv6 支持检测                  |  4. 安装 Docker
 5. 安装 acme.sh                   |  6. 申请自签名证书
 7. 申请域名证书（Cloudflare DNS） |  8. 在 Docker 中配置 Nginx
 9. 配置已申请域名证书             | 10. 配置 SSH 密钥登录
11. Fail2ban 管理面板              | 12. IPv6管理面板
13. 引导式一键配置（按 1-9 顺序）  |  0. 退出
=============================================
EOF

    read -r -p "请输入选项 [0-13]: " choice
    case "${choice}" in
      1)
        FAILURES=()
        run_task "安装并配置 Fail2ban" configure_fail2ban
        print_summary
        pause_return
        ;;
      2)
        FAILURES=()
        run_task "TCP 优化（tcpx.sh）" apply_tcp_tuning
        print_summary
        pause_return
        ;;
      3)
        FAILURES=()
        run_task "IPv6 支持检测" check_ipv6_support_and_hint
        print_summary
        pause_return
        ;;
      4)
        FAILURES=()
        run_task "安装 Docker" install_docker
        print_summary
        pause_return
        ;;
      5)
        if ! acme_installed; then
          ACME_EMAIL="$(prompt_with_default "acme.sh 邮箱（未安装时需要）" "${ACME_EMAIL}")"
        fi
        FAILURES=()
        run_task "安装 acme.sh" install_acme
        print_summary
        pause_return
        ;;
      6)
        SELFSIGNED_CN="$(prompt_with_default "自签证书 CN" "${SELFSIGNED_CN}")"
        if prompt_yes_no "是否复制到 /www/ssl/selfsigned.cert.pem 和 /www/ssl/selfsigned.key.pem？" "Y"; then
          COPY_SELFSIGNED_TO_WWWSSL=1
        else
          COPY_SELFSIGNED_TO_WWWSSL=0
        fi
        FAILURES=()
        run_task "生成自签证书" generate_self_signed_cert
        print_summary
        pause_return
        ;;
      7)
        DOMAIN="$(prompt_with_default "根域名" "${DOMAIN}")"
        CF_TOKEN="$(prompt_cf_token)" || return 1
        CF_ACCOUNT_ID="$(prompt_with_default "Cloudflare Account ID" "${CF_ACCOUNT_ID}")"
        if ! acme_installed; then
          ACME_EMAIL="$(prompt_with_default "acme.sh 邮箱（未安装时需要）" "${ACME_EMAIL}")"
        fi
        run_interactive_cf_cert_tasks
        pause_return
        ;;
      8)
        prompt_nginx_docker_network_mode || {
          warn "Nginx 网络模式选择失败。"
          pause_return
          continue
        }
        prompt_nginx_logrotate
        FAILURES=()
        run_task "部署 Nginx Docker Compose 服务" deploy_nginx_docker
        print_summary
        pause_return
        ;;
      9)
        FAILURES=()
        if ! acme_installed; then
          warn "未检测到 acme.sh。"
          if prompt_yes_no "是否先安装 acme.sh？" "Y"; then
            ACME_EMAIL="$(prompt_with_default "acme.sh 邮箱（未安装时需要）" "${ACME_EMAIL}")"
            run_task "安装 acme.sh" install_acme
          fi
        fi

        if acme_installed; then
          show_existing_acme_certificates || true
          if collect_cert_install_inputs "${DOMAIN}"; then
            run_task "配置域名证书到 /www/ssl" install_domain_cert
          else
            warn "证书参数输入不完整，已取消本次配置。"
          fi
        else
          warn "acme.sh 未安装，跳过证书配置。"
        fi
        print_summary
        pause_return
        ;;
      10)
        FAILURES=()
        run_task "配置 SSH 密钥登录" run_ssh_key_login_script 1
        print_summary
        pause_return
        ;;
      11)
        FAILURES=()
        run_task "打开 Fail2ban 管理面板" run_fail2ban_manager_script
        print_summary
        pause_return
        ;;
      12)
        FAILURES=()
        run_task "打开 IPv6管理面板" run_ipv6_manager_script
        print_summary
        pause_return
        ;;
      13)
        run_guided_setup
        pause_return
        ;;
      0)
        log "已退出。"
        break
        ;;
      *)
        warn "无效选项。"
        pause_return
        ;;
    esac
  done
}

parse_args() {
  reset_task_flags

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --guided)
        RUN_GUIDED=1
        shift
        ;;
      --baseline)
        RUN_FAIL2BAN=1
        RUN_TCP_TUNING=1
        shift
        ;;
      --all)
        RUN_FAIL2BAN=1
        RUN_TCP_TUNING=1
        RUN_IPV6_CHECK=1
        RUN_DOCKER=1
        RUN_ACME=1
        RUN_CF_CERT=1
        RUN_SELF_SIGNED=1
        RUN_NGINX_DIRS=1
        RUN_NGINX_DOCKER=1
        shift
        ;;
      --with-fail2ban)
        RUN_FAIL2BAN=1
        shift
        ;;
      --with-tcp)
        RUN_TCP_TUNING=1
        shift
        ;;
      --check-ipv6)
        RUN_IPV6_CHECK=1
        shift
        ;;
      --with-docker)
        RUN_DOCKER=1
        shift
        ;;
      --with-acme)
        RUN_ACME=1
        shift
        ;;
      --repair-cf-credentials)
        RUN_CF_REPAIR=1
        shift
        ;;
      --issue-cert)
        RUN_CF_CERT=1
        shift
        ;;
      --self-signed)
        RUN_SELF_SIGNED=1
        shift
        ;;
      --force-self-signed)
        FORCE_SELF_SIGNED=1
        shift
        ;;
      --no-copy-selfsigned)
        COPY_SELFSIGNED_TO_WWWSSL=0
        shift
        ;;
      --copy-selfsigned)
        COPY_SELFSIGNED_TO_WWWSSL=1
        shift
        ;;
      --nginx-dirs)
        RUN_NGINX_DIRS=1
        shift
        ;;
      --with-nginx-docker)
        RUN_NGINX_DOCKER=1
        shift
        ;;
      --nginx-bridge-network)
        NGINX_DOCKER_NETWORK_MODE="bridge"
        shift
        ;;
      --nginx-host-network)
        NGINX_DOCKER_NETWORK_MODE="host"
        shift
        ;;
      --force-replace-nginx)
        FORCE_REPLACE_NGINX=1
        NO_REPLACE_NGINX=0
        shift
        ;;
      --no-replace-nginx)
        FORCE_REPLACE_NGINX=0
        NO_REPLACE_NGINX=1
        shift
        ;;
      --nginx-logrotate)
        CONFIGURE_NGINX_LOGROTATE=1
        shift
        ;;
      --no-nginx-logrotate)
        CONFIGURE_NGINX_LOGROTATE=0
        shift
        ;;
      --with-ssh-key-login)
        RUN_SSH_KEY_LOGIN=1
        shift
        ;;
      --install-issued-cert)
        RUN_INSTALL_CERT=1
        shift
        ;;
      --ssh-port)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-port"
        SSH_PORT="$2"
        SSH_PORT_EXPLICIT=1
        shift 2
        ;;
      --allow-ip)
        [[ $# -lt 2 ]] && die "缺少参数值: --allow-ip"
        ALLOW_IPS="$2"
        shift 2
        ;;
      --acme-email)
        [[ $# -lt 2 ]] && die "缺少参数值: --acme-email"
        ACME_EMAIL="$2"
        shift 2
        ;;
      --domain)
        [[ $# -lt 2 ]] && die "缺少参数值: --domain"
        DOMAIN="$2"
        shift 2
        ;;
      --cf-token)
        [[ $# -lt 2 ]] && die "缺少参数值: --cf-token"
        CF_TOKEN="$2"
        shift 2
        ;;
      --cf-account-id)
        [[ $# -lt 2 ]] && die "缺少参数值: --cf-account-id"
        CF_ACCOUNT_ID="$2"
        shift 2
        ;;
      --selfsigned-cn)
        [[ $# -lt 2 ]] && die "缺少参数值: --selfsigned-cn"
        SELFSIGNED_CN="$2"
        shift 2
        ;;
      --cert-domain)
        [[ $# -lt 2 ]] && die "缺少参数值: --cert-domain"
        CERT_INSTALL_DOMAIN="$2"
        shift 2
        ;;
      --cert-key-file)
        [[ $# -lt 2 ]] && die "缺少参数值: --cert-key-file"
        CERT_INSTALL_KEY_FILE="$2"
        shift 2
        ;;
      --cert-fullchain-file)
        [[ $# -lt 2 ]] && die "缺少参数值: --cert-fullchain-file"
        CERT_INSTALL_FULLCHAIN_FILE="$2"
        shift 2
        ;;
      --cert-reloadcmd)
        [[ $# -lt 2 ]] && die "缺少参数值: --cert-reloadcmd"
        CERT_RELOAD_CMD="$2"
        shift 2
        ;;
      --ssh-key-name)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-key-name"
        SSH_KEY_NAME="$2"
        shift 2
        ;;
      --ssh-host-alias)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-host-alias"
        SSH_HOST_ALIAS="$2"
        shift 2
        ;;
      --ssh-server-ip)
        [[ $# -lt 2 ]] && die "缺少参数值: --ssh-server-ip"
        SSH_SERVER_IP="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "未知选项: $1"
        ;;
    esac
  done
}

main() {
  require_direct_root_user
  ensure_helper_scripts || warn "辅助脚本自动同步失败，请检查 subscripts 目录写入权限。"

  if [[ $# -eq 0 ]]; then
    show_interactive_menu
    return 0
  fi

  parse_args "$@"

  if [[ "${RUN_GUIDED}" -eq 1 ]]; then
    run_guided_setup
    return $?
  fi

  if ! any_task_selected; then
    die "未选择任务。请显式指定任务选项（如 --baseline、--all、--with-fail2ban），或直接不带参数进入菜单。"
  fi

  run_selected_tasks
}

main "$@"
