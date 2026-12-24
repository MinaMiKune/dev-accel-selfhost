#!/usr/bin/env bash
# ============================================================================
# dev-accel 客户端一键配置（Linux / macOS）
# ----------------------------------------------------------------------------
# 功能：GitHub 走网关 /gh/、Docker 走网关 /v2/（透明加速 + 显式拉取）、
#       curl 快捷函数。幂等：重复执行只补缺失配置，不重复追加。
#
# 用法：
#   bash client/setup.sh -g https://example.com [-u dev-accel] [-p 口令]
#   GATEWAY=https://example.com bash client/setup.sh        # 环境变量也行
#   bash client/setup.sh -g https://example.com --dry-run  # 只演练不落盘
#   bash client/setup.sh -g https://example.com --force     # 重写已有配置
#
# 参数：
#   -g GATEWAY   网关地址（必填，如 https://example.com）
#   -u USER      Basic 用户名（默认 dev-accel）
#   -p PASS      Basic 口令（不填则交互输入；勿写进命令行历史）
#   --dry-run    演练模式：所有写入改道 $HOME/.dev-accel-dryrun/
#   --force      覆盖已存在的 insteadOf / registry-mirrors 配置
#   --skip-verify 跳过末尾自检
# ============================================================================
set -euo pipefail

GH_USER="dev-accel"
GH_PASS=""
DRYRUN=0
FORCE=0
SKIP_VERIFY=0
GATEWAY=""

usage() {
  sed -n '3,20p' "$0" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    -g) GATEWAY="${2:-}"; shift 2 ;;
    -u) GH_USER="${2:-}"; shift 2 ;;
    -p) GH_PASS="${2:-}"; shift 2 ;;
    --dry-run) DRYRUN=1; shift ;;
    --force) FORCE=1; shift ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    -h|--help) usage ;;
    *) echo "未知参数: $1" >&2; usage ;;
  esac
done

[ -n "$GATEWAY" ] || { echo "错误：必须用 -g 指定网关地址，如 -g https://example.com" >&2; exit 2; }
case "$GATEWAY" in
  https://*) : ;;
  *) echo "错误：网关必须是 https:// 开头（当前：$GATEWAY）" >&2; exit 2 ;;
esac

GH_HOST="${GATEWAY#https://}"          # example.com
GH_PREFIX="${GATEWAY}/gh/"             # https://example.com/gh/
DRY_ROOT="${HOME:-~}/.dev-accel-dryrun"
if [ "$DRYRUN" = 1 ]; then mkdir -p "$DRY_ROOT"; fi

if [ "$DRYRUN" = 1 ]; then
  echo "=== 演练模式（--dry-run）：写入隔离目录 $DRY_ROOT，不改动真实配置 ==="
  DRY_GITCONFIG="$DRY_ROOT/.gitconfig"
  DRY_BASHRC="$DRY_ROOT/.bashrc"
  DRY_ZSHRC="$DRY_ROOT/.zshrc"
  DRY_DOCKER_DAEMON="$DRY_ROOT/etc-docker/daemon.json"
  DRY_DOCKER_CONFIG="$DRY_ROOT/.docker/config.json"
  DRY_CRED="$DRY_ROOT/.git-credentials-dev-accel"
  mkdir -p "$DRY_ROOT/etc-docker" "$DRY_ROOT/.docker"
else
  DRY_GITCONFIG="$HOME/.gitconfig"
  DRY_BASHRC="$HOME/.bashrc"
  DRY_ZSHRC="$HOME/.zshrc"
  DRY_DOCKER_DAEMON="/etc/docker/daemon.json"
  DRY_DOCKER_CONFIG="$HOME/.docker/config.json"
  DRY_CRED="$HOME/.git-credentials-dev-accel"
fi

say()  { printf '\n=== %s ===\n' "$*"; }
ok()   { printf '  [OK]   %s\n' "$*"; }
info() { printf '  [i]    %s\n' "$*"; }
warn() { printf '  [!]    %s\n' "$*"; }

# 交互输入口令（不在命令行历史留痕）
if [ -z "$GH_PASS" ]; then
  if [ -t 0 ]; then
    read -r -s -p "  请输入 Basic 口令（输入不回显）: " GH_PASS
    printf '\n'
  else
    echo "  [!] 非交互环境未提供口令，凭据文件将只含用户名；请用 -p 重跑" >&2
  fi
fi

# ----------------------------------------------------------------------------
# 0. 前置检查
# ----------------------------------------------------------------------------
say "0/5 前置检查"
command -v git >/dev/null 2>&1 || { echo "  [X] 未找到 git，请先安装 git" >&2; exit 1; }
ok "git: $(git --version)"

