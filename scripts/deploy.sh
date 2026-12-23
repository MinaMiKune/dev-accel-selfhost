#!/usr/bin/env bash
# deploy.sh — dev-accel 自部署版一键部署
# 用法：
#   1) cp .env.example .env 并编辑（至少改 DOMAIN）
#   2) bash scripts/deploy.sh
# 幂等：可重复执行（渲染配置 → compose up -d → 冒烟）。
set -Eeuo pipefail
cd "$(dirname "$0")/.."

die() { echo "!!! $*"; exit 1; }

# ---- 0. 载入 .env ----
if [ ! -f .env ]; then
  echo "!!! 未找到 .env —— 请先执行： cp .env.example .env 并编辑（至少修改 DOMAIN）"
  exit 1
fi
set -a; . ./.env; set +a
: "${DOMAIN:?DOMAIN 未设置}"

ALLOW_IPS="${ALLOW_IPS:-}"
HTPASSWD_FILE="/etc/nginx/htpasswd/.htpasswd"
TLS_CERT="/etc/nginx/certs/${DOMAIN}.pem"
TLS_KEY="/etc/nginx/certs/${DOMAIN}.key"

echo "=== 1/7 前置检查 ==="
command -v docker >/dev/null || die "未安装 docker"
docker compose version >/dev/null 2>&1 || die "未安装 docker compose 插件"
ss -lntp 2>/dev/null | grep -E ':80 |:443 ' && die "80/443 已被占用（请先释放或改 compose 端口映射）"
mkdir -p nginx/conf.d certs htpasswd data/zot

echo "=== 2/7 凭据（htpasswd） ==="
if [ ! -s htpasswd/.htpasswd ] || [ "${FORCE_NEW_CREDS:-0}" = "1" ]; then
  [ -n "${BASIC_PASS:-}" ] || BASIC_PASS=$(openssl rand -hex 10)
  HASH=$(printf '%s' "$BASIC_PASS" | openssl passwd -apr1 -stdin)
  printf '%s:%s\n' "${BASIC_USER:-dev-accel}" "$HASH" > htpasswd/.htpasswd
  chmod 600 htpasswd/.htpasswd
  CREDS_SHOWN=1
  echo "已生成新凭据（用户=${BASIC_USER:-dev-accel}）"
else
  echo "沿用已有 htpasswd（如需重置：FORCE_NEW_CREDS=1 重新执行）"
fi

echo "=== 3/7 TLS 证书 ==="
if [ ! -f certs/${DOMAIN}.pem ] || [ ! -f certs/${DOMAIN}.key ]; then
  if ! openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
      -keyout certs/${DOMAIN}.key -out certs/${DOMAIN}.pem \
      -subj "/CN=${DOMAIN}" \
      -addext "subjectAltName=DNS:${DOMAIN}" 2>/dev/null; then
    # 旧版 openssl 无 -addext：退化为无 SAN 自签名（浏览器告警，功能不受影响）
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
      -keyout certs/${DOMAIN}.key -out certs/${DOMAIN}.pem \
      -subj "/CN=${DOMAIN}" 2>/dev/null || die "openssl 证书生成失败"
    echo "（openssl 版本较旧，证书无 SAN，浏览器会告警；建议换 Let's Encrypt，见 README §6）"
  fi
  echo "已生成自签名证书（有效期 365 天；生产建议换 Let's Encrypt，见 README §6）"
else
  echo "沿用已有证书"
fi

echo "=== 4/7 渲染 nginx 配置 ==="
# 白名单 IP 片段（include 引入；为空时写入注释占位）
if [ -n "$ALLOW_IPS" ]; then
  printf '%s\n' "$ALLOW_IPS" | tr ',' '\n' | sed 's/^/allow /; s/$;/;/' > nginx/conf.d/allow-ips.inc
else
  printf '# 未配置 ALLOW_IPS：全部来源走 Basic 认证\n' > nginx/conf.d/allow-ips.inc
fi
sed -e "s|\${DOMAIN}|${DOMAIN}|g" \
    -e "s|\${HTPASSWD_FILE}|${HTPASSWD_FILE}|g" \
    -e "s|\${TLS_CERT}|${TLS_CERT}|g" \
    -e "s|\${TLS_KEY}|${TLS_KEY}|g" \
    < nginx/conf.d/dev-accel.conf.template > nginx/conf.d/dev-accel.conf
docker compose config --quiet && echo "compose 配置校验通过"

echo "=== 5/7 启动（compose up -d） ==="
if ! docker compose --env-file .env up -d; then
  echo "!!! 启动失败，回滚（移除本配置并停服务）"
  rm -f nginx/conf.d/dev-accel.conf
  docker compose --env-file .env down --remove-orphans || true
  exit 1
fi

echo "=== 6/7 等待就绪 ==="
ok=0
for i in $(seq 1 30); do
  code=$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "https://${DOMAIN}/__health" 2>/dev/null || true)
  if [ "$code" != "200" ]; then
    code=$(curl -sk -m 5 --resolve "${DOMAIN}:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://${DOMAIN}/__health" 2>/dev/null || true)
  fi
  [ "$code" = "200" ] && { ok=1; break; }
  sleep 1
done
[ "$ok" = "1" ] || { docker compose --env-file .env logs --tail 30; die "服务未就绪（/__health 非 200）"; }
echo "网关就绪：/__health -> 200"

echo "=== 7/7 冒烟 ==="
bash scripts/smoke.sh || echo "!!! 冒烟存在失败项，请查看上方输出"

echo ""
echo "================ 部署汇总 ================"
echo "DOMAIN=${DOMAIN}"
echo "BASIC_USER=${BASIC_USER:-dev-accel}"
if [ "${CREDS_SHOWN:-0}" = "1" ]; then
  echo "BASIC_PASS=${BASIC_PASS:-（沿用既有凭据，请自行记录）}"
else
  echo "BASIC_PASS=（本次未生成新凭据，沿用 htpasswd/.htpasswd 中既有记录）"
fi
echo "GH_PREFIX=https://${DOMAIN}/gh/"
echo "V2_PREFIX=https://${DOMAIN}/v2/"
echo "ALLOW_IPS=${ALLOW_IPS:-（无，全部走 Basic）}"
echo "证书=${TLS_MODE:-self-signed}"
echo "==========================================="
