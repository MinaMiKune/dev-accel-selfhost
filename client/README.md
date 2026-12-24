# 客户端跨平台配置 · dev-accel

> 一键把本机接入 dev-accel 加速网关：**GitHub 走 `/gh/`、Docker 走 `/v2/`**。
> 支持 **Linux / macOS**（`setup.sh`）、**Windows**（`setup.ps1`）、**Android/Termux**（`setup-termux.sh`）。
> 三个脚本均**幂等**（重复执行只补缺失配置）并带**演练模式**（`--dry-run` / `-DryRun`，不落真实盘）。

---

## 1. 快速开始

### Linux / macOS

```bash
# 安装 git（如未装）
sudo apt install -y git curl jq        # Debian/Ubuntu；macOS: brew install git curl jq

bash client/setup.sh -g https://example.com -u dev-accel
# 口令不写命令行（不进 history），脚本会交互提示输入；或 -p 口令
```

### Windows（PowerShell，普通用户即可）

```powershell
powershell -ExecutionPolicy Bypass -File client\setup.ps1 -Gateway https://example.com
# 口令同样交互提示输入；PS7+ 自动跳过自签证书校验，PS5.1 回退直连
```

### Android / Termux

```bash
pkg update && pkg install git curl
bash client/setup-termux.sh -g https://example.com
# 已知限制：Termux 无 Docker daemon，仅 GitHub 加速生效
```

> 网关自签证书（`TLS_MODE=self-signed`）时：Linux/macOS 验证加 `-k`；Windows 用 PS7 或信任证书后重跑。

## 2. 脚本做了什么（各系统落点）

| 动作 | Linux | macOS | Windows | Android/Termux |
|---|---|---|---|---|
| Git `insteadOf`：`https://github.com/` → `<网关>/gh/https://github.com/` | `~/.gitconfig` | `~/.gitconfig` | `%USERPROFILE%\.gitconfig` | `~/.gitconfig` |
| Git 凭据文件（600） | `~/.git-credentials-dev-accel` | 同左 | `%USERPROFILE%\.git-credentials-dev-accel` | `~/.git-credentials-dev-accel` |
| Docker 透明加速 `registry-mirrors` | `/etc/docker/daemon.json` + `systemctl reload docker` | `~/.docker/daemon.json`（重启 Docker Desktop 生效） | `%USERPROFILE%\.docker\daemon.json` + 重启 Docker 服务 | **不可用（无 daemon）** |
| Docker 显式拉取凭据 | `~/.docker/config.json` | 同左 | `%USERPROFILE%\.docker\config.json` | 不可用 |
| curl 快捷函数 `ghraw/ghrel/gharchive` | `~/.bashrc` | `~/.zshrc`（按 $SHELL 探测） | `$PROFILE`（PowerShell 函数） | `~/.bashrc` |

## 3. 参数

| 参数 | bash 脚本 | PowerShell | 说明 |
|---|---|---|---|
| 网关 | `-g https://…`（必填） | `-Gateway https://…`（必填） | 部署时的 `DOMAIN` |
| 用户名 | `-u dev-accel`（默认） | `-User dev-accel`（默认） | `.env` 的 `BASIC_USER` |
| 口令 | `-p …` 或交互输入 | `-Pass …` 或交互输入 | `.env` 的 `BASIC_PASS` |
| 演练 | `--dry-run` | `-DryRun` | 写入隔离目录，不动真实配置 |
| 覆盖 | `--force` | `-Force` | 重写已存在的 insteadOf / registry-mirrors |
| 跳过自检 | `--skip-verify` | `-SkipVerify` | 只写配置不验证 |

## 4. 验证清单（脚本末尾自动执行）

| 检查项 | 期望 |
|---|---|
| `GET <网关>/__health` | 200 |
| `GET <网关>/gh/https://raw.githubusercontent.com/git/git/master/README.md`（带 Basic） | 200 |
| `git ls-remote <网关>/gh/https://github.com/git/git.git HEAD` | 成功 |
| `GET <网关>/v2/library/alpine/manifests/latest`（带 Basic） | 200 |
| 未认证 `GET <网关>/v2/` | 401 |

## 5. 回退

```bash
# Linux/macOS/Termux
git config --global --unset url."https://example.com/gh/https://github.com/".insteadOf
# 删除 ~/.git-credentials-dev-accel、~/.docker/config.json 中该网关条目、
# daemon.json 的 registry-mirrors 数组项，source 掉 rc 文件中的函数块
```

```powershell
# Windows
git config --global --unset url."https://example.com/gh/https://github.com/".insteadOf
# 删除 %USERPROFILE%\.git-credentials-dev-accel、.docker\config.json 条目、
# .docker\daemon.json 的 registry-mirrors 项，删 $PROFILE 中函数块
```

## 6. 已知限制

1. **Android 无 Docker daemon**：Docker 通道不可用，仅 GitHub 加速生效（脚本会明确提示）。
2. **Windows Docker Desktop 与 Linux 路径不同**：脚本已按系统自动适配（`%USERPROFILE%\.docker\daemon.json` + 重启 `com.docker.service`）；WSL2 内的 Docker 引擎请在 WSL 内跑 `setup.sh`。
3. **服务端白名单 IP 免 Basic**：出口 IP 固定者可只配 `registry-mirrors` 免凭据；脚本仍会写凭据兜底（IP 可能变化）。
4. **Docker Hub 匿名额度 100 次/6h**（认证 200 次/6h）团队共享；429 被网关归一 503，Docker 自动回退直连（大陆通常不通，属预期）。
5. **GHCR 镜像**需显式拉取 `<网关去协议>/ghcr/<owner>/<image>:<tag>`，`registry-mirrors` 对其无效。
6. **自签证书**：脚本验证环节会告警；生产请按主 README §3 第 5 步换 Let's Encrypt。