if [ "$DRYRUN" = 0 ]; then
  if ! curl -sS --max-time 10 -o /dev/null "${GATEWAY}/__health" 2>/dev/null; then
    warn "网关 __health 探测失败（可能 DNS 未生效/自签证书/网络受限）"
  else
    ok "网关 __health 可达"
  fi
fi

# ----------------------------------------------------------------------------
# 1. Git：github.com 全部改走网关 /gh/
# ----------------------------------------------------------------------------
say "1/5 Git 配置"
git config --global "url.${GH_PREFIX}https://github.com/".insteadOf "https://github.com/" && ok "insteadOf 已配置: https://github.com/ -> ${GH_PREFIX}https://github.com/"

git config --global "credential.${GATEWAY}".helper "store --file=$DRY_CRED" && ok "credential store -> $DRY_CRED"
printf 'https://%s:%s@%s\n' "$GH_USER" "$GH_PASS" "$GH_HOST" > "$DRY_CRED"
[ "$DRYRUN" = 0 ] && chmod 600 "$DRY_CRED"
ok "凭据文件已写入（600）"

# ----------------------------------------------------------------------------
# 2. Docker 透明加速（registry-mirrors）
# ----------------------------------------------------------------------------
say "2/5 Docker 配置"
if command -v docker >/dev/null 2>&1; then
  ok "docker: $(docker --version 2>/dev/null || echo present)"
else
  warn "未找到 docker，跳过 Docker 配置（GitHub 加速不受影响）"
fi

if command -v docker >/dev/null 2>&1 && { [ -f "$DRY_DOCKER_DAEMON" ] || [ "$DRYRUN" = 1 ] || [ "$FORCE" = 1 ]; }; then
  # 合并写入 registry-mirrors（保留既有其他键）
  [ "$DRYRUN" = 0 ] && mkdir -p "$(dirname "$DRY_DOCKER_DAEMON")"
  if command -v jq >/dev/null 2>&1 && [ -f "$DRY_DOCKER_DAEMON" ]; then
    jq --arg m "$GATEWAY" '.registry-mirrors = ((.registry-mirrors // []) + [$m] | unique)' "$DRY_DOCKER_DAEMON" > "$DRY_DOCKER_DAEMON.new" 2>/dev/null || \
      printf '{\n  "registry-mirrors": ["%s"]\n}\n' "$GATEWAY" > "$DRY_DOCKER_DAEMON.new"
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$DRY_DOCKER_DAEMON" "$GATEWAY" > "$DRY_DOCKER_DAEMON.new" <<'PY'
import json, sys, os
p, m = sys.argv[1], sys.argv[2]
try:
    with open(p) as f: cfg = json.load(f)
except Exception:
    cfg = {}
mirrors = cfg.get("registry-mirrors", [])
if m not in mirrors: mirrors.append(m)
cfg["registry-mirrors"] = mirrors
os.makedirs(os.path.dirname(p), exist_ok=True)
json.dump(cfg, open(p, "w"), indent=2)
PY
  else
    printf '{\n  "registry-mirrors": ["%s"]\n}\n' "$GATEWAY" > "$DRY_DOCKER_DAEMON.new"
  fi
  if [ "$DRYRUN" = 0 ]; then
    cat "$DRY_DOCKER_DAEMON.new" > "$DRY_DOCKER_DAEMON"
    chmod 644 "$DRY_DOCKER_DAEMON"
    ok "daemon.json registry-mirrors 已写入: $DRY_DOCKER_DAEMON"
  else
    ok "daemon.json registry-mirrors 已写入（演练）: $DRY_DOCKER_DAEMON.new"
  fi
  rm -f "$DRY_DOCKER_DAEMON.new"

  if [ "$DRYRUN" = 0 ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker 2>/dev/null; then
      if [ "$(id -u)" = 0 ] || sudo -n true 2>/dev/null; then
        (sudo -n systemctl reload docker 2>/dev/null || systemctl reload docker) && ok "docker daemon 已 reload" || warn "docker reload 失败，请手动 systemctl reload docker"
      else
        warn "systemd docker 已运行但当前非 root：需手动执行 sudo systemctl reload docker"
      fi
    elif [ "$(uname -s)" = "Darwin" ]; then
      info "macOS Docker Desktop：重启 Docker Desktop 后生效（或 docker restart）"
    else
      info "docker daemon 未运行：启动后 registry-mirrors 自动生效"
    fi
  fi
else
  warn "未找到 $DRY_DOCKER_DAEMON（Docker Desktop 请确认 ~/.docker/daemon.json 路径）"
fi

# 显式拉取凭据（非白名单出口 IP 必需）
mkdir -p "$(dirname "$DRY_DOCKER_CONFIG")"
AUTH_B64=$(printf '%s' "$GH_USER:$GH_PASS" | base64 -w0)
if command -v python3 >/dev/null 2>&1; then
  python3 - "$DRY_DOCKER_CONFIG" "$GH_HOST" "$AUTH_B64" >/dev/null <<'PY'
import json, sys, os
p, host, auth = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(p) as f: cfg = json.load(f)
except Exception:
    cfg = {}
auths = cfg.setdefault("auths", {})
auths[host] = {"auth": auth}
os.makedirs(os.path.dirname(p), exist_ok=True)
json.dump(cfg, open(p, "w"), indent=2)
PY
else
  printf '{\n  "auths": {\n    "%s": { "auth": "%s" }\n  }\n}\n' "$GH_HOST" "$AUTH_B64" > "$DRY_DOCKER_CONFIG"
fi
[ "$DRYRUN" = 0 ] && chmod 600 "$DRY_DOCKER_CONFIG"
ok "~/.docker/config.json 凭据已写入（显式拉取可用）"

# ----------------------------------------------------------------------------
# 3. curl / wget 快捷函数（写 rc 文件）
# ----------------------------------------------------------------------------
say "3/5 快捷函数"
RC_FILE=""
case "$(basename "${SHELL:-bash}")" in
  zsh)  RC_FILE="$DRY_ZSHRC" ;;
  *)    RC_FILE="$DRY_BASHRC" ;;
