#!/bin/bash
#
# Charon Proxy 反向代理 - 一键安装脚本（Rootless Podman 版）
# 适用系统: Debian / Ubuntu / Fedora / RHEL 系
#
# 以普通用户运行，脚本内部仅在必要时使用 sudo。
# 服务为用户级 systemd 服务: systemctl --user status charon-proxy
#
# 注意: 服务名和容器名统一使用 charon-proxy，避免与 strongSwan 的 charon 守护进程冲突
#

set -euo pipefail

# ==============================================================================
# 🎯 配置区域
# ==============================================================================

CHARON_BASE_DIR="/opt/podman/charon-proxy"
CHARON_ENV_FILE="$CHARON_BASE_DIR/charon-proxy.env"
CHARON_SERVICE_NAME="charon-proxy"
TIMEZONE="Asia/Shanghai"
CHARON_IMAGE="docker.io/styxworks/charon:latest"

CURRENT_USER="$(whoami)"
USER_UID="$(id -u)"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$USER_UID}"

REGISTRY_MIRRORS=(
  "docker.xuanyuan.me"
  "docker.m.daocloud.io"
  "docker.1ms.run"
)

# ==============================================================================
# 🚀 脚本主体
# ==============================================================================

echo "🔧 开始配置 Charon Proxy 反向代理..."
echo "   用户: $CURRENT_USER (UID: $USER_UID)"
echo "   集中目录: $CHARON_BASE_DIR"
echo "   服务名: $CHARON_SERVICE_NAME"
echo ""

# ==============================================================================
# ⚠️  root 用户检测
# ==============================================================================

if [[ "$USER_UID" -eq 0 ]]; then
    echo "❌ 本脚本只用于 Rootless Podman，请用普通用户运行（不要加 sudo）。"
    echo "   需要 root 运行请使用 install-rootful-podman-charon.sh。"
    exit 1
fi

# ==============================================================================
# 🔁 识别旧版系统级安装
# ==============================================================================

LEGACY_SERVICE="/etc/systemd/system/$CHARON_SERVICE_NAME.service"
LEGACY_SOCKET="/etc/systemd/system/$CHARON_SERVICE_NAME.socket"

if [[ -e "$LEGACY_SERVICE" || -L "$LEGACY_SERVICE" || -e "$LEGACY_SOCKET" || -L "$LEGACY_SOCKET" ]]; then
    if ! grep -q 'Rootless Podman' "$LEGACY_SERVICE" 2>/dev/null \
        || ! grep -qx "User=$CURRENT_USER" "$LEGACY_SERVICE"; then
        echo "❌ 本机已有系统级 $CHARON_SERVICE_NAME 服务，且不是当前用户的旧版 rootless 安装"
        echo "   （可能是 rootful 版，或由其他用户安装）。两者共用目录和名称，脚本退出，未做任何修改。"
        echo "   请查看: systemctl cat $CHARON_SERVICE_NAME.service"
        exit 1
    fi
    echo "⚠️  检测到旧版系统级安装。需要停用并删除 /etc/systemd/system 中的旧单元（需 sudo），"
    echo "   再改装为用户级服务。密钥和数据保留，代理会短暂中断。"
    MIGRATE=""
    read -t 30 -r -p "   继续迁移？(y/N) [30秒后默认 N]: " MIGRATE || true
    case "$MIGRATE" in
        [yY][eE][sS]|[yY]) ;;
        *) echo "   已取消，未做任何修改。"; exit 0 ;;
    esac
    sudo systemctl disable --now "$CHARON_SERVICE_NAME.socket" "$CHARON_SERVICE_NAME.service" 2>/dev/null || true
    sudo rm -f "$LEGACY_SERVICE" "$LEGACY_SOCKET"
    sudo systemctl daemon-reload
    echo "   ✅ 旧单元已移除"
fi

# ==============================================================================
# 🔍 询问是否启用本地容器发现
# ==============================================================================

