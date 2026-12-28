#!/bin/bash
#
# Orthrus agent 安装脚本（Docker / Podman）
#
# 在内网主机上部署 Orthrus agent：agent 主动外连 Charon，让 Charon 发现本机容器。
# 本机无需开放入站端口。
#
# 注意: 隧道只承载 Docker API（容器发现），不转发业务流量。Charon 反代本机容器时，
# 仍需能直接访问容器发布的端口（同一局域网或 VPN）。
#
# 上游指南: https://github.com/StyxWorks/charon/blob/main/docs/features/orthrus.md
#
set -euo pipefail

# 读取脚本同目录的 .env（参考 env.example）。只解析下列变量，不执行文件内容；
# 命令行里已设置的环境变量优先
load_dotenv() {
    local file line key value keys=" ORTHRUS_IMAGE "
    file="$(dirname "${BASH_SOURCE[0]}")/.env"
    [[ -f "$file" && -r "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[2]}"
        value="${BASH_REMATCH[3]}"
        [[ "$keys" == *" $key "* && -z "${!key+x}" ]] || continue
        if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
            value="${value:1:-1}"
        else
            value="${value%%[[:space:]]#*}"
            value="${value%"${value##*[![:space:]]}"}"
        fi
        export "$key=$value"
    done < "$file"
}
load_dotenv

SCRIPT_VERSION="0.1.0"
IMAGE="${ORTHRUS_IMAGE:-docker.io/styxworks/orthrus:latest}"
AGENT_UID=65532 # 镜像默认的非 root 用户
KEY_TARGET="/run/secrets/orthrus_auth_key"
SOCK_TARGET="/var/run/docker.sock"
LABEL_CONFIG="io.orthrus-installer.config"
LABEL_SECRET="io.orthrus-installer.secret"

NAME="orthrus"
RUNTIME="auto"
SERVER_URL=""
AGENT_ID=""
KEY_SRC=""
DRY_RUN=false
FORCE=false
UNINSTALL=false

usage() {
    cat <<EOF
Orthrus agent 安装脚本 $SCRIPT_VERSION

用法:
  $0 --server-url URL --agent-id UUID --auth-key-file FILE [选项]
  $0 --uninstall [--name NAME] [--runtime docker|podman|auto]

必填参数:
  --server-url URL      Charon 公网地址，wss:// 或 https://（https 会转换为 wss）
  --agent-id UUID       Charon 面板中该 agent 的 ID
  --auth-key-file FILE  存放 Auth Key 的文件，权限必须为 600

选项:
  --name NAME           容器名，默认 orthrus
  --runtime RUNTIME     docker、podman 或 auto（默认）
  --dry-run             只做检测并打印将执行的命令，不做任何修改
  --force               不询问，直接重建同名容器（会重新拉取镜像）
  --uninstall           停止并删除容器和本脚本保存的 key 副本
  --help                显示本帮助
  --version             显示版本

环境变量:
  ORTHRUS_IMAGE         覆盖镜像，默认 docker.io/styxworks/orthrus:latest
EOF
}

how_to_get() {
    cat <<'EOF'
获取参数:
  1. 在 Charon 面板打开 Hecate → Agent → Add Agent，创建 agent
  2. 记下 Agent ID 和 Auth Key（以 ch_orthrus_ 开头，只显示一次）
  3. 在本机把 Auth Key 存入文件（这样输入不会进入命令历史）:
     (umask 077; read -rsp 'Auth Key: ' k && printf '%s' "$k" > orthrus_auth_key)
EOF
}

die() {
    echo "❌ $*" >&2
    exit 1
}

# confirm 提示语：非交互或超时一律视为否
confirm() {
    local answer=""
    [[ -t 0 ]] || return 1
    read -t 30 -r -p "$1 (y/N) [30秒后默认 N]: " answer || true
    [[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]]
}

version_ge() {
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

# ==============================================================================
# 参数
# ==============================================================================
while [[ $# -gt 0 ]]; do
    opt="$1"
    value=""
    has_value=false
    if [[ "$opt" == --*=* ]]; then
        value="${opt#*=}"
        opt="${opt%%=*}"
        has_value=true
    fi
    case "$opt" in
        --server-url|--agent-id|--auth-key-file|--name|--runtime)
            if [[ "$has_value" == false ]]; then
                [[ $# -ge 2 && "$2" != --* ]] || die "$opt 缺少参数值"
                value="$2"
                shift
            fi
            case "$opt" in
                --server-url) SERVER_URL="$value" ;;
                --agent-id) AGENT_ID="$value" ;;
                --auth-key-file) KEY_SRC="$value" ;;
                --name) NAME="$value" ;;
                --runtime) RUNTIME="$value" ;;
            esac
            ;;
        --dry-run) DRY_RUN=true ;;
        --force) FORCE=true ;;
        --uninstall) UNINSTALL=true ;;
        -h|--help) usage; exit 0 ;;
        --version) echo "$SCRIPT_VERSION"; exit 0 ;;
        --auth-key*) die "不接受在命令行传 Auth Key，请用 --auth-key-file" ;;
        *) die "未知参数: $opt（见 --help）" ;;
    esac
    shift
