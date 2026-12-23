#!/usr/bin/env bash
# smoke.sh — dev-accel 自部署版冒烟验证
# 用法：bash scripts/smoke.sh   （自动读取 .env；也可 PW=xxx U=yyy 手动覆盖）
set -u
cd "$(dirname "$0")/.."

if [ -f .env ]; then set -a; . ./.env; set +a; fi
B=${B:-"https://${DOMAIN:-localhost}"}
PW=${PW:-${BASIC_PASS:-}}
U=${U:-${BASIC_USER:-dev-accel}}
C="--noproxy *"
chk() { printf '%-44s %s\n' "$1" "$2"; }
code() { curl -s $C -m 30 -o /dev/null -w '%{http_code}' "$@"; }

if [ -z "$PW" ]; then
  echo "（未提供口令，仅运行免认证项）"
fi

chk "healthz (200)"          "$(code "$B/__health")"
if [ -n "$PW" ]; then
  chk "v2 no-auth (401)"       "$(code "$B/v2/")"
  chk "v2 wrong pass (401)"    "$(code -u "$U:wrong" "$B/v2/")"
  chk "v2 auth root (200)"     "$(code -u "$U:$PW" "$B/v2/")"
  chk "v2 manifest (200)"      "$(code -u "$U:$PW" -H 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json' "$B/v2/library/alpine/manifests/latest")"
  chk "v2 HEAD manifest (200)" "$(code -I -u "$U:$PW" -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' "$B/v2/library/alpine/manifests/latest")"
  chk "v2 POST (405)"          "$(code -u "$U:$PW" -X POST "$B/v2/library/alpine/blobs/uploads/")"
  chk "gh no-auth (401)"       "$(code "$B/gh/https://github.com/octocat/Hello-World/archive/refs/heads/master.tar.gz")"
  chk "gh archive auth (200)"  "$(code -u "$U:$PW" "$B/gh/https://github.com/octocat/Hello-World/archive/refs/heads/master.tar.gz")"
  chk "gh raw auth (200)"      "$(code -u "$U:$PW" "$B/gh/https://github.com/octocat/Hello-World/raw/master/README")"
  chk "range 0-99 (206)"       "$(code -u "$U:$PW" -r 0-99 "$B/gh/https://raw.githubusercontent.com/git/git/master/README.md")"
  chk "ssrf example (403)"     "$(code -u "$U:$PW" "$B/gh/https://example.com/")"
  chk "ssrf localhost (403)"   "$(code -u "$U:$PW" "$B/gh/http://127.0.0.1:15000/v2/")"
  chk "ssrf github@evil (403)" "$(code -u "$U:$PW" "$B/gh/https://github.com@evil.com/x")"
  chk "wrong pass (401)"       "$(code -u "$U:wrong" "$B/gh/https://github.com/octocat/Hello-World/archive/refs/heads/master.tar.gz")"
  chk "404 passthrough (404)"  "$(code -u "$U:$PW" "$B/gh/https://github.com/octocat/no-such-repo-xyz-123")"
fi
echo "（全部期望：200/401/403/404/405/206 与标注一致即通过）"