echo ""
echo "🔍 是否启用本地容器自动发现？"
echo "   此功能允许 Charon Proxy 自动检测本机上的容器并为其创建代理规则。"
echo "   如果你只代理远程主机（如内网服务器）上的服务，无需启用。"
echo ""
read -t 15 -r -p "   启用容器自动发现？(y/N) [15秒后默认 N]: " ENABLE_DISCOVERY || true
case "${ENABLE_DISCOVERY:-}" in
    [yY][eE][sS]|[yY])
        ENABLE_DISCOVERY=true
        echo "   ✅ 将启用容器自动发现"
        ;;
    *)
        ENABLE_DISCOVERY=false
        echo "   ℹ️  跳过容器自动发现（跨主机场景下的推荐配置）"
        ;;
esac

# ------------------------------------------------------------------------------
# 1. 安装 Podman 与 podman-compose
# ------------------------------------------------------------------------------
echo ""
echo "📦 [1/8] 检查并安装 Podman 与 podman-compose..."

if ! command -v podman &> /dev/null; then
    sudo apt update -qq
    sudo apt install -y podman
else
    echo "   ✅ Podman 已安装: $(podman --version)"
fi

if ! command -v podman-compose &> /dev/null; then
    sudo apt install -y podman-compose
else
    echo "   ✅ podman-compose 已安装"
fi

if ! command -v docker &> /dev/null; then
    sudo apt install -y podman-docker
fi

# ------------------------------------------------------------------------------
# 2. 配置 Rootless 权限
# ------------------------------------------------------------------------------
echo ""
echo "🔐 [2/8] 配置 Rootless 权限..."

if ! grep -q "^$CURRENT_USER:" /etc/subuid 2>/dev/null; then
    sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$CURRENT_USER"
else
    echo "   ✅ subuid/subgid 映射已存在"
fi

for binary in /usr/bin/newuidmap /usr/bin/newgidmap; do
    if [[ ! -f "$binary" ]]; then
        echo "   ❌ 错误: $binary 不存在，请先安装 uidmap"
        exit 1
    fi
    [[ -u "$binary" ]] || sudo chmod u+s "$binary"
done
echo "   ✅ newuidmap/newgidmap SUID 权限正常"

sudo loginctl enable-linger "$CURRENT_USER"
echo "   ✅ Lingering 已启用"

# ------------------------------------------------------------------------------
# 3. 配置国内镜像加速器
# ------------------------------------------------------------------------------
echo ""
echo "🌐 [3/8] 配置 Podman 国内镜像加速器..."

# 写入当前用户的 drop-in，不覆盖系统的 /etc/containers/registries.conf
MIRROR_CONF="${XDG_CONFIG_HOME:-$HOME/.config}/containers/registries.conf.d/99-charon-mirrors.conf"
mkdir -p "$(dirname "$MIRROR_CONF")"
{
  echo '# 由 install-podman-charon.sh 生成'
  echo '[[registry]]'
  echo 'prefix = "docker.io"'
  echo 'location = "docker.io"'
  for mirror in "${REGISTRY_MIRRORS[@]}"; do
    echo ''
    echo '[[registry.mirror]]'
    echo "location = \"$mirror\""
  done
} > "$MIRROR_CONF"

echo "   ✅ 已写入 $MIRROR_CONF"

# ------------------------------------------------------------------------------
# 4. 启用 Podman Socket (仅在启用容器发现时)
# ------------------------------------------------------------------------------
echo ""
echo "🔌 [4/8] 配置 Podman Socket..."

if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    systemctl --user enable --now podman.socket
    PODMAN_SOCK_PATH="$XDG_RUNTIME_DIR/podman/podman.sock"
    [[ -S "$PODMAN_SOCK_PATH" ]] || { echo "   ❌ socket 文件不存在: $PODMAN_SOCK_PATH"; exit 1; }
    echo "   ✅ Podman socket 就绪: $PODMAN_SOCK_PATH"
else
    PODMAN_SOCK_PATH=""
    echo "   ℹ️  已跳过（未启用容器自动发现）"
fi

