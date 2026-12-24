# dev-accel · 自部署版 — GitHub / Docker 加速网关

一个**可自行部署**的轻量加速网关：在你自己的服务器（VPS / 云主机）上运行，为团队提供稳定可达的 GitHub 资源通道（raw / archive / release / git clone）与 Docker 镜像缓存拉取通道。它不承诺提速——目标是**大陆网络环境下稳定可达 + 规避上游限流**，并做最小化安全加固。

本仓库是**可公开发布的自部署版**：任何人 clone 后按 [§3 部署教程](#3-服务端部署教程) 即可在自己机器上跑起来。

> **版本定位（v1.1 · 公开发布版）**：面向 1–8 人小团队的 GitHub / Docker 稳定加速网关。v1.1 新增**跨平台客户端一键配置**（`client/`：Linux/macOS `setup.sh`、Windows `setup.ps1`、Android/Termux `setup-termux.sh`，幂等 + 演练模式 + 自检）。本仓库不含任何私有配置或敏感信息——真实凭据仅存在于部署者自己的 `.env` / htpasswd 中。

---

## 版本记录

| 版本 | 内容 |
|---|---|
| v1.1 | 跨平台客户端一键配置脚本（client/，三系统）+ 文档；服务端功能与 v1.0 一致 |
| v1.0 | 初始公开版：三服务 compose（nginx + gh-proxy + zot）、一键部署脚本、冒烟、安全加固 |

---

## 目录

1. [项目说明](#1-项目说明)
2. [部署前置条件](#2-部署前置条件)
3. [服务端部署教程](#3-服务端部署教程)
4. [配置说明](#4-配置说明)
5. [启动与验证方式](#5-启动与验证方式)
6. [客户端配置要求](#6-客户端配置要求)
7. [AI Agent 提示词](#7-ai-agent-提示词可直接复制)
8. [项目结构](#8-项目结构)
9. [安全说明](#9-安全说明)
10. [常见问题](#10-常见问题)
11. [升级与回滚](#11-升级与回滚)

---

## 1. 项目说明

### 它做什么

| 通道 | 前缀 | 用途 |
|---|---|---|
| GitHub 加速 | `https://<域名>/gh/<GitHub URL>` | 下载 raw 文件、archive 源码包、Release 资源；`git clone / fetch / ls-remote` 走网关 |
| Docker 镜像缓存 | `https://<域名>/v2/` | Docker Hub 短名透明加速（registry-mirrors）与显式拉取；GHCR 镜像走 `<域名>/ghcr/` 前缀 |

### 架构

```
客户端 ──HTTPS──▶ nginx（边缘：TLS / Basic 鉴权 / 白名单 IP / 限流 / 流式）
                    ├──▶ /gh/  ──▶ gh-proxy（Python 标准库流式代理，防 SSRF 白名单，不落盘不缓存）
                    └──▶ /v2/  ──▶ zot（Docker Registry 镜像缓存，on-demand + 流式，只读）
```

三个容器同属一个 compose 项目；**只有 nginx 对外暴露 80/443**，gh-proxy 与 zot 仅 compose 内网可达（或本机回环），不发布公网端口。

### 核心特性

- **零第三方依赖代理**：`proxy/app.py` 单文件、Python 标准库实现（上游白名单强制 https、防 SSRF、64KiB 流式直写、Range 断点续传、重定向仅跟白名单主机）。
- **镜像缓存**：Zot v2.1.24（digest 固定）按需拉取 + 流式写缓存，retention 24h + GC 周期清理；缓存命中减少回源、规避 Docker Hub 匿名额度（100 次/6h，认证 200 次/6h）。
- **鉴权模型**：`satisfy any` —— 白名单出口 IP 免 Basic，其余来源 Basic（一人一号）；`/v2/` 边缘层只读（push 一律 405），Zot 侧 `anonymousPolicy: read` 双重保证不可写入。
- **错误归一**：全站不给客户端返回 429；限流 / 上游 429 / 5xx 一律归一 503（原因入 `X-Gateway-Reason` 响应头与 `cls=` 日志字段），Docker mirror 可自动回退直连。
- **最小加固**：全部容器 `read_only` + `cap_drop ALL` + `no-new-privileges` + 非 root uid + 内存/cpu/pids 限额 + 日志轮转上限。
- **可重复部署**：`scripts/deploy.sh` 幂等（覆盖配置 → 校验 → 重启 → 冒烟），`scripts/smoke.sh` 14 项冒烟用例。

### 明确不做（设计边界）

- 不缓存 GitHub 任何响应（`/gh/` 纯流式透传）；
- 不代理 GitHub API（`api.github.com`）、网页、gist 网页、私有仓库；
- 不承诺提速（共享出口带宽决定上限；缓存命中仍受服务器出网带宽限制）；
- 无 HA、无多节点（单机部署，适合 1–8 人小团队）。

---

## 2. 部署前置条件

| 项 | 要求 |
|---|---|
| 服务器 | Linux（Debian 12/13、Ubuntu 22.04+ 等），root 或 sudo 用户 |
| 资源 | ≥1 vCPU / ≥1.5GiB 可用内存 / 数据盘 ≥20GiB（缓存用，建议 ≥50GiB） |
| 端口 | 80、443 空闲并可对公网开放（Let's Encrypt 申请证书需要 80；自签名模式可仅 443） |
| 域名 | 一个解析到本机 A 记录的域名（自签名模式也可以先用 IP 直连，但浏览器会告警） |
| 软件 | Docker ≥24、docker compose 插件 ≥2、`bash`、`curl`、`openssl`、`sed`、`ss`（iproute2） |
| 网络 | 服务器需能出网访问 `github.com`、`registry-1.docker.io`、`ghcr.io`（拉取镜像与代理上游） |

---

## 3. 服务端部署教程

以下步骤从 clone 仓库到服务可用。**每一步的占位符**：`<域名>` = 你的域名；`<部署目录>` = 仓库解压/clone 到的路径。

### 第 1 步：获取代码

```bash
git clone https://github.com/<你的GitHub用户名>/dev-accel-selfhost.git
cd dev-accel-selfhost
# 或下载 Release 压缩包解压后进入目录
```

### 第 2 步：配置 .env

```bash
cp .env.example .env
vi .env
```

至少修改 `DOMAIN`（其余保持默认即可）：

```ini
DOMAIN=example.com            # 改成你的域名
BASIC_USER=dev-accel          # Basic 认证用户名
BASIC_PASS=                   # 留空：deploy.sh 首次运行随机生成并在汇总中打印
ALLOW_IPS=                    # 可选：免 Basic 的出口 IP，逗号分隔，如 203.0.113.10,198.51.100.20
TLS_MODE=self-signed          # self-signed（默认，自动生成自签名证书）或 letsencrypt（自备证书）
```

> `BASIC_PASS` 留空时，`deploy.sh` 会随机生成并**只在终端汇总中打印一次**——请立即记录；丢失后可用 `FORCE_NEW_CREDS=1 bash scripts/deploy.sh` 重置。

### 第 3 步：一键部署

```bash
bash scripts/deploy.sh
```

脚本依次执行：前置检查（docker/compose/端口）→ 生成 htpasswd → 生成自签名证书（或沿用 `certs/` 中既有证书）→ 渲染 nginx 配置 → `docker compose up -d` → 等待 `/__health` 就绪 → 14 项冒烟。

**期望输出**（节选）：

```
=== 1/7 前置检查 ===
=== 2/7 凭据（htpasswd） ===
已生成新凭据（用户=dev-accel）
=== 3/7 TLS 证书 ===
已生成自签名证书（有效期 365 天；生产建议换 Let's Encrypt，见 README §6）
=== 4/7 渲染 nginx 配置 ===
compose 配置校验通过
=== 5/7 启动（compose up -d） ===
=== 6/7 等待就绪 ===
网关就绪：/__health -> 200
=== 7/7 冒烟 ===
healthz (200)                                     200
v2 no-auth (401)                                 401
...
================ 部署汇总 ================
DOMAIN=example.com
BASIC_USER=dev-accel
BASIC_PASS=a1b2c3d4e5f6...
GH_PREFIX=https://example.com/gh/
V2_PREFIX=https://example.com/v2/
===========================================
```

### 第 4 步：DNS 生效验证

```bash
# 本机解析确认（部署机上执行）
getent hosts example.com        # 应返回服务器 IP
# 外网验证（任意一台客户端机器）
curl -sk https://example.com/__health        # 期望 200 + "ok"
```

> 部署脚本的就绪探测会先走公网域名，失败时自动回退 `--resolve 127.0.0.1` 本地探测——所以 DNS 未生效也能部署成功，但**客户端必须等 DNS 生效后才能访问**。

### 第 5 步：换 Let's Encrypt 证书（生产推荐）

自签名证书浏览器会告警。生产环境建议：

```bash
# 1) 80 端口已随 compose 开放（ACME webroot 已在配置中）
apt install -y certbot
certbot certonly --webroot -w /var/www/letsencrypt -d example.com --non-interactive --agree-tos -m you@example.com
# 2) 拷贝到项目证书目录（证书文件名必须与 DOMAIN 一致）
cp /etc/letsencrypt/live/example.com/fullchain.pem certs/example.com.pem
cp /etc/letsencrypt/live/example.com/privkey.pem  certs/example.com.key
chmod 644 certs/example.com.pem && chmod 600 certs/example.com.key
# 3) 重跑部署脚本（沿用既有凭据与配置，仅刷新证书）
bash scripts/deploy.sh
```

> 证书续期：可加 cron 每月续期并拷贝后重跑 `deploy.sh`（compose 重启 nginx 加载新证书）。

### 第 6 步：防火墙（如启用）

```bash
# 仅放行 80/443；其余端口保持默认拒绝
ufw allow 80/tcp; ufw allow 443/tcp; ufw enable
```

---

## 4. 配置说明

### 4.1 `.env`（部署输入）

| 变量 | 必填 | 默认 | 说明 |
|---|---|---|---|
| `DOMAIN` | ✅ | — | 网关域名（或服务器 IP；自签名模式下 IP 直连可用） |
| `BASIC_USER` | 否 | `dev-accel` | Basic 认证用户名 |
| `BASIC_PASS` | 否 | 随机生成 | Basic 认证口令；留空则首次部署随机生成 |
| `ALLOW_IPS` | 否 | 空 | 免 Basic 的出口 IP 白名单（逗号分隔）；留空 = 全部走 Basic |
| `TLS_MODE` | 否 | `self-signed` | `self-signed` 自动生成自签名证书；`letsencrypt` 使用 `certs/<DOMAIN>.pem` / `.key`（自备） |

### 4.2 nginx 边缘（`nginx/conf.d/dev-accel.conf.template` 渲染产物）

| 配置点 | 值 | 说明 |
|---|---|---|
| `/gh/` 方法 | GET / HEAD / POST | 覆盖 git clone（POST upload-pack）与下载 |
| `/v2/` 方法 | GET / HEAD / OPTIONS | 其余方法一律 405（只读） |
| 鉴权 | `satisfy any`：`allow-ips.inc` 白名单 ∨ Basic | 白名单 IP 免密；其余来源 Basic |
| 限流 | `/gh/` 10r/s burst 20；`/v2/` 30r/s burst 150 | 超限归一 503（不回 429） |
| 流式 | `proxy_buffering off` + `proxy_max_temp_file_size 0` | 大文件直写，不落盘 |
| 头处理 | 剥离 `Authorization` / `Cookie`；不注入凭据到上游 | 凭据只在边缘消费 |
| 错误归一 | 上游 429/502/504 → 503 + `X-Gateway-Reason` | 客户端可据此判断原因 |
| 日志 | `dev-accel-gh.log` / `dev-accel-v2.log`（含 `cls=` 分类） | 不记 query string |

### 4.3 Zot（`registry/zot/config.json`）

| 配置点 | 值 | 说明 |
|---|---|---|
| 上游 | Docker Hub（根路径 on-demand+stream）、GHCR（`/ghcr` 前缀） | 按需回源，不预同步 |
| retention | 24h + keepTags(最近拉取 6 / 推送 2) | 自动清理未打标签与过期层 |
| GC | `gcInterval 1h`、`gcDelay 30m`、`dedupe true` | 重复层去重 |
| 访问控制 | `anonymousPolicy: read` | 只读；push 由 nginx 405 双重拒绝 |
| 指标 | `/metrics`（Prometheus 格式） | 容器内网可达，可接监控 |

### 4.4 compose 资源限额（`docker-compose.yml`）

| 服务 | 内存 | CPU | 加固 |
|---|---|---|---|
| nginx | 256m | 0.5 | read_only 无（tmpfs cache）、cap_drop ALL、非特权 |
| gh-proxy | 160m | 0.5 | read_only、cap_drop ALL、uid 65534、tmpfs /tmp |
| zot | 512m | 1.0 | read_only、cap_drop ALL、uid 65532、数据盘 `./data/zot` |

> 数据盘水位建议：缓存 ≥36GiB 告警 / ≥42GiB 清理升级（retention 会自动回收，但小盘仍建议监控 `df`）。

---

## 5. 启动与验证方式

### 5.1 常用命令（在项目根目录）

```bash
docker compose ps                          # 三容器状态（nginx/gh-proxy/zot 均 Up）
docker compose logs -f nginx                # 边缘日志
docker compose logs -f gh-proxy
docker compose logs -f zot
bash scripts/smoke.sh                      # 14 项冒烟（口令取自 .env）
bash scripts/deploy.sh                      # 幂等重部署（改配置后重跑即可）
```

### 5.2 验证清单（部署后必跑）

```bash
B=https://example.com                       # 换成你的域名
U=dev-accel                                 # 你的用户名
PW=你的口令

# 1) 健康
curl -s $B/__health                                          # 期望：ok

# 2) GitHub 通道（需 Basic）
curl -s -o /dev/null -w '%{http_code}\n' -u "$U:$PW" \
  $B/gh/https://raw.githubusercontent.com/git/git/master/README.md     # 期望：200
curl -s -u "$U:$PW" -o /dev/null -w '%{http_code}\n' \
  $B/gh/https://github.com/octocat/Hello-World/archive/refs/heads/master.tar.gz   # 期望：200

# 3) Docker 通道
curl -s -o /dev/null -w '%{http_code}\n' -u "$U:$PW" \
  -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
  $B/v2/library/alpine/manifests/latest                                # 期望：200
curl -s -o /dev/null -w '%{http_code}\n' -X POST -u "$U:$PW" \
  $B/v2/library/alpine/blobs/uploads/                                 # 期望：405（只读）

# 4) 安全项
curl -s -o /dev/null -w '%{http_code}\n' -u "$U:$PW" $B/gh/https://example.com/   # 期望：403（防 SSRF）
curl -s -o /dev/null -w '%{http_code}\n' $B/v2/                        # 期望：401（未认证）

# 5) 真实拉取（客户端机器，见 §6 配置后）
docker pull alpine:latest                                             # registry-mirrors 透明加速
docker pull example.com/ghcr/project-zot/zot:v2.1.24-nonroot          # GHCR 显式拉取
```

**通过标准**：`/__health`=200；GitHub raw/archive=200；manifest=200；POST=405；SSRF=403；未认证=401；真实 `docker pull` 成功。

---

## 6. 客户端配置要求

客户端机器需完成两件事：**Git 走 `/gh/`**、**Docker 走 `/v2/`**。以下配置在每台需要加速的机器上执行（占位符：`<网关地址>` = `https://<域名>`，`<用户名>` / `<口令>` = `.env` 中的 Basic 凭据）。

> **跨平台一键配置（推荐）**：`client/` 目录提供 Linux/macOS（`setup.sh`）、Windows（`setup.ps1`）、Android/Termux（`setup-termux.sh`）三个幂等脚本，自动完成下述全部配置并自检。详见 [client/README.md](client/README.md)；下文为手动配置说明（脚本不可用时的兜底）。

### 6.1 Git

```bash
# github.com 的 https 请求全部改走网关
git config --global url."<网关地址>/gh/https://github.com/".insteadOf "https://github.com/"

# 凭据存储（避免每次输入口令）
git config --global credential."<网关地址>".helper "store --file=$HOME/.git-credentials-dev-accel"
printf 'https://%s:%s@%s\n' "<用户名>" "<口令>" "<网关地址去协议部分>" > ~/.git-credentials-dev-accel
chmod 600 ~/.git-credentials-dev-accel

# 验证
git ls-remote https://<网关地址>/gh/https://github.com/git/git.git HEAD
git clone --depth 1 https://<网关地址>/gh/https://github.com/octocat/Hello-World.git
```

### 6.2 Docker

**方式 A：透明加速（Docker Hub 短名）**——编辑 `/etc/docker/daemon.json`：

```json
{
  "registry-mirrors": ["<网关地址>"]
}
```

`systemctl reload docker`（或重启 docker）后 `docker pull alpine:latest` 生效。
> 若出口 IP 已在服务端 `ALLOW_IPS` 白名单内，免 Basic；否则需要方式 B。

**方式 B：显式拉取（任意来源，含 GHCR）**——`~/.docker/config.json`（或 `/root/.docker/config.json`）：

```bash
mkdir -p ~/.docker
AUTH=$(printf '%s' "<用户名>:<口令>" | base64 -w0)
cat > ~/.docker/config.json <<EOF
{
  "auths": {
    "<网关地址去协议部分>": { "auth": "$AUTH" }
  }
}
EOF
chmod 600 ~/.docker/config.json
```

拉取引用（**注意 GHCR 不带 `/v2/` 前缀，Docker 自动补**）：

```bash
docker pull <网关地址去协议>/library/alpine:latest              # Docker Hub
docker pull <网关地址去协议>/ghcr/<owner>/<image>:<tag>          # GHCR
```

### 6.3 curl 快捷函数（可选，加到 `~/.bashrc`）

```bash
ghraw()  { curl -sL -u "<用户名>:<口令>" "<网关地址>/gh/https://raw.githubusercontent.com/$1"; }
ghrel()  { curl -sL -u "<用户名>:<口令>" "<网关地址>/gh/https://github.com/$1/releases/download/$2/$3"; }
```

### 6.4 注意事项

1. 出口 IP 已在白名单 → 免 Basic，但仍建议配置凭据兜底（IP 可能变化）；
2. Docker Hub 匿名额度 100 次/6h（认证 200 次/6h），多人共用注意配额；429 时网关归一 503，Docker 会回退直连；
3. GHCR 镜像必须用 `<网关地址>/ghcr/` 前缀显式拉取，`registry-mirrors` 对其无效；
4. 回退：删除 `insteadOf` 与 `registry-mirrors` 即恢复直连。

---

## 7. AI Agent 提示词（可直接复制）

> 以下两段提示词**复制后把 `{{...}}` 占位符替换成你的实际值**，粘贴给任意 AI Agent（WorkBuddy / Claude / ChatGPT 等）即可由其辅助完成部署与接入。占位符含义见各段开头。

### 7.1 服务端部署提示词

```text
你是一个资深运维助手。请在一台 Linux 服务器上完成 dev-accel 加速网关的部署。

## 占位符（先向我确认或按我提供的值替换）
- {{SERVER_HOST}}     服务器 IP 或域名（SSH 目标）
- {{DOMAIN}}         网关域名（已解析到本服务器 A 记录；如用 IP 直连则填 IP）
- {{BASIC_USER}}     Basic 认证用户名（默认 dev-accel）
- {{BASIC_PASS}}     Basic 认证口令（如未确定，告诉我"随机生成"，部署脚本会生成并打印）
- {{ALLOW_IPS}}      免 Basic 的出口 IP 白名单（逗号分隔；无则留空）

## 背景
dev-accel 是一个自部署的 GitHub/Docker 加速网关：nginx 做边缘（TLS/Basic/白名单/限流/流式），
gh-proxy 是 Python 标准库的单文件流式代理（/gh/ 前缀，防 SSRF 上游白名单），zot 是 Docker
Registry 按需缓存（/v2/ 前缀，只读）。三个容器由 docker compose 管理，只有 nginx 暴露 80/443。

## 任务
1. 在服务器上获取项目代码（git clone 或我提供文件），进入项目根目录。
2. 创建 .env：DOMAIN={{DOMAIN}}，BASIC_USER={{BASIC_USER}}，BASIC_PASS={{BASIC_PASS}}，
   ALLOW_IPS={{ALLOW_IPS}}，TLS_MODE=self-signed。
3. 执行 bash scripts/deploy.sh，确认输出中：前置检查通过、三容器 Up、/__health=200、
   冒烟全部通过（200/401/403/404/405/206 与标注一致）。
4. 执行 §5.2 验证清单（把 {{DOMAIN}} 代入），逐项报告结果；任何失败项给出原因与修复动作。
5. 输出部署汇总：网关地址、Basic 凭据、GH_PREFIX、V2_PREFIX、白名单状态。
6. 安全确认：gh-proxy 与 zot 未发布公网端口（docker compose ps / ss -lntp 只有 80/443 对外）。

## 约束
- 不修改 docker-compose.yml 的资源限额与安全加固项；不改 proxy/app.py 的白名单默认值。
- 部署失败时先看 docker compose logs 定位，不要盲目重试；需要回滚时执行
  docker compose down 并保留 .env 与 certs/。
- 全程用 bash；需要 sudo 时先向我确认。
```

### 7.2 客户端配置提示词

```text
你是一个运维助手。请在这台机器上完成 dev-accel 加速网关的客户端接入。

## 占位符（先向我确认或按我提供的值替换）
- {{GATEWAY}}     网关地址，形如 https://example.com
- {{USERNAME}}    Basic 认证用户名（默认 dev-accel）
- {{PASSWORD}}    Basic 认证口令
- {{MY_IP}}       本机出口 IP（执行 curl -s ifconfig.me 获取；用于判断是否已在服务端白名单）

## 背景
服务端已部署 dev-accel：GitHub 加速前缀 {{GATEWAY}}/gh/（把任意 GitHub URL 接在后面），
Docker 镜像缓存前缀 {{GATEWAY}}/v2/（Docker Hub 短名透明加速；GHCR 镜像用
{{GATEWAY去掉https前缀}}/ghcr/<owner>/<image>:<tag> 显式拉取）。

## 任务
**首选（推荐）：跨平台一键脚本**——按本机系统执行（幂等、自带验证清单、支持 --dry-run 演练）：
- Linux/macOS：`bash client/setup.sh -g {{GATEWAY}} -u {{USERNAME}}`（口令交互输入）
- Windows：`powershell -ExecutionPolicy Bypass -File client\setup.ps1 -Gateway {{GATEWAY}}`
- Android/Termux：`bash client/setup-termux.sh -g {{GATEWAY}}`（无 Docker daemon，仅 GitHub 加速）
脚本执行成功后跳过下面 1–3 步；仅在脚本不可用时按以下手动步骤配置。

### 1. Git
a) git config --global url."{{GATEWAY}}/gh/https://github.com/".insteadOf "https://github.com/"
b) git config --global credential."{{GATEWAY}}".helper "store --file=$HOME/.git-credentials-dev-accel"
c) 写入凭据文件（chmod 600）：格式 https://{{USERNAME}}:{{PASSWORD}}@{{GATEWAY去掉https://部分}}
d) 验证：git ls-remote {{GATEWAY}}/gh/https://github.com/git/git.git HEAD 成功

### 2. Docker
a) ~/.docker/config.json（chmod 600）：auths 中 {{GATEWAY去掉https://部分}} 的 auth =
   base64("{{USERNAME}}:{{PASSWORD}}")；如使用 systemd 管理的 docker daemon，
   /etc/docker/daemon.json 增加 registry-mirrors: ["{{GATEWAY}}"] 并 systemctl reload docker
b) 验证：docker pull alpine:latest 成功；docker pull {{GATEWAY去掉https://部分}}/ghcr/project-zot/zot:v2.1.24-nonroot 成功

### 3. 验证清单（逐项报告）
| 检查项 | 期望 |
|--------|------|
| curl -s {{GATEWAY}}/__health | 200 + ok |
| curl -s -o /dev/null -w '%{http_code}' -u "{{USERNAME}}:{{PASSWORD}}" {{GATEWAY}}/gh/https://raw.githubusercontent.com/git/git/master/README.md | 200 |
| git clone --depth 1 {{GATEWAY}}/gh/https://github.com/octocat/Hello-World.git /tmp/test-clone | 成功 |
| docker pull alpine:latest | 成功 |
| docker pull {{GATEWAY去掉https://部分}}/ghcr/project-zot/zot:v2.1.24-nonroot | 成功 |

## 注意
1. 若 {{MY_IP}} 已在服务端白名单，/gh/ 与 /v2/ 免 Basic；否则必须带凭据，否则 401。
2. 401/403 时先核对凭据与白名单，不要反复重试。
3. Docker Hub 匿名额度 100 次/6h（认证 200 次/6h）；429 被网关归一为 503，Docker 会回退直连。
4. GHCR 引用不要带 /v2/ 前缀（Docker 自动补，带了会变 /v2/v2/...）。
5. 如需回退：删除 insteadOf 配置、移除 registry-mirrors、删凭据文件。
```

---

## 8. 项目结构

```
dev-accel-selfhost/
├── README.md                        # 本文件（含部署教程与 AI 提示词）
├── LICENSE                          # MIT
├── .env.example                     # 部署输入模板（复制为 .env）
├── .gitignore                       # 忽略 .env / 凭据 / 证书 / 数据 / 渲染产物
├── docker-compose.yml               # 三服务：nginx + gh-proxy + zot（限额与加固内联）
├── proxy/
│   └── app.py                       # GitHub 流式代理（标准库单文件，支持 ALLOWED_HOSTS 环境变量扩展）
├── registry/
│   └── zot/
│       └── config.json             # Zot：Docker Hub 根路径 + GHCR /ghcr 前缀，retention/GC/只读
├── nginx/
│   └── conf.d/
│       └── dev-accel.conf.template # nginx 边缘模板（占位符渲染）
├── client/                          # 跨平台客户端一键配置（v1.1+）
│   ├── README.md                    # 跨平台配置文档（Linux/macOS/Windows/Android）
│   ├── setup.sh                     # Linux / macOS 客户端配置（幂等 + dry-run + 自检）
│   ├── setup.ps1                    # Windows 客户端配置（PowerShell，幂等 + DryRun + 自检）
│   └── setup-termux.sh              # Android / Termux 客户端配置（仅 GitHub 加速）
└── scripts/
    ├── deploy.sh                    # 一键部署：检查→凭据→证书→渲染→compose up→就绪→冒烟
    └── smoke.sh                     # 14 项冒烟（口令从 .env 读取）
```

运行时生成（已 gitignore）：`.env`、`htpasswd/.htpasswd`、`certs/`、`data/zot/`、`nginx/conf.d/dev-accel.conf`、`nginx/conf.d/allow-ips.inc`。

---

## 9. 安全说明

- **代理白名单**：`/gh/` 上游仅允许 `github.com` / `codeload.github.com` / `*.githubusercontent.com` / `gist*`；其余一律 403（不解析 DNS、不外连），重定向仅跟白名单主机（≤5 跳）。可用环境变量 `ALLOWED_HOSTS` / `ALLOWED_SUFFIXES` 扩展（逗号分隔，合并默认值）。
- **凭据**：Basic 口令以 APR1 哈希存于 `htpasswd/.htpasswd`（600）；边缘消费后**永不向 GitHub/Zot 转发 Authorization/Cookie**。
- **端口暴露**：仅 nginx 80/443；gh-proxy、zot 不发布端口（compose 内网）。
- **只读缓存**：`/v2/` 边缘 405 + Zot `anonymousPolicy: read` 双重拒绝写入。
- **加固基线**：read_only、cap_drop ALL、no-new-privileges、非 root uid、内存/cpu/pids 限额、json-file 日志上限。
- **日志**：不记录 query string（含 URL 内嵌凭据的风险面）；日志轮转 10m×3。
- **提示**：自签名证书仅供内网/测试；公网使用请换 Let's Encrypt（§3 第 5 步）。

---

## 10. 常见问题

| 现象 | 原因与处理 |
|---|---|
| `/gh/` 401 | 未带 Basic 且出口 IP 不在白名单：客户端配置凭据（§6.1）或把出口 IP 加入服务端 `ALLOW_IPS` 后重跑 `deploy.sh` |
| `/v2/` 401 | 同上（Docker 显式拉取需 `~/.docker/config.json` 凭据；registry-mirrors 透明拉取需白名单） |
| `docker pull` 报 `manifestsunknown` / 引用错误 | GHCR 引用应为 `<网关去协议>/ghcr/<owner>/<image>:<tag>`，**不要带 `/v2/` 前缀** |
| 503 + `X-Gateway-Reason: upstream_429` | Docker Hub 限流：等 2 小时或配置认证凭据提升额度（200 次/6h） |
| 503 + `upstream_5xx` | 上游不可达：查 `docker compose logs zot`；服务器出网问题查 `curl -s https://registry-1.docker.io/v2/` |
| 浏览器证书告警 | 自签名证书：按 §3 第 5 步换 Let's Encrypt |
| 大文件下载中断 | 客户端网络问题；网关支持 Range，可断点续传（curl `-C -`） |
| 缓存占满磁盘 | `du -sh data/zot`；retention 24h 自动回收；建议数据盘 ≥50GiB 并监控水位 |

---

## 11. 升级与回滚

```bash
# 升级：拉取新代码后重跑部署（幂等）
git pull && bash scripts/deploy.sh

# 回滚（停止并移除全部容器与网络，保留数据/凭据/证书）
docker compose down
# 完全清理（含缓存数据，谨慎）
# docker compose down && rm -rf data/zot

# 仅重置 Basic 凭据
FORCE_NEW_CREDS=1 bash scripts/deploy.sh
```

> 升级前建议备份 `data/zot`（镜像缓存）与 `.env`；compose 配置变更会重建容器（数据卷不受影响）。
