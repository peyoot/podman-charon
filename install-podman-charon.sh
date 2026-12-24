#!/bin/bash
#
# Charon Proxy 反向代理 - 一键安装脚本（Rootless Podman 版）
# 适用系统: Debian / Ubuntu / Fedora / RHEL 系
#
# 以普通用户运行，脚本内部仅在必要时使用 sudo。
# 用法: ./install-podman-charon.sh [--network-mode=host|pasta|slirp4netns]
#   host         默认。容器直接使用宿主网络，可获得真实客户端 IP
#   pasta        保留源地址，需要 Podman >= 4.4 和 passt
#   slirp4netns  不推荐：源 IP 被改写，WAF/CrowdSec 无法按真实 IP 工作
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
# ⚙️  命令行参数
# ==============================================================================

NETWORK_MODE="host"
for arg in "$@"; do
    case "$arg" in
        --network-mode=host|--network-mode=pasta|--network-mode=slirp4netns)
            NETWORK_MODE="${arg#*=}" ;;
        -h|--help)
            echo "用法: $0 [--network-mode=host|pasta|slirp4netns]"
            exit 0 ;;
        *)
            echo "❌ 未知参数: $arg（用法: $0 [--network-mode=host|pasta|slirp4netns]）"
            exit 1 ;;
    esac
done

# 版本比较: version_ge 当前 最低
version_ge() {
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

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

HAS_LEGACY=false
if [[ -e "$LEGACY_SERVICE" || -L "$LEGACY_SERVICE" || -e "$LEGACY_SOCKET" || -L "$LEGACY_SOCKET" ]]; then
    if ! grep -q 'Rootless Podman' "$LEGACY_SERVICE" 2>/dev/null \
        || ! grep -qx "User=$CURRENT_USER" "$LEGACY_SERVICE"; then
        echo "❌ 本机已有系统级 $CHARON_SERVICE_NAME 服务，且不是当前用户的旧版 rootless 安装"
        echo "   （可能是 rootful 版，或由其他用户安装）。两者共用目录和名称，脚本退出，未做任何修改。"
        echo "   请查看: systemctl cat $CHARON_SERVICE_NAME.service"
        exit 1
    fi
    HAS_LEGACY=true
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
# 1. 安装 Podman
# ------------------------------------------------------------------------------
echo ""
echo "📦 [1/8] 检查并安装 Podman..."

if command -v apt-get &> /dev/null; then
    PKG_MANAGER=apt
elif command -v dnf &> /dev/null; then
    PKG_MANAGER=dnf
else
    echo "   ❌ 只支持 apt 或 dnf 系统"
    exit 1
fi

pkg_install() {
    echo "   需要 sudo 安装软件包: $*"
    if [[ "$PKG_MANAGER" == "apt" ]]; then
        sudo apt-get update -qq
        sudo apt-get install -y "$@"
    else
        sudo dnf install -y "$@"
    fi
}

if ! command -v podman &> /dev/null; then
    pkg_install podman
else
    echo "   ✅ Podman 已安装: $(podman --version)"
fi
command -v openssl &> /dev/null || pkg_install openssl
if ! command -v newuidmap &> /dev/null || ! command -v newgidmap &> /dev/null; then
    if [[ "$PKG_MANAGER" == "apt" ]]; then pkg_install uidmap; else pkg_install shadow-utils; fi
fi
if [[ "$PKG_MANAGER" == "apt" ]]; then
    command -v podman-compose &> /dev/null || pkg_install podman-compose
    command -v docker &> /dev/null || pkg_install podman-docker
fi

PODMAN_VERSION="$(podman --version | awk '{print $3}')"

# keep-id:uid=,gid= 需要 4.3：把当前用户映射为镜像内的 charon 用户 (uid 1000)
USERNS_ARG=""
if version_ge "$PODMAN_VERSION" 4.3; then
    USERNS_ARG="--userns=keep-id:uid=1000,gid=1000"
elif [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    echo "   ⚠️  Podman $PODMAN_VERSION < 4.3，容器无法访问用户级 socket，已关闭容器自动发现。"
    ENABLE_DISCOVERY=false
fi

if [[ "$NETWORK_MODE" == "pasta" ]]; then
    if ! version_ge "$PODMAN_VERSION" 4.4; then
        echo "   ⚠️  Podman $PODMAN_VERSION 不支持 pasta（需要 >= 4.4），改用 host 网络。"
        NETWORK_MODE="host"
    elif ! command -v pasta &> /dev/null; then
        pkg_install passt
    fi
fi

PUBLISH_ARGS="-p 80:80 -p 443:443 -p 443:443/udp -p 8080:8080"
case "$NETWORK_MODE" in
    host)  NETWORK_ARG="--network=host" ;;
    pasta) NETWORK_ARG="--network=pasta $PUBLISH_ARGS" ;;
    slirp4netns)
        NETWORK_ARG="--network=slirp4netns $PUBLISH_ARGS"
        echo "   ⚠️  警告: slirp4netns 模式会改写源 IP，此模式下 WAF/CrowdSec 无法按真实 IP 工作。" ;;
