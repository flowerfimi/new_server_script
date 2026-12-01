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
