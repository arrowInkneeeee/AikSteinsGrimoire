#!/usr/bin/env bash
# ==============================================================================
# AikSteinsGrimoire 一键部署脚本
#
# 流程：构建 -> 备份旧 jar -> 原子替换 -> 同步 config/ -> 重启服务 -> 轮询探活 -> 失败自动回滚
# 首次运行会自动安装 systemd 服务（sudo 免密时）。
#
# 用法：
#   bash deploy/deploy.sh                # 增量构建后部署
#   bash deploy/deploy.sh --clean        # 先 mvn clean（改了 pom 依赖时用）
#   bash deploy/deploy.sh --skip-build   # 跳过构建，直接用现有 target jar 部署
#   bash deploy/deploy.sh --no-restart   # 只构建并替换文件，不重启服务
# ==============================================================================
set -euo pipefail

# ---------------------------- 配置 ----------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"     # /mnt/d/JeBrainsWorkSpace/AikSteinsGrimoire
RUN_DIR="${HOME}/AikSteinsGrimoire"               # 运行区（ext4，不在 DrvFs 上）
JAR_NAME="aik-steins-grimoire.jar"
SERVICE_NAME="grimoire"
APP_PORT=9999                                      # 兜底值；下面会从 application.yml 动态解析
HEALTH_TIMEOUT=90                                  # 探活最长等待秒数
MVN_FALLBACK="/mnt/d/service/apache/apache-maven-3.6.3/bin/mvn"
# 项目级 settings：覆盖全局 settings.xml 里 Windows 形式的 localRepository 与不可达内网 mirror
MAVEN_SETTINGS="${SCRIPT_DIR}/settings-local.xml"

# ---------------------------- 参数 ----------------------------
DO_CLEAN=0
SKIP_BUILD=0
NO_RESTART=0
for arg in "$@"; do
    case "${arg}" in
        --clean)      DO_CLEAN=1 ;;
        --skip-build) SKIP_BUILD=1 ;;
        --no-restart) NO_RESTART=1 ;;
        -h|--help)    sed -n '2,13p' "$0"; exit 0 ;;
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
command -v java >/dev/null 2>&1 || die "java 不在 PATH 里"
command -v curl >/dev/null 2>&1 || die "curl 不可用，探活需要它"

if [ ! -d "${RUN_DIR}" ]; then
    info "创建运行目录 ${RUN_DIR}"
    mkdir -p "${RUN_DIR}/logs" "${RUN_DIR}/conf"
fi

# 端口从 application.yml 的 server.port 动态解析（只认 server 段下 2 空格缩进的那行，
# 避免误匹配其他段里的 port，例如 ssh 配置的 port: 22）
APP_YML="${PROJECT_DIR}/src/main/resources/application.yml"
if [ -f "${APP_YML}" ]; then
    _port=$(grep -A30 '^server:' "${APP_YML}" 2>/dev/null \
        | grep -E '^[[:space:]]{2}port:' | head -1 | awk '{print $2}' | tr -d '[:space:]')
    [ -n "${_port}" ] && APP_PORT="${_port}"
fi
info "目标端口 ${APP_PORT}（来自 application.yml server.port）"

if command -v mvn >/dev/null 2>&1; then
    MVN="$(command -v mvn)"
elif [ -x "${MVN_FALLBACK}" ]; then
    MVN="${MVN_FALLBACK}"
else
    die "找不到 mvn（PATH 里没有，${MVN_FALLBACK} 也不存在）"
fi

# ---------------------------- 构建 ----------------------------
if [ "${SKIP_BUILD}" -eq 0 ]; then
    info "开始构建：${PROJECT_DIR}"
    cd "${PROJECT_DIR}"
    MVN_SETTINGS_ARGS=()
    [ -f "${MAVEN_SETTINGS}" ] && MVN_SETTINGS_ARGS=(-s "${MAVEN_SETTINGS}")
    BUILD_ARGS=("${MVN_SETTINGS_ARGS[@]}" -DskipTests package)
    [ "${DO_CLEAN}" -eq 1 ] && BUILD_ARGS=(clean "${BUILD_ARGS[@]}")
    if ! "${MVN}" "${BUILD_ARGS[@]}" > /tmp/grimoire-build.log 2>&1; then
        echo "--- 构建日志尾部 ---"
        tail -n 40 /tmp/grimoire-build.log
        die "构建失败，完整日志见 /tmp/grimoire-build.log"
    fi
    ok "构建完成"
else
    info "跳过构建（--skip-build）"
fi