esac
echo "   网络模式: $NETWORK_MODE"

# ------------------------------------------------------------------------------
# 2. 检查 Rootless 运行环境
# ------------------------------------------------------------------------------
echo ""
echo "🔐 [2/8] 检查 Rootless 运行环境..."

# cgroup v2
if [[ "$(stat -fc %T /sys/fs/cgroup)" != "cgroup2fs" ]]; then
    echo "   ❌ 需要 cgroup v2（当前不是 cgroup2fs）。请启用 unified cgroup hierarchy 并重启。"
    exit 1
fi
echo "   ✅ cgroup v2"

# newuidmap / newgidmap: setuid 位，或 Fedora/RHEL 使用的 file capability
for name in newuidmap newgidmap; do
    binary="$(command -v "$name")" || { echo "   ❌ 找不到 $name"; exit 1; }
    if [[ ! -u "$binary" ]] && ! PATH="$PATH:/usr/sbin:/sbin" getcap "$binary" 2>/dev/null | grep -q 'cap_set[ug]id'; then
        echo "   $binary 缺少 setuid 位，需要 sudo 添加"
        sudo chmod u+s "$binary"
    fi
done
echo "   ✅ newuidmap/newgidmap 权限正常"

# subuid / subgid
has_map() { grep -Eq "^($CURRENT_USER|$USER_UID):" "$1" 2>/dev/null; }
MAP_ARGS=()
if ! has_map /etc/subuid || ! has_map /etc/subgid; then
    # 取现有分配之后的号段，避免与其他用户重叠
    start="$(cat /etc/subuid /etc/subgid 2>/dev/null | awk -F: 'BEGIN{m=100000} NF==3 && $2+$3>m {m=$2+$3} END{printf "%d", m}')"
    range="$start-$((start + 65535))"
    has_map /etc/subuid || MAP_ARGS+=(--add-subuids "$range")
    has_map /etc/subgid || MAP_ARGS+=(--add-subgids "$range")
    echo "   缺少 subuid/subgid 映射，需要 sudo 为 $CURRENT_USER 分配 $range"
    sudo usermod "${MAP_ARGS[@]}" "$CURRENT_USER"
    if [[ -n "$(podman ps -q 2>/dev/null)" ]]; then
        echo "   ⚠️  映射已添加。请执行 podman system migrate（会停止您正在运行的容器）后重跑本脚本。"
        exit 1
    fi
    podman system migrate
fi
echo "   ✅ subuid/subgid 映射存在"

# linger
if [[ "$(loginctl show-user "$CURRENT_USER" -p Linger --value 2>/dev/null || true)" != "yes" ]]; then
    echo "   启用 linger：否则退出 SSH 后用户级服务会被停止，开机也不会自启"
    loginctl enable-linger "$CURRENT_USER" 2>/dev/null || sudo loginctl enable-linger "$CURRENT_USER"
fi
if [[ "$(loginctl show-user "$CURRENT_USER" -p Linger --value 2>/dev/null || true)" != "yes" ]]; then
    echo "   ❌ linger 启用失败"
    exit 1
fi
echo "   ✅ linger 已启用"

if ! systemctl --user show-environment &> /dev/null; then
    echo "   ❌ 无法连接用户级 systemd。请直接用该用户通过 SSH 登录后运行（不要用 su/sudo 切换）。"
    exit 1
fi

# 低端口绑定
PORT_START_FILE="/proc/sys/net/ipv4/ip_unprivileged_port_start"
if (( $(cat "$PORT_START_FILE") > 80 )); then
    echo ""
    echo "   普通用户当前只能绑定 $(cat "$PORT_START_FILE") 及以上端口，绑定 80/443 需要修改内核参数。"
    echo "   将用 sudo 写入 /etc/sysctl.d/99-charon.conf 并执行 sysctl --system。"
    echo "   注意: 修改后本机任何用户都可以监听 80 及以上端口。"
    ALLOW_SYSCTL=""
    read -t 60 -r -p "   是否继续？(y/N) [60秒后默认 N]: " ALLOW_SYSCTL || true
    case "$ALLOW_SYSCTL" in
        [yY][eE][sS]|[yY]) ;;
        *) echo "   ❌ 未修改内核参数，无法绑定 80/443，脚本退出。"; exit 1 ;;
    esac
    echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/99-charon.conf > /dev/null
    sudo sysctl --system > /dev/null
    if (( $(cat "$PORT_START_FILE") > 80 )); then
        echo "   ❌ 参数未生效，可能被其他 sysctl 配置覆盖"
        exit 1
    fi
fi
echo "   ✅ 允许绑定 80/443"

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

# 属主既不是当前用户、也不在其 subuid 范围内时（例如从 rootful 迁移来的数据），rootless 无法接管
FOREIGN_UID="$({ find "$CHARON_BASE_DIR" -printf '%U\n' 2>/dev/null || true; } | sort -u | awk -F: -v me="$USER_UID" -v user="$CURRENT_USER" '
    NR==FNR { if ($1==user || $1==me) { lo[++n]=$2; hi[n]=$2+$3-1 } next }
    { ok = ($1==me); for (i=1;i<=n;i++) if ($1>=lo[i] && $1<=hi[i]) ok=1; if (!ok) { print $1; exit } }
