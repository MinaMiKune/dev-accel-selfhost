#!/usr/bin/env bash
# ============================================================================
# dev-accel 客户端一键配置（Android / Termux）
# ----------------------------------------------------------------------------
# 功能：GitHub 走网关 /gh/、Git 凭据存储、快捷函数。
# 已知限制：Termux 无 Docker daemon，Docker 加速通道不可用（仅 GitHub 加速生效）。
#
# 用法（在 Termux 内）：
#   pkg update && pkg install git curl
#   bash client/setup-termux.sh -g https://example.com [-u dev-accel] [-p 口令]
#   bash client/setup-termux.sh -g https://example.com --dry-run     # 演练
#
# 参数同 setup.sh：-g 网关（必填） / -u 用户名 / -p 口令 / --dry-run / --force
# ============================================================================
set -euo pipefail

GH_USER="dev-accel"
GH_PASS=""
DRYRUN=0
FORCE=0
SKIP_VERIFY=0
GATEWAY=""

usage() { sed -n '3,16p' "$0" >&2; exit 2; }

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

[ -n "$GATEWAY" ] || { echo "错误：必须用 -g 指定网关地址" >&2; exit 2; }
case "$GATEWAY" in
  https://*) : ;;
  *) echo "错误：网关必须是 https:// 开头" >&2; exit 2 ;;
esac

GH_HOST="${GATEWAY#https://}"
GH_PREFIX="${GATEWAY}/gh/"
DRY_ROOT="${HOME:-/}/.dev-accel-dryrun"
if [ "$DRYRUN" = 1 ]; then mkdir -p "$DRY_ROOT"; fi

say()  { printf '\n=== %s ===\n' "$*"; }
ok()   { printf '  [OK]   %s\n' "$*"; }
info() { printf '  [i]    %s\n' "$*"; }
warn() { printf '  [!]    %s\n' "$*"; }

if [ -z "$GH_PASS" ] && [ -t 0 ]; then
  read -r -s -p "  请输入 Basic 口令（输入不回显）: " GH_PASS
  printf '\n'
fi

# ----------------------------------------------------------------------------
# 0. 前置检查
# ----------------------------------------------------------------------------
say "0/4 前置检查"
command -v git >/dev/null 2>&1 || { echo "  [X] 未找到 git：pkg install git" >&2; exit 1; }
ok "git: $(git --version)"
command -v curl >/dev/null 2>&1 || { echo "  [X] 未找到 curl：pkg install curl" >&2; exit 1; }
ok "curl: $(curl --version | head -1)"
info "Android/Termux 无 Docker daemon —— Docker 加速通道不可用，仅配置 GitHub 加速"

if [ "$DRYRUN" = 0 ]; then
  curl -sS --max-time 10 -o /dev/null "${GATEWAY}/__health" 2>/dev/null && ok "网关 __health 可达" || warn "网关 __health 探测失败（网络/DNS/自签证书？）"
fi

# ----------------------------------------------------------------------------
# 1. Git：github.com 全部改走网关 /gh/
# ----------------------------------------------------------------------------
say "1/4 Git 配置"
git config --global "url.${GH_PREFIX}https://github.com/".insteadOf "https://github.com/" && ok "insteadOf 已配置"
CRED_FILE="$HOME/.git-credentials-dev-accel"
if [ "$DRYRUN" = 1 ]; then CRED_FILE="$DRY_ROOT/.git-credentials-dev-accel"; fi
git config --global "credential.${GATEWAY}".helper "store --file=$CRED_FILE" && ok "credential store -> $CRED_FILE"
printf 'https://%s:%s@%s\n' "$GH_USER" "$GH_PASS" "$GH_HOST" > "$CRED_FILE"
chmod 600 "$CRED_FILE"
ok "凭据文件已写入（600）"

# ----------------------------------------------------------------------------
# 2. 快捷函数（Termux 默认 bash → ~/.bashrc）
# ----------------------------------------------------------------------------
say "2/4 快捷函数"
RC_FILE="$HOME/.bashrc"
if [ "$DRYRUN" = 1 ]; then RC_FILE="$DRY_ROOT/.bashrc"; fi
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
# 3. 验证清单
# ----------------------------------------------------------------------------
if [ "$SKIP_VERIFY" = 1 ]; then
  say "3/4 验证（已按 --skip-verify 跳过）"
else
  say "3/4 验证清单"
  pass=0; fail=0
  check() {
    if eval "$2" >/dev/null 2>&1; then ok "$1"; pass=$((pass+1)); else warn "$1 失败"; fail=$((fail+1)); fi
  }
  CURL_AUTH="curl -sS --max-time 20 -u $GH_USER:$GH_PASS"
  check "网关健康 __health=200"  "$CURL_AUTH -o /dev/null -w '%{http_code}' $GATEWAY/__health | grep -q 200"
  check "GitHub raw=200"         "$CURL_AUTH -o /dev/null -w '%{http_code}' ${GH_PREFIX}https://raw.githubusercontent.com/git/git/master/README.md | grep -q 200"
  check "git ls-remote 走网关"   "git ls-remote ${GH_PREFIX}https://github.com/git/git.git HEAD"
  printf '\n  验证结果: %d 通过 / %d 失败\n' "$pass" "$fail"
fi

# ----------------------------------------------------------------------------
# 4. 汇总
# ----------------------------------------------------------------------------
say "4/4 汇总"
cat <<EOF
  网关地址   : $GATEWAY
  GitHub前缀 : $GH_PREFIX
  用户名     : $GH_USER
  Git凭据    : $CRED_FILE
  快捷函数   : $RC_FILE
  已知限制   : Android 无 Docker daemon，Docker 通道不可用
EOF
if [ "$DRYRUN" = 1 ]; then
  echo "  （演练模式：写入均在 $DRY_ROOT，未改动真实配置）"
else
  echo "  回退：git config --global --unset url.${GH_PREFIX}https://github.com/.insteadOf"
fi
