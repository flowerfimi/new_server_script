# Server Configuration

面向 Linux 新服务器初始化的 Bash 脚本集合。

它把首轮常见运维动作收口到一个主脚本里，包括：

- Fail2ban
- TCP 优化
- Docker
- Nginx
- `acme.sh`
- 自签名证书
- Cloudflare DNS 证书申请
- SSH 密钥登录配置

## 使用前提

- 主脚本必须直接以 `root` 用户运行。
- 不支持普通用户通过 `sudo` 执行主脚本。
- Fail2ban 仅支持 `systemd` 服务器。
- 当前默认按 IPv4 优先设计。
- 服务器上只放一个 `server-configuration.sh` 也可以工作。
  - `subscripts/` 下的子脚本会由主脚本自动同步为内嵌的最新版本。
  - Nginx 运行时文件会由主脚本直接写到 `/root/nginx/...`。

## 快速开始

### 交互菜单

```bash
bash server-configuration.sh
```

### 引导式初始化

```bash
bash server-configuration.sh --guided
```

引导式固定执行 `1-9`：

1. 安装并配置 Fail2ban
2. TCP 优化
3. 检测 IPv6（仅提示）
4. 安装 Docker
5. 安装 `acme.sh`（可选）
6. 生成自签名证书
7. 申请域名证书（可选）
8. 部署 Nginx
9. 安装已申请证书到 `/www/ssl`（可选）

SSH 密钥登录是菜单 `10`，不在引导式内。

### 一键下载
```bash
curl -fsSL https://raw.githubusercontent.com/flowerfimi/new_server_script/master/server-configuration.sh -o server-configuration.sh && chmod +x server-configuration.sh
```

备选：

```bash
wget -O server-configuration.sh https://raw.githubusercontent.com/flowerfimi/new_server_script/master/server-configuration.sh && chmod +x server-configuration.sh
```

### 一键初始化示例

```bash
chmod +x ./server-configuration.sh && \
./server-configuration.sh \
  --with-fail2ban \
  --with-tcp \
  --check-ipv6 \
  --with-docker \
  --self-signed \
  --selfsigned-cn fake.local \
  --with-nginx-docker \
  --nginx-bridge-network \
  --force-replace-nginx
```

## 常用命令

### 基础初始化

```bash
bash server-configuration.sh --baseline
```

### 仅安装 Fail2ban

```bash
bash server-configuration.sh --with-fail2ban
```

### 仅配置 SSH 密钥登录

```bash
bash server-configuration.sh --with-ssh-key-login
```

### 生成自签名证书

```bash
bash server-configuration.sh --self-signed --selfsigned-cn fake.local
```

仅生成到 `/root/cert`，不复制到 `/www/ssl`：

```bash
bash server-configuration.sh \
  --self-signed \
  --selfsigned-cn fake.local \
  --no-copy-selfsigned
```

### 部署 Nginx

`bridge` 网络：

```bash
bash server-configuration.sh --with-nginx-docker --nginx-bridge-network
```

`host` 网络：

```bash
bash server-configuration.sh --with-nginx-docker --nginx-host-network
```

强制替换已存在的 `nginx` 容器：

```bash
bash server-configuration.sh --with-nginx-docker --force-replace-nginx
```

### 申请正式证书

```bash
bash server-configuration.sh \
  --issue-cert \
  --acme-email you@example.com \
  --domain example.com \
  --cf-token YOUR_CF_TOKEN \
  --cf-account-id YOUR_CF_ACCOUNT_ID
```

当前实现会一起申请：

- `example.com`
- `*.example.com`

### 安装已申请证书到 `/www/ssl`

```bash
bash server-configuration.sh \
  --install-issued-cert \
  --cert-domain example.com \
  --cert-key-file /www/ssl/example.com.key.pem \
  --cert-fullchain-file /www/ssl/example.com.cert.pem \
  --cert-reloadcmd "docker exec nginx nginx -s reload"
```

## 自动探测

以下参数支持自动探测：

- Fail2ban 的 SSH 端口
- SSH 密钥登录的 SSH 端口
- SSH 密钥登录的公网 IPv4
- Nginx 网络模式（默认 `bridge`）

说明：

- `ssh-key-login` 在未显式传入 `--ssh-port` 时，会自动探测实际 SSH 端口，失败才回退到 `22`。
- `ssh-key-login` 会优先自动探测公网 IPv4。
- 不显式传入 `--ssh-key-name` 时，默认使用 `id_rsa`；这个文件名通常可被 SSH 客户端直接识别，不需要额外配置 `IdentityFile`。
- 如需自定义密钥名，可传 `yourname` 或 `id_rsa_yourname`，最终都会归一化为 `id_rsa_yourname`。
- 未显式传入 `--ssh-host-alias` 时，如果已经拿到公网 IPv4 且密钥名带有自定义 name，则默认使用 `<公网IPv4>-<name>`，例如 `<server-public-ip>-<ssh-key-name>`；使用默认 `id_rsa` 或无法生成时回退为 `my-server`。
- 菜单 `10` 的 SSH Host 别名输入框也会使用同一默认规则。
- 手动输入或显式传入 `--ssh-server-ip` 时，必须是合法公网 IPv4。

以下参数必须显式提供真实值：

- `--domain`
- `--cf-token`
- `--cf-account-id`
- `--acme-email`

## 菜单

| 菜单 | 功能 |
| --- | --- |
| `1` | 安装并配置 Fail2ban |
| `2` | TCP 优化 |
| `3` | IPv6 支持检测 |
| `4` | 安装 Docker |
| `5` | 安装 `acme.sh` |
| `6` | 申请自签名证书 |
| `7` | 申请域名证书 |
| `8` | 在 Docker 中配置 Nginx |
| `9` | 配置已申请域名证书 |
| `10` | 配置 SSH 密钥登录 |
| `11` | Fail2ban 管理面板 |
| `12` | IPv6 管理面板 |
| `13` | 引导式一键配置 |
| `0` | 退出 |

## 项目结构

```text
.
├── server-configuration.sh
├── subscripts/
│   ├── fail2ban-manager.sh
│   ├── ipv6-manager.sh
│   └── ssh-key-login.sh
└── nginx/
    ├── nginx.conf
    ├── compose.yaml
    ├── conf.d/
    │   ├── default.conf
    │   ├── redirect.conf
    │   └── example.conf
    ├── html/
    │   └── index.html
    └── log/
        └── .gitkeep
```

说明：

- `subscripts/` 是仓库内副本，主脚本运行时会同步为内嵌的最新版本。
- `nginx/` 是仓库内模板副本，真正运行时使用的是 `/root/nginx/...`。