# ------------------------------------------------------------------------------
# 5. 创建集中管理目录
# ------------------------------------------------------------------------------
echo ""
echo "📁 [5/8] 创建集中管理目录..."

if [[ ! -d "$CHARON_BASE_DIR" || ! -O "$CHARON_BASE_DIR" ]]; then
    sudo mkdir -p "$CHARON_BASE_DIR"
    sudo chown "$USER_UID:$(id -g)" "$CHARON_BASE_DIR"
fi
mkdir -p "$CHARON_BASE_DIR/charon-data"

echo "   ✅ 目录已创建: $CHARON_BASE_DIR"

# ------------------------------------------------------------------------------
# 6. 管理密钥文件 (.env)
# ------------------------------------------------------------------------------
echo ""
echo "🔑 [6/8] 管理密钥文件..."

if [[ -f "$CHARON_ENV_FILE" ]]; then
    echo "   ⏳ 检测到已存在的密钥文件: $CHARON_ENV_FILE"

    if grep -q '^CHARON_JWT_SECRET=.\+' "$CHARON_ENV_FILE" && \
       grep -q '^CHARON_ENCRYPTION_KEY=.\+' "$CHARON_ENV_FILE"; then
        echo "   ✅ 密钥文件格式正确，将直接使用现有密钥。"
        echo "   ℹ️  迁移时请确保此文件与 charon-data 目录一同复制。"
    else
        echo ""
        echo "   ❌ 错误: 密钥文件存在，但格式不符合要求。"
        echo "      文件必须包含以下两行（值不能为空）："
        echo "        CHARON_JWT_SECRET=<密钥>"
        echo "        CHARON_ENCRYPTION_KEY=<密钥>"
        echo ""
        echo "      为避免破坏现有数据，脚本将退出。"
        echo "      如果你确认要重新生成密钥（会导致现有加密数据无法解密），"
        echo "      请手动删除或重命名该文件后重新运行脚本："
        echo "        mv $CHARON_ENV_FILE ${CHARON_ENV_FILE}.bak"
        exit 1
    fi
else
    echo "   ⏳ 未检测到密钥文件，正在生成新密钥..."

    NEW_JWT_SECRET="$(openssl rand -hex 32)"
    NEW_ENCRYPTION_KEY="$(openssl rand -base64 32)"

    cat > "$CHARON_ENV_FILE" <<EOF
# Charon Proxy 密钥文件 - 请妥善备份，勿泄露
# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')
CHARON_JWT_SECRET=$NEW_JWT_SECRET
CHARON_ENCRYPTION_KEY=$NEW_ENCRYPTION_KEY
EOF

    chmod 600 "$CHARON_ENV_FILE"

    echo "   ✅ 已生成新密钥并保存至: $CHARON_ENV_FILE"
    echo "   🔐 请务必备份此文件！丢失 CHARON_ENCRYPTION_KEY 将无法解密已有数据。"
fi

if [[ ! -r "$CHARON_ENV_FILE" ]]; then
    echo "   ❌ 错误: 密钥文件不可读，请检查权限。"
    exit 1
fi

# ------------------------------------------------------------------------------
# 7. 预先拉取 Charon 镜像
# ------------------------------------------------------------------------------
echo ""
echo "📥 [7/8] 预先拉取 Charon 镜像..."

if podman image exists "$CHARON_IMAGE" 2>/dev/null; then
    echo "   ✅ 镜像已存在"
else
    if ! podman pull "$CHARON_IMAGE"; then
        echo "   ❌ 镜像拉取失败"
        exit 1
    fi
    echo "   ✅ 镜像拉取成功"
fi

# ------------------------------------------------------------------------------
# 8. 生成用户级 Systemd 单元并启动
# ------------------------------------------------------------------------------
echo ""
echo "⚙️  [8/8] 生成用户级 Systemd 单元并启动..."

