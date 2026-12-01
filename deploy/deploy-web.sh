#!/usr/bin/env bash
# ==============================================================================
# AikSteinsGrimoire 前端一键部署脚本
#
# 流程：npm run build -> 同步 dist 到运行区 web/ -> 安装 nginx 配置 -> reload -> 探活
#
# 用法：
#   bash deploy/deploy-web.sh              # 构建并部署
#   bash deploy/deploy-web.sh --skip-build # 跳过构建，直接同步现有 dist/
# ==============================================================================
set -euo pipefail

# ---------------------------- 配置 ----------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
WEB_SRC="${PROJECT_DIR}/grimoire-web"              # 前端源码（代码区，/mnt/d）
RUN_DIR="${HOME}/AikSteinsGrimoire"                # 运行区（ext4）
WEB_ROOT="${RUN_DIR}/web"                          # nginx 的 root
NGINX_CONF_SRC="${SCRIPT_DIR}/nginx-grimoire-web.conf"
NGINX_CONF_DST="/etc/nginx/conf.d/grimoire-web.conf"
WEB_PORT=19999
BACKEND_PORT=9999
HEALTH_TIMEOUT=30

# ---------------------------- 参数 ----------------------------
SKIP_BUILD=0
for arg in "$@"; do
    case "${arg}" in
        --skip-build) SKIP_BUILD=1 ;;
        -h|--help)    sed -n '2,11p' "$0"; exit 0 ;;
        *)            echo "未知参数: ${arg}" >&2; exit 2 ;;
    esac
done

# ---------------------------- 输出 ----------------------------
if [ -t 1 ]; then
    C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_DIM=$'\033[2m'; C_END=$'\033[0m'
else
    C_OK=''; C_WARN=''; C_ERR=''; C_DIM=''; C_END=''
fi
info() { printf '%s[info]%s %s\n' "${C_DIM}" "${C_END}" "$*"; }
ok()   { printf '%s[ ok ]%s %s\n' "${C_OK}" "${C_END}" "$*"; }
warn() { printf '%s[warn]%s %s\n' "${C_WARN}" "${C_END}" "$*"; }
die()  { printf '%s[fail]%s %s\n' "${C_ERR}" "${C_END}" "$*" >&2; exit 1; }

# ------------------------- 前置检查 -------------------------
[ -d "${WEB_SRC}" ] || die "找不到前端目录 ${WEB_SRC}"
command -v npm >/dev/null 2>&1 || die "npm 不在 PATH 里"
command -v nginx >/dev/null 2>&1 || die "nginx 不可用"

# ---------------------------- 构建 ----------------------------
if [ "${SKIP_BUILD}" -eq 0 ]; then
    info "构建前端：${WEB_SRC}"
    cd "${WEB_SRC}"
    [ -d node_modules ] || die "缺 node_modules，先执行 npm install"
    if ! npm run build > /tmp/grimoire-web-build.log 2>&1; then
        echo "--- 构建日志尾部 ---"
        tail -n 40 /tmp/grimoire-web-build.log
        die "前端构建失败，完整日志见 /tmp/grimoire-web-build.log"
    fi
    ok "前端构建完成"
else
    info "跳过构建（--skip-build）"
fi

DIST="${WEB_SRC}/dist"
[ -f "${DIST}/index.html" ] || die "找不到 ${DIST}/index.html"

# ------------------------- 同步到运行区 -------------------------
mkdir -p "${WEB_ROOT}"
# 清空旧产物（保留目录本身）；${WEB_ROOT:?} 防止变量为空时误删
find "${WEB_ROOT}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cp -r "${DIST}/." "${WEB_ROOT}/"
# nginx 以 www-data 运行，需保证可读
chmod -R a+rX "${WEB_ROOT}"
ok "static 已同步 → ${WEB_ROOT}（$(find "${WEB_ROOT}" -type f | wc -l) 个文件）"

# nginx 以独立用户运行（本机是 nginx），需要能穿透 home 目录读到 WEB_ROOT。
# /home/<user> 默认 750，给 o+x 只放开"穿越"，不放开列目录。
if ! sudo -u nginx test -r "${WEB_ROOT}/index.html" 2>/dev/null; then
    info "为 nginx 放开 home 目录穿透权限"
    chmod o+x "$(dirname "${RUN_DIR}")"
    sudo -u nginx test -r "${WEB_ROOT}/index.html" 2>/dev/null \
        || die "nginx 仍无法读取 ${WEB_ROOT}/index.html，请检查目录权限"
fi

# --------------------------- nginx ---------------------------
if [ ! -f "${NGINX_CONF_DST}" ]; then
    info "安装 nginx 配置"
    sudo cp -f "${NGINX_CONF_SRC}" "${NGINX_CONF_DST}"
    sudo chmod 644 "${NGINX_CONF_DST}"
else
    # 配置源有更新时同步（保持与仓库一致）
    if ! cmp -s "${NGINX_CONF_SRC}" "${NGINX_CONF_DST}"; then
        info "nginx 配置有更新，重新安装"
        sudo cp -f "${NGINX_CONF_SRC}" "${NGINX_CONF_DST}"
        sudo chmod 644 "${NGINX_CONF_DST}"
    fi
fi

sudo nginx -t >/dev/null 2>&1 || { sudo nginx -t; die "nginx 配置校验失败"; }
sudo systemctl reload nginx
ok "nginx 已 reload"

# ---------------------------- 探活 ----------------------------
wait_healthy() {
    local i=0
    while [ "${i}" -lt "${HEALTH_TIMEOUT}" ]; do
        # -f：4xx/5xx 视为失败，避免"403/500 也报就绪"的假阳性
        if curl -sf -o /dev/null --max-time 2 "http://127.0.0.1:${WEB_PORT}/"; then
            return 0
        fi
        i=$((i + 1)); sleep 1
    done
    return 1
}

if wait_healthy; then
    ok "前端已就绪（http://127.0.0.1:${WEB_PORT}/，API 反代 → ${BACKEND_PORT}）"
else
    die "前端探活失败，检查 nginx 与 ${WEB_ROOT} 权限"
fi