done

[[ "$RUNTIME" == "auto" || "$RUNTIME" == "docker" || "$RUNTIME" == "podman" ]] || die "--runtime 只能是 docker、podman 或 auto"
[[ "$NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "--name 含有非法字符: $NAME"

USER_UID="$(id -u)"
if [[ "$USER_UID" -eq 0 ]]; then
    STATE_DIR="/var/lib/orthrus-agent/$NAME"
else
    STATE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/orthrus-agent/$NAME"
fi
# docker CLI 固定连接本机系统级 daemon，保证与挂载进容器的 socket 是同一个
export DOCKER_HOST="unix://$SOCK_TARGET"
unset DOCKER_CONTEXT

docker_is_podman() {
    docker --version 2>/dev/null | grep -qi podman
}

# ==============================================================================
# 卸载
# ==============================================================================
if [[ "$UNINSTALL" == true ]]; then
    found=""
    for rt in docker podman; do
        [[ "$RUNTIME" == "auto" || "$RUNTIME" == "$rt" ]] || continue
        command -v "$rt" &> /dev/null || continue
        if [[ "$rt" == "docker" ]] && docker_is_podman; then continue; fi
        if "$rt" container inspect "$NAME" &> /dev/null; then
            found="$rt"
            break
        fi
    done

    secret="$STATE_DIR/auth_key"
    if [[ -n "$found" ]]; then
        label="$("$found" container inspect -f "{{ index .Config.Labels \"$LABEL_SECRET\" }}" "$NAME")"
        if [[ -z "$label" || "$label" == "<no value>" ]]; then
            [[ "$FORCE" == true ]] || die "容器 $NAME 不是本脚本创建的，未删除。确认要删除请加 --force。"
        else
            secret="$label"
        fi
    fi

    if [[ "$DRY_RUN" == true ]]; then
        [[ -z "$found" ]] || echo "[dry-run] $found stop $NAME && $found rm $NAME"
        echo "[dry-run] 删除 $secret"
        exit 0
    fi

    if [[ -n "$found" ]]; then
        "$found" stop "$NAME" > /dev/null
        "$found" rm "$NAME" > /dev/null
        echo "✅ 已删除容器 $NAME（$found）"
    else
        echo "ℹ️  没有找到容器 $NAME（如当初用 sudo 安装，请用 sudo 卸载）"
    fi
    if [[ -e "$secret" ]]; then
        rm -f "$secret"
        rmdir "$(dirname "$secret")" 2>/dev/null || true
        echo "✅ 已删除 key 副本 $secret"
    fi
    echo "ℹ️  请在 Charon 面板 Hecate → Agent 中删除该 agent。"
    exit 0
fi

# ==============================================================================
# 参数校验
# ==============================================================================
echo "ℹ️  请先在 Charon 面板 Hecate → Agent → Add Agent 创建 agent，取得 Agent ID 与 Auth Key 后再运行本脚本。"

missing=()
[[ -n "$SERVER_URL" ]] || missing+=(--server-url)
[[ -n "$AGENT_ID" ]] || missing+=(--agent-id)
[[ -n "$KEY_SRC" ]] || missing+=(--auth-key-file)
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "❌ 缺少参数: ${missing[*]}" >&2
    echo ""
    how_to_get
    echo ""
    usage
    exit 1
fi

# agent 只接受 WebSocket 地址
case "$SERVER_URL" in
    wss://?*) ;;
    https://?*) SERVER_URL="wss://${SERVER_URL#https://}" ;;
    *) die "--server-url 必须以 wss:// 或 https:// 开头" ;;
esac
[[ "$SERVER_URL" != *[[:space:]]* && "$SERVER_URL" != *@* ]] || die "--server-url 不能包含空格或账号信息"
[[ "$AGENT_ID" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]] || die "--agent-id 不是 UUID 格式: $AGENT_ID"

[[ -f "$KEY_SRC" ]] || die "key 文件不存在: $KEY_SRC"
[[ "$(stat -L -c '%a' "$KEY_SRC")" == "600" ]] || die "key 文件权限必须是 600，请执行: chmod 600 $KEY_SRC"
[[ -r "$KEY_SRC" && -s "$KEY_SRC" ]] || die "key 文件为空或当前用户不可读: $KEY_SRC"
grep -q '^ch_orthrus_' "$KEY_SRC" || echo "⚠️  key 文件内容不是以 ch_orthrus_ 开头，请确认没有放错文件。"

# ==============================================================================
# 1. 运行时探测
# ==============================================================================
if [[ "$RUNTIME" == "auto" ]]; then
    if command -v docker &> /dev/null && ! docker_is_podman && docker info &> /dev/null; then
        RUNTIME="docker"
    elif command -v podman &> /dev/null; then
        RUNTIME="podman"
    elif command -v docker &> /dev/null; then
        RUNTIME="docker"
    else
        die "没有找到 docker 或 podman，请先安装其中一个。"
    fi
fi
command -v "$RUNTIME" &> /dev/null || die "没有找到 $RUNTIME"
if [[ "$RUNTIME" == "docker" ]] && docker_is_podman; then
    die "docker 命令实际是 podman，请用 --runtime podman"
fi

# ==============================================================================
# 2. socket 路径
# ==============================================================================
XDG_DIR="${XDG_RUNTIME_DIR:-/run/user/$USER_UID}"
ROOTLESS=false
if [[ "$RUNTIME" == "docker" ]]; then
    SOCK="$SOCK_TARGET"
    if [[ ! -S "$SOCK" ]]; then
        [[ ! -S "$XDG_DIR/docker.sock" ]] || die "检测到 rootless Docker，本脚本不支持（需让 agent 以容器内 root 运行）。参见上游指南的 Rootless Docker 一节。"
        die "Docker socket 不存在: $SOCK。请执行: sudo systemctl enable --now docker"
    fi
    if [[ "$USER_UID" -ne 0 && ! -w "$SOCK" ]]; then
        user="$(id -un)"
        if id -nG "$user" | tr ' ' '\n' | grep -qx docker; then
            die "$user 已在 docker 组，但当前会话未生效，请退出后重新登录。"
        fi
        die "当前用户无权访问 $SOCK。请执行 sudo usermod -aG docker $user，然后重新登录。"
    fi
elif [[ "$USER_UID" -eq 0 ]]; then
    SOCK="/run/podman/podman.sock"
    [[ -S "$SOCK" ]] || die "Podman socket 不存在: $SOCK。请执行: systemctl enable --now podman.socket"
else
    ROOTLESS=true
    export XDG_RUNTIME_DIR="$XDG_DIR"
    SOCK="$XDG_DIR/podman/podman.sock"
    [[ -S "$SOCK" ]] || die "Podman socket 不存在: $SOCK。请执行: systemctl --user enable --now podman.socket"
fi
"$RUNTIME" info &> /dev/null || die "$RUNTIME info 执行失败，请确认服务正在运行。"

# ==============================================================================
# 3. 容器身份：让非 root 进程能访问 socket
# ==============================================================================
# agent 启动时为 root，读取 key 后降权到 PUID/PGID，并清空附加组（--group-add 无效）。
SOCK_GID="$(stat -c '%g' "$SOCK")"
IDENTITY=()
CHOWN_KEY=false
if [[ "$ROOTLESS" == true ]]; then
    PODMAN_VERSION="$(podman --version | awk '{print $3}')"
    version_ge "$PODMAN_VERSION" 4.3 || die "rootless 模式需要 Podman >= 4.3（当前 $PODMAN_VERSION）。请升级，或用 sudo 以 rootful 方式运行。"
    # 当前用户映射为容器内的 65532，socket 归它所有，全程不需要 root
    IDENTITY=(--userns="keep-id:uid=$AGENT_UID,gid=$AGENT_UID" --user "$AGENT_UID:$AGENT_UID")
elif [[ "$SOCK_GID" -ne 0 ]]; then
    IDENTITY=(-e "PUID=$AGENT_UID" -e "PGID=$SOCK_GID")
else
    # socket 属组为 root (GID 0)，agent 拒绝 PGID=0；改为直接以非 root 用户加 root 组启动
    [[ "$USER_UID" -eq 0 ]] || die "socket 属组为 root，需要用 sudo 运行本脚本。"
    IDENTITY=(--user "$AGENT_UID:0")
    CHOWN_KEY=true
    echo "⚠️  $SOCK 属组为 root (GID 0)：agent 将以 UID $AGENT_UID、GID 0 运行。"
fi

SECURITY=()
if [[ "$(getenforce 2>/dev/null || true)" == "Enforcing" ]]; then
    SECURITY=(--security-opt label=disable)
fi

# ==============================================================================
# 4. 连通性预检（任何 HTTP 状态码都算可达）
# ==============================================================================
CHECK_URL="https://${SERVER_URL#wss://}"
reach_hint="无法连接 $CHECK_URL。请检查 DNS 解析、出站防火墙、TLS 证书和 URL 拼写。"
if command -v curl &> /dev/null; then
    curl -sS -o /dev/null --max-time 10 "$CHECK_URL" || die "$reach_hint"
elif command -v wget &> /dev/null; then
    rc=0
    wget -q -O /dev/null --timeout=10 --tries=1 "$CHECK_URL" || rc=$?
    # 8 = 服务器返回了错误状态码，说明网络可达
    [[ "$rc" -eq 0 || "$rc" -eq 8 ]] || die "$reach_hint"
else
    die "需要 curl 或 wget 做连通性检查"
fi
echo "✅ $RUNTIME 可用，Charon 地址可达"

# ==============================================================================
# 5. 同名容器
# ==============================================================================
SECRET_FILE="$STATE_DIR/auth_key"
TIMEZONE_VALUE="${TZ:-$(cat /etc/timezone 2>/dev/null || true)}"
ENV_ARGS=(
    -e "ORTHRUS_SERVER_URL=$SERVER_URL"
    -e "ORTHRUS_AGENT_ID=$AGENT_ID"
    -e "ORTHRUS_AUTH_KEY_FILE=$KEY_TARGET"
)
[[ -z "$TIMEZONE_VALUE" ]] || ENV_ARGS+=(-e "TZ=$TIMEZONE_VALUE")

CONFIG_HASH="$(printf '%s\n' "$IMAGE" "$SOCK" "${ENV_ARGS[@]}" "${IDENTITY[@]}" "${SECURITY[@]}" | sha256sum | cut -c1-32)"

RUN_CMD=(
    "$RUNTIME" run -d --name "$NAME" --restart=always
    --label "$LABEL_CONFIG=$CONFIG_HASH"
    --label "$LABEL_SECRET=$SECRET_FILE"
    "${ENV_ARGS[@]}" "${IDENTITY[@]}" "${SECURITY[@]}"
    -v "$SECRET_FILE:$KEY_TARGET:ro"
    -v "$SOCK:$SOCK_TARGET:ro"
    "$IMAGE"
)

EXISTS=false
if "$RUNTIME" container inspect "$NAME" &> /dev/null; then
    EXISTS=true
    old_hash="$("$RUNTIME" container inspect -f "{{ index .Config.Labels \"$LABEL_CONFIG\" }}" "$NAME")"
    if [[ "$FORCE" != true && "$old_hash" == "$CONFIG_HASH" ]] && cmp -s "$KEY_SRC" "$SECRET_FILE"; then
        if [[ "$("$RUNTIME" container inspect -f '{{.State.Running}}' "$NAME")" != "true" ]]; then
            if [[ "$DRY_RUN" == true ]]; then
                echo "[dry-run] $RUNTIME start $NAME"
                exit 0
            fi
            "$RUNTIME" start "$NAME" > /dev/null
            echo "✅ 已启动现有容器 $NAME（配置未变化）"
            exit 0
        fi
        echo "✅ 已是最新：容器 $NAME 正在运行且配置一致。"
        exit 0
    fi
fi

if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] 保存 key 副本到 $SECRET_FILE (600)"
    echo "[dry-run] $RUNTIME pull $IMAGE"
    [[ "$EXISTS" == false ]] || echo "[dry-run] $RUNTIME rm -f $NAME"
    printf '[dry-run]'
    printf ' %q' "${RUN_CMD[@]}"
    printf '\n'
    exit 0
fi

if [[ "$EXISTS" == true && "$FORCE" != true ]]; then
    echo "⚠️  同名容器 $NAME 已存在且配置不同，需要删除后重建。"
    confirm "   继续重建？" || die "未做任何修改。非交互运行请加 --force。"
fi

# ==============================================================================
# 6. 创建容器
# ==============================================================================
# 先拉镜像，失败时旧容器保持运行
"$RUNTIME" pull "$IMAGE" || die "镜像拉取失败: $IMAGE"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
if [[ ! "$KEY_SRC" -ef "$SECRET_FILE" ]]; then
    install -m 600 "$KEY_SRC" "$SECRET_FILE"
fi
if [[ "$CHOWN_KEY" == true ]]; then
    chown "$AGENT_UID:0" "$SECRET_FILE"
fi

[[ "$EXISTS" == false ]] || "$RUNTIME" rm -f "$NAME" > /dev/null
"${RUN_CMD[@]}" > /dev/null

# ==============================================================================
# 7. 开机自启
# ==============================================================================
if [[ "$RUNTIME" == "podman" ]]; then
    SCTL=(systemctl)
    [[ "$ROOTLESS" == false ]] || SCTL=(systemctl --user)
    if ! "${SCTL[@]}" is-enabled --quiet podman-restart.service 2>/dev/null; then
        echo "ℹ️  Podman 需要 podman-restart.service 才能在重启后拉起容器（它会拉起所有 restart=always 的容器）。"
        if confirm "   现在启用？"; then
            "${SCTL[@]}" enable podman-restart.service
        else
            echo "   未启用。需要时执行: ${SCTL[*]} enable podman-restart.service"
        fi
    fi
    if [[ "$ROOTLESS" == true && "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)" != "yes" ]]; then
        echo "ℹ️  未启用 linger：退出 SSH 后 agent 会停止，开机也不会启动。"
        if confirm "   现在启用？"; then
            loginctl enable-linger "$(id -un)" || echo "   启用失败，请执行: sudo loginctl enable-linger $(id -un)"
        else
            echo "   未启用。需要时执行: loginctl enable-linger $(id -un)"
        fi
    fi
elif ! systemctl is-enabled --quiet docker 2>/dev/null; then
    echo "ℹ️  Docker 未设置开机自启，需要时执行: sudo systemctl enable docker"
fi

# ==============================================================================
# 8. 确认连接
# ==============================================================================
echo "⏳ 等待 agent 连接 Charon..."
logs=""
for _ in {1..20}; do
    sleep 1
    logs="$("$RUNTIME" logs "$NAME" 2>&1 || true)"
    if grep -q 'leash: connected' <<<"$logs"; then
        if grep -q 'docker socket is not usable' <<<"$logs"; then
            echo "$logs" | tail -n 20
            die "agent 已连接，但无法访问容器 socket。"
        fi
        echo "✅ agent 已连接。请在 Charon 面板 Hecate → Sources 中添加 Docker 来源（连接类型选 Orthrus Agent）。"
        echo "ℹ️  反代本机容器时，Charon 仍需能直接访问容器发布的端口（同一局域网或 VPN）。"
        echo "ℹ️  查看日志: $RUNTIME logs -f $NAME"
        exit 0
    fi
done

echo "$logs" | tail -n 20
die "20 秒内未确认连接（容器 $NAME 保留并会持续重试）。请检查 Agent ID、Auth Key 和上面的日志。"
