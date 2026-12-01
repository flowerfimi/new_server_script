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

选择申请域名证书时，引导式流程默认在签发和 Nginx 部署成功后按该域名的默认路径安装证书。输入 `n` 可只申请。选择其他证书或自定义路径请使用菜单 `9`。

SSH 密钥登录是菜单 `10`，不在引导式内。

引导式配置的 SSH 端口留空时会自动探测。若已传入 `--ssh-port`，回车沿用该值。
引导式与命令行任务都会汇总失败项，并以非零状态退出；`--guided` 会保留引导流程的退出状态。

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

已有有效自签证书和私钥时会保留复用。主动轮换时传入 `--force-self-signed`。脚本会暂存并验证新证书和私钥，备份旧文件后再替换。写入失败时恢复目标目录原有的文件状态。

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

部署时跳过日志自动轮转配置：

```bash
bash server-configuration.sh --with-nginx-docker --no-nginx-logrotate
```

部署成功后默认写入 `/etc/logrotate.d/nginx`，针对 `/root/nginx/log/*.log` 按每周或满 `100M` 切分压缩，最多保留 `365` 天，并通过 `docker exec nginx nginx -s reopen` 通知容器重新打开日志文件；引导式初始化与菜单 `8` 均可按需跳过。已有旧配置会先备份到 `/root/nginx/logrotate-nginx.bak.*` 并通过 `logrotate -d` 预检后再替换。
部署前先检查容器所属 Compose 项目及配置路径。拒绝替换时保留全部文件；`--no-replace-nginx` 会直接跳过外部容器。
部署前验证 Compose 配置、确认其中定义了 `nginx` 服务并执行 `nginx -t` 配置预检，启动后校验容器稳定处于 `running` 状态。
首次初始化生成模板，后续执行保留已有配置、站点和 `compose.yaml`，只补齐缺失文件；已有 `nginx.conf` 时保留整个站点配置集合。
网络模式参数用于首次生成模板；已有 Compose 文件需要手动修改网络模式。部署只更新 `nginx` 服务。
`--all` 只初始化一次 Nginx；需要备份的文件使用带随机后缀的独立恢复点，重复执行也会保留此前备份。

### 申请正式证书

交互菜单 `7` 默认在签发成功后自动安装证书到 `/www/ssl`，输入 `n` 可只申请。检测到运行中的 `nginx` 容器时会登记续期重载，站点尚未引用的证书也可先安装备用。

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

脚本查询并核对 Cloudflare Zone 根域名、Zone ID 和 Account ID，向 acme.sh 同时传入三个凭据字段。
Token 需要目标 Zone 的读取权限及 DNS 编辑权限。子域名输入会被拒绝；新证书统一使用 ECC。
该流程需要 Python 3（缺失时由系统包管理器安装），使用标准 `${HOME}/.acme.sh` 配置及证书目录。
Token 交互输入隐藏，也可通过 `CF_TOKEN` 环境变量提供，以避免写入命令行历史；脚本关闭命令跟踪并禁止 acme.sh 输出敏感调试值。

### 迁移已有 Cloudflare 证书凭据

按每个账号、每个根域名分别执行，使用对应的 Token 和 Account ID：

```bash
read -r -s -p 'Cloudflare Token: ' CF_TOKEN; echo
export CF_TOKEN
bash server-configuration.sh \
  --repair-cf-credentials \
  --domain example.com \
  --cf-account-id YOUR_CF_ACCOUNT_ID
unset CF_TOKEN
```

示例中的域名、账号占位值需替换。脚本检查现有 dns_cf 配置并列出待迁移证书，核对 API 返回的归属后，直接更新指定根域名的 RSA/ECC 配置。
迁移会先保存独立备份，凭据配置和备份权限为 `600`，其他域名的凭据值保持原样。
未到续期窗口也会立即保存，无需执行 `--renew` 或强制签发。申请命令同样处理已有凭据及 acme.sh 的“暂不续期”返回值。
旧全局凭据保留供尚未迁移的证书使用；请逐域名完成迁移。自定义 acme.sh 配置目录、旧单域名/子域名证书需人工核对，迁移入口只处理根域名加泛域名的 dns_cf 配置。

### 安装已申请证书到 `/www/ssl`

新服务器可在同一条命令中申请并安装正式证书。默认站点先使用自签证书，后续业务站点可共用已安装的正式证书：

```bash
bash server-configuration.sh \
  --with-docker --self-signed --with-nginx-docker --no-replace-nginx \
  --issue-cert --install-issued-cert \
  --acme-email you@example.com --domain example.com \
  --cf-token YOUR_CF_TOKEN --cf-account-id YOUR_CF_ACCOUNT_ID
```

仅安装已签发的证书时，可用菜单 `9` 或以下命令：

```bash
bash server-configuration.sh \
  --install-issued-cert \
  --cert-domain example.com \
  --cert-key-file /www/ssl/example.com.key.pem \
  --cert-fullchain-file /www/ssl/example.com.cert.pem \
  --cert-reloadcmd "docker exec nginx nginx -s reload"
```

安装时优先选择已有 ECC 证书，备份目标文件并将私钥权限设为 `600`。单独安装 acme.sh 无需部署 Nginx。
若未检测到运行中的 `nginx` 容器，证书安装与续期仍会更新目标文件，acme.sh 不保留重载命令。部署 Nginx 并配置站点后，可再次运行证书安装以登记重载命令。
若容器正在运行，续期钩子先校验 Nginx 配置，再执行重载。使用默认挂载时，尚未被站点引用的正式证书会保存为备用；开始引用后，钩子会通过本机 `127.0.0.1:443` 检查根域名或配置中匹配的子域名实际提供的证书。
配置检查、重载或应执行的指纹核验失败均返回失败。自定义安装路径仍按 `--cert-domain` 在该地址核验。钩子位于 `${HOME}/.acme.sh/nginx-cert-reload.sh`，自动续期继续使用它。

## 自动探测

以下参数支持自动探测：

- Fail2ban 的 SSH 端口
- SSH 密钥登录的 SSH 端口
- SSH 密钥登录的公网 IPv4
- Nginx 网络模式（默认 `bridge`）

说明：

- `ssh-key-login` 在未显式传入 `--ssh-port` 时，会自动探测实际 SSH 端口，失败才回退到 `22`。
- Fail2ban 优先使用显式 `--ssh-port`，其次读取活动 systemd SSH socket 的监听端口，再使用 `sshd -T -f` 解析 Include 配置；支持多个监听端口。无法可靠解析有效配置时返回失败并提示指定端口。
- `ssh-key-login` 会优先自动探测公网 IPv4。
- 不显式传入 `--ssh-key-name` 时，默认使用 `id_rsa`；这个文件名通常可被 SSH 客户端直接识别，不需要额外配置 `IdentityFile`。
- 如需自定义密钥名，可传 `yourname` 或 `id_rsa_yourname`，最终都会归一化为 `id_rsa_yourname`。
- 未显式传入 `--ssh-host-alias` 时，如果已经拿到公网 IPv4 且密钥名带有自定义 name，则默认使用 `<公网IPv4>-<name>`，例如 `<server-public-ip>-<ssh-key-name>`；使用默认 `id_rsa` 或无法生成时回退为 `my-server`。
- 菜单 `10` 的 SSH Host 别名输入框也会使用同一默认规则。
- 手动输入或显式传入 `--ssh-server-ip` 时，必须是合法公网 IPv4。
- SSH 公钥按指纹去重；追加前独立备份，补齐末尾换行并逐行验证合并内容后原子替换 `authorized_keys`，权限为 `600`。校验失败保留原文件。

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