esac
touch "$RC_FILE"
FUNC_MARK="# >>> dev-accel functions >>>"
if ! grep -q "$FUNC_MARK" "$RC_FILE"; then
  cat >> "$RC_FILE" <<EOF

$FUNC_MARK
ghraw()  { curl -sL -u "$GH_USER:$GH_PASS" "${GH_PREFIX}https://raw.githubusercontent.com/\$1"; }
ghrel()  { curl -sL -u "$GH_USER:$GH_PASS" "${GH_PREFIX}https://github.com/\$1/releases/download/\$2/\$3"; }
gharchive() { curl -sL -u "$GH_USER:$GH_PASS" "${GH_PREFIX}https://github.com/\$1/archive/\$2"; }
# <<< dev-accel functions <<<
EOF
  ok "快捷函数已追加到 $RC_FILE（source 后生效）"
else
  ok "快捷函数已存在（幂等跳过）"
fi

# ----------------------------------------------------------------------------
# 4. 验证清单
# ----------------------------------------------------------------------------
if [ "$SKIP_VERIFY" = 1 ]; then
  say "4/5 验证（已按 --skip-verify 跳过）"
else
  say "4/5 验证清单"
  pass=0; fail=0
  check() { # $1=名称 $2=命令
    if eval "$2" >/dev/null 2>&1; then ok "$1"; pass=$((pass+1)); else warn "$1 失败"; fail=$((fail+1)); fi
  }
  CURL_AUTH="curl -sS --max-time 20 -u $GH_USER:$GH_PASS"
  check "网关健康 __health=200"        "$CURL_AUTH -o /dev/null -w '%{http_code}' $GATEWAY/__health | grep -q 200"
  check "GitHub raw=200"               "$CURL_AUTH -o /dev/null -w '%{http_code}' ${GH_PREFIX}https://raw.githubusercontent.com/git/git/master/README.md | grep -q 200"
  check "GitHub archive=200"           "$CURL_AUTH -o /dev/null -w '%{http_code}' ${GH_PREFIX}https://github.com/octocat/Hello-World/archive/refs/heads/master.tar.gz | grep -q 200"
  check "git ls-remote 走网关成功"      "git ls-remote ${GH_PREFIX}https://github.com/git/git.git HEAD"
  check "Docker manifest=200"          "$CURL_AUTH -o /dev/null -w '%{http_code}' -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' $GATEWAY/v2/library/alpine/manifests/latest | grep -q 200"
  check "未认证 /v2/ = 401"            "curl -sS --max-time 20 -o /dev/null -w '%{http_code}' $GATEWAY/v2/ | grep -q 401"
  printf '\n  验证结果: %d 通过 / %d 失败\n' "$pass" "$fail"
  [ "$fail" -gt 0 ] && warn "存在失败项：若为自签证书请加 curl -k；其余见 README §10"
fi

# ----------------------------------------------------------------------------
# 5. 汇总
# ----------------------------------------------------------------------------
say "5/5 汇总"
cat <<EOF
  网关地址   : $GATEWAY
  GitHub前缀 : $GH_PREFIX
  Docker前缀 : $GATEWAY/v2/
  用户名     : $GH_USER
  Git凭据    : $DRY_CRED
  Docker凭据 : $DRY_DOCKER_CONFIG
  快捷函数   : $RC_FILE
EOF
if [ "$DRYRUN" = 1 ]; then
  echo "  （演练模式：以上写入均在 $DRY_ROOT，未改动真实配置）"
else
  echo "  回退：删除 insteadOf（git config --global --unset url.${GH_PREFIX}https://github.com/.insteadOf）并移除 registry-mirrors"
fi