' /etc/subuid -)"
if [[ -n "$FOREIGN_UID" ]]; then
    echo "   ❌ $CHARON_BASE_DIR 中有属于 UID $FOREIGN_UID 的文件，当前用户无法接管。"
    echo "      确认这些数据应归当前用户后执行: sudo chown -R $USER_UID:$(id -g) $CHARON_BASE_DIR"
    exit 1
fi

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
# 停用旧版系统级服务（如有），然后检查端口
# ------------------------------------------------------------------------------
if [[ "$HAS_LEGACY" == "true" ]]; then
    echo ""
    echo "⚠️  检测到旧版系统级安装。需要停用并删除 /etc/systemd/system 中的旧单元（需 sudo），"
    echo "   再改装为用户级服务。密钥和数据保留，代理会短暂中断。"
    MIGRATE=""
    read -t 30 -r -p "   继续迁移？(y/N) [30秒后默认 N]: " MIGRATE || true
    case "$MIGRATE" in
        [yY][eE][sS]|[yY]) ;;
        *) echo "   已取消，旧服务保持原样。"; exit 0 ;;
    esac
    sudo systemctl disable --now "$CHARON_SERVICE_NAME.socket" "$CHARON_SERVICE_NAME.service" 2>/dev/null || true
    sudo rm -f "$LEGACY_SERVICE" "$LEGACY_SOCKET"
    sudo systemctl daemon-reload
    echo "   ✅ 旧单元已移除"
    sleep 1
fi

# 本服务已在运行时跳过：端口由它自己占用
if ! systemctl --user is-active --quiet "$CHARON_SERVICE_NAME.service"; then
    PORT_BUSY=false
    for spec in t:80 t:443 u:443; do
        proto="${spec%:*}"
        port="${spec#*:}"
        [[ -n "$(ss -Hln"$proto" "sport = :$port")" ]] || continue
        PORT_BUSY=true
        echo "❌ 端口 $port 已被占用（需要 sudo 查看占用进程）："
        listeners="$(sudo ss -Hlnp"$proto" "sport = :$port")"
        pids="$(grep -o 'pid=[0-9]*' <<<"$listeners" | cut -d= -f2 | sort -u || true)"
        if [[ -z "$pids" ]]; then
            echo "   $listeners"
        fi
        for pid in $pids; do
            echo "   PID $pid: $(sudo cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ' || true)"
        done
    done
    if [[ "$PORT_BUSY" == "true" ]]; then
        echo "   请先停止占用进程（如 nginx/apache/caddy）后重新运行。"
        exit 1
    fi
fi

# ------------------------------------------------------------------------------
# 8. 生成用户级 Systemd 单元并启动
# ------------------------------------------------------------------------------
echo ""
echo "⚙️  [8/8] 生成用户级 Systemd 单元并启动..."

# 容器内路径与官方 compose 一致 (/var/run/docker.sock)。
# keep-id 映射后，socket 在容器内属于 charon 用户，无需额外加组。
# TODO(verify): 实机确认 Charon 能通过该 socket 列出容器
DISCOVERY_ARG=""
if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    DISCOVERY_ARG="-v $PODMAN_SOCK_PATH:/var/run/docker.sock:ro"
fi

# SELinux: 数据卷需要重打标签；访问 podman socket 需要关闭该容器的标签隔离
DATA_OPTS="U"
if [[ "$(getenforce 2>/dev/null || true)" == "Enforcing" ]]; then
    DATA_OPTS="U,Z"
    if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
        DISCOVERY_ARG="--security-opt label=disable $DISCOVERY_ARG"
    fi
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
ExecStart=$(command -v podman) run --rm --replace --name $CHARON_SERVICE_NAME $NETWORK_ARG $USERNS_ARG --sdnotify=conmon --env-file $CHARON_ENV_FILE $DISCOVERY_ARG -v $CHARON_BASE_DIR/charon-data:/app/data:$DATA_OPTS -e TZ=$TIMEZONE $CHARON_IMAGE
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
echo "📌 网络模式:  $NETWORK_MODE"
if [[ "$NETWORK_MODE" == "slirp4netns" ]]; then
    echo "⚠️  此模式下 WAF/CrowdSec 无法按真实 IP 工作。"
fi
echo "📌 如启用了防火墙，请自行放行 80/tcp、443/tcp、443/udp、8080/tcp。"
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
echo "     - $CHARON_BASE_DIR/charon-data/  （复制时建议用 sudo，保证读取完整）"
echo "   然后在新服务器上运行本脚本即可。"
echo ""
echo "🔍 常用命令："
echo "   查看服务状态:  systemctl --user status $CHARON_SERVICE_NAME.service"
echo "   查看容器状态:  podman ps -a --filter name=$CHARON_SERVICE_NAME"
echo "   查看日志:      journalctl --user -u $CHARON_SERVICE_NAME.service -f"