# ------------------------- 校验产物 -------------------------
SRC_JAR="${PROJECT_DIR}/target/${JAR_NAME}"
[ -f "${SRC_JAR}" ] || die "找不到构建产物 ${SRC_JAR}（检查 pom.xml 的 <finalName>）"

SRC_SIZE=$(stat -c%s "${SRC_JAR}")
[ "${SRC_SIZE}" -gt 1048576 ] || die "产物只有 ${SRC_SIZE} 字节，疑似构建异常"
info "产物 ${JAR_NAME} 大小 $((SRC_SIZE / 1024 / 1024))MB"

# ------------------- 备份 + 原子替换 -------------------
DEST_JAR="${RUN_DIR}/${JAR_NAME}"
BAK_JAR="${RUN_DIR}/${JAR_NAME}.bak"

if [ -f "${DEST_JAR}" ]; then
    cp -f "${DEST_JAR}" "${BAK_JAR}"
    info "已备份旧版本 → ${JAR_NAME}.bak"
else
    info "首次部署，无旧版本可备份"
fi

# 同目录临时文件 + mv：同一文件系统内 mv 是原子的，避免 JVM 读到半截 jar
cp -f "${SRC_JAR}" "${DEST_JAR}.new"
mv -f "${DEST_JAR}.new" "${DEST_JAR}"
ok "jar 已替换 → ${DEST_JAR}"

# 同步 config/（Aspose 许可证等运行时配置）；应用按 WorkingDirectory 下的 config/ 查找
if [ -d "${PROJECT_DIR}/config" ]; then
    mkdir -p "${RUN_DIR}/config"
    for f in "${PROJECT_DIR}/config/"*.xml; do
        [ -f "${f}" ] || continue
        case "${f}" in *.example) continue ;; esac
        cp -f "${f}" "${RUN_DIR}/config/"
    done
    info "已同步 config/ → ${RUN_DIR}/config/"
fi

# ------------------------- 服务注册 -------------------------
UNIT_SRC="${SCRIPT_DIR}/${SERVICE_NAME}.service"
UNIT_DST="/etc/systemd/system/${SERVICE_NAME}.service"

if [ ! -f "${UNIT_DST}" ]; then
    [ -f "${UNIT_SRC}" ] || die "未找到 ${UNIT_SRC}，无法安装服务"
    info "安装 systemd 服务 ${SERVICE_NAME}"
    sudo cp -f "${UNIT_SRC}" "${UNIT_DST}"
    sudo chmod 644 "${UNIT_DST}"   # /mnt/d 上文件是 777，装进 /etc 后修正
    sudo systemctl daemon-reload
    sudo systemctl enable "${SERVICE_NAME}" >/dev/null
    ok "服务已注册并设为开机自启"
fi

if [ "${NO_RESTART}" -eq 1 ]; then
    ok "已完成构建与替换（--no-restart），未重启服务"
    exit 0
fi

# ---------------------------- 探活 ----------------------------
# 端口能建立连接并返回 HTTP 响应就算起来了（404/401/500 都算，说明 Tomcat 已就绪）
wait_healthy() {
    local i=0
    while [ "${i}" -lt "${HEALTH_TIMEOUT}" ]; do
        if curl -s -o /dev/null --max-time 2 "http://127.0.0.1:${APP_PORT}/" 2>/dev/null; then
            return 0
        fi
        i=$((i + 1))
        [ $((i % 10)) -eq 0 ] && info "  等待启动… ${i}s / ${HEALTH_TIMEOUT}s"
        sleep 1
    done
    return 1
}

info "重启服务 ${SERVICE_NAME}"
sudo systemctl restart "${SERVICE_NAME}"
START_TS=${SECONDS}

if wait_healthy; then
    ok "服务已就绪（127.0.0.1:${APP_PORT} 可访问，耗时 $((SECONDS - START_TS))s）"
    sudo systemctl is-active "${SERVICE_NAME}" | sed "s/^/     状态: /"
    exit 0
fi

# ---------------------------- 回滚 ----------------------------
warn "探活超时（${HEALTH_TIMEOUT}s），准备回滚"
if [ -f "${BAK_JAR}" ]; then
    mv -f "${BAK_JAR}" "${DEST_JAR}"
    info "已恢复上一版本 jar"
    sudo systemctl restart "${SERVICE_NAME}"
    if wait_healthy; then
        warn "回滚成功，服务已恢复为上一版本"
    else
        warn "回滚后仍探活失败，请手动检查"
    fi
else
    warn "没有备份可回滚（首次部署）"
fi

echo "--- 最近 40 行日志（journalctl -u ${SERVICE_NAME}）---"
sudo journalctl -u "${SERVICE_NAME}" -n 40 --no-pager 2>/dev/null || true
exit 1