# 容器内路径与官方 compose 一致 (/var/run/docker.sock)
# TODO(verify): ALLOW_DOCKER_SOCK_GID_0 不在官方 compose 中，仅见于镜像入口脚本的告警逻辑
if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    DISCOVERY_ARG="-e ALLOW_DOCKER_SOCK_GID_0=true -v $PODMAN_SOCK_PATH:/var/run/docker.sock:ro"
else
    DISCOVERY_ARG=""
fi

UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UNIT_FILE="$UNIT_DIR/$CHARON_SERVICE_NAME.service"
mkdir -p "$UNIT_DIR"

OLD_UNIT="$(cat "$UNIT_FILE" 2>/dev/null || true)"
WAS_ACTIVE=false
if systemctl --user is-active --quiet "$CHARON_SERVICE_NAME.service"; then
    WAS_ACTIVE=true
fi

# ExecStart 写成单行，避免续行遇到空变量时断裂
cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Charon Proxy Reverse Proxy (Rootless Podman)

[Service]
Type=notify
NotifyAccess=all
Environment=PODMAN_SYSTEMD_UNIT=%n
Restart=on-failure
RestartSec=5
TimeoutStartSec=600
ExecStart=$(command -v podman) run --rm --replace --name $CHARON_SERVICE_NAME --network=host --sdnotify=conmon --env-file $CHARON_ENV_FILE $DISCOVERY_ARG -v $CHARON_BASE_DIR/charon-data:/app/data:U -e TZ=$TIMEZONE $CHARON_IMAGE
ExecStop=$(command -v podman) stop -t 10 $CHARON_SERVICE_NAME

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user reset-failed "$CHARON_SERVICE_NAME.service" 2>/dev/null || true
systemctl --user enable --now "$CHARON_SERVICE_NAME.service"

# enable --now 不会重启已在运行的服务；配置有变化时询问是否重启
if [[ "$WAS_ACTIVE" == "true" && "$OLD_UNIT" != "$(cat "$UNIT_FILE")" ]]; then
    echo "⚠️  服务配置已变化，当前运行的仍是旧容器。重启会短暂中断代理（数据保留）。"
    RESTART_NOW=""
    read -t 30 -r -p "   现在重启？(y/N) [30秒后默认 N]: " RESTART_NOW || true
    case "$RESTART_NOW" in
        [yY][eE][sS]|[yY]) systemctl --user restart "$CHARON_SERVICE_NAME.service" ;;
        *) echo "   ℹ️  稍后手动执行: systemctl --user restart $CHARON_SERVICE_NAME.service" ;;
    esac
fi

sleep 3
if ! systemctl --user is-active --quiet "$CHARON_SERVICE_NAME.service"; then
    echo "   ❌ 服务未能启动，最近日志："
    journalctl --user -u "$CHARON_SERVICE_NAME.service" -n 30 --no-pager || true
    exit 1
fi

echo ""
echo "=========================================="
echo "✅ Charon Proxy 配置完成！"
echo "=========================================="
echo ""
echo "📌 管理界面:  http://你的服务器IP:8080"
echo "📌 服务名:    $CHARON_SERVICE_NAME"
echo "📌 密钥文件:  $CHARON_ENV_FILE"
echo "📌 数据目录:  $CHARON_BASE_DIR/charon-data"
if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    echo "📌 容器发现:  已启用（socket: $PODMAN_SOCK_PATH）"
else
    echo "📌 容器发现:  未启用（手动添加代理规则）"
fi
echo ""
echo "💡 迁移提示："
echo "   若要将 Charon Proxy 迁移到其他服务器，请完整复制以下内容："
echo "     - $CHARON_ENV_FILE"
echo "     - $CHARON_BASE_DIR/charon-data/  （属主为容器映射 UID，复制时需 sudo）"
echo "   然后在新服务器上运行本脚本即可。"
echo ""
echo "🔍 常用命令："
echo "   查看服务状态:  systemctl --user status $CHARON_SERVICE_NAME.service"
echo "   查看容器状态:  podman ps -a --filter name=$CHARON_SERVICE_NAME"
echo "   查看日志:      journalctl --user -u $CHARON_SERVICE_NAME.service -f"
