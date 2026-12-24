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

REGISTRY_MIRRORS=(
  "docker.xuanyuan.me"
  "docker.m.daocloud.io"
  "docker.1ms.run"
)

# ------------------------------------------------------------------------------
# 镜像源测速: 候选源和 Docker Hub 一起测试，按实际下载速度排序
#   CHARON_MIRRORS="host1 host2"   追加自己的源（如阿里云专属加速地址）
#   CHARON_SKIP_MIRROR_TEST=1      跳过测速，使用默认顺序
# ------------------------------------------------------------------------------
HUB_HOST="registry-1.docker.io"
# 仅腾讯云内网可访问，其他环境探测失败属正常
TENCENT_MIRROR="mirror.ccs.tencentyun.com"

# 自建缓存（pull-through cache）。CACHE_HTTP 非空表示该源走纯 HTTP
CACHE_MIRROR=""
CACHE_HTTP=""

# 源的 API 根地址。location 可带项目路径: host[:port][/path]
mirror_base() {
    local hostport="${1%%/*}" scheme=https
    [[ "$1" != "$CACHE_HTTP" ]] || scheme=http
    echo "$scheme://$hostport/v2"
}

mirror_repo() {
    local hostport="${1%%/*}"
    local prefix="${1#"$hostport"}"
    prefix="${prefix#/}"
    echo "${prefix:+$prefix/}$2"
}

# 仓库 API 是否有响应（401 表示需要取 token，也算正常）
api_alive() {
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 4 --max-time 6 "$1/" || true)"
    [[ "$code" == "200" || "$code" == "401" ]]
}

ask_cache() {
    local answer="" input="" scheme="" use_http=""
    CACHE_MIRROR=""
    CACHE_HTTP=""
    echo ""
    read -t 15 -r -p "   是否使用自建的 pull-through cache？(y/N) [15秒后默认 N]: " answer || true
    case "$answer" in
        [yY][eE][sS]|[yY]) ;;
        *) return 0 ;;
    esac

    while true; do
        input=""
        read -r -p "   缓存的网址或 IP（如 192.168.1.10:5000、http://10.0.0.2:5000、harbor.example.com/dockerhub；直接回车放弃）: " input || true
        [[ -n "$input" ]] || { echo "   ℹ️ 未使用自建缓存"; return 0; }
        scheme=""
        case "$input" in
            http://*)  scheme=http;  input="${input#http://}" ;;
            https://*) scheme=https; input="${input#https://}" ;;
        esac
        input="${input%/}"
        [[ "$input" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)*$ ]] && break
        echo "   ⚠️  格式不对（不支持带用户名密码的地址）"
    done

    if [[ "$scheme" == "http" ]]; then
        use_http=y
    elif [[ -z "$scheme" ]] && command -v curl &> /dev/null && ! api_alive "https://${input%%/*}/v2"; then
        # 未写协议且 HTTPS 不通: 明文传输需用户明确同意
        read -t 30 -r -p "   HTTPS 无法访问。改用不加密的 HTTP？仅限可信内网 (y/N): " use_http || true
    fi

    CACHE_MIRROR="$input"
    case "$use_http" in
        [yY][eE][sS]|[yY])
            CACHE_HTTP="$input"
            echo "   ⚠️  HTTP 不加密也不校验服务器身份，镜像内容可能被篡改，仅用于可信内网" ;;
    esac
}

mask_host() {
    case "$1" in
        *.mirror.aliyuncs.com) echo "***.mirror.aliyuncs.com" ;;
        *) echo "$1" ;;
    esac
}

# 带匿名 token 请求仓库 API（token 经 stdin 传入，不出现在进程列表）
registry_curl() {
    local token="$1"; shift
    if [[ -n "$token" ]]; then
        printf 'Authorization: Bearer %s\n' "$token" | curl -sL -H @- "$@"
    else
        curl -sL "$@"
    fi
}

# 检查一个源能否提供镜像。结果写入 $3: "ok 清单digest 层digest token" 或 "fail 原因"
probe_mirror() {
    local host="$1" repo="$2" out="$3" arch="$4"
    local base headers code auth realm service token="" digest body entries child layer wait=10
    local accept="Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"

    base="$(mirror_base "$host")"
    repo="$(mirror_repo "$host" "$repo")"
    # 缓存未命中时要先向上游取数据，多等一会
    [[ "$host" != "$CACHE_MIRROR" ]] || wait=25
    headers="$(curl -s -D - -o /dev/null --connect-timeout 4 --max-time 6 "$base/")" || { echo "fail 无法连接" > "$out"; return; }
    auth="$(tr -d '\r' <<<"$headers" | grep -i '^www-authenticate:' | head -n1)"
    realm="$(sed -n 's/.*realm="\([^"]*\)".*/\1/p' <<<"$auth")"
    service="$(sed -n 's/.*service="\([^"]*\)".*/\1/p' <<<"$auth")"
    if [[ "$realm" == https://* || ( "$host" == "$CACHE_HTTP" && "$realm" == "http://${host%%/*}/"* ) ]]; then
        token="$(curl -s --max-time 6 -G "$realm" --data-urlencode "service=$service" \
            --data-urlencode "scope=repository:$repo:pull" | tr -d ' \n\r\t')"
        body="$token"
        token="$(sed -n 's/.*"token":"\([^"]*\)".*/\1/p' <<<"$body")"
        [[ -n "$token" ]] || token="$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' <<<"$body")"
    fi

    code="$(registry_curl "$token" -o "$out.manifest" -w '%{http_code}' --max-time "$wait" -H "$accept" "$base/$repo/manifests/latest")"
    [[ "$code" == "200" ]] || { echo "fail 拉取清单返回 HTTP $code" > "$out"; return; }
    digest="$(sha256sum "$out.manifest" | cut -d' ' -f1)"
    body="$(tr -d ' \n\r\t' < "$out.manifest")"

    # 多架构清单: 再取本机架构对应的清单
    if [[ "$body" == *'"manifests":'* ]]; then
        entries=${body//'}}'/$'}}\n'}
        child="$(grep "\"architecture\":\"$arch\"" <<<"$entries" | head -n1 \
            | grep -o '"digest":"sha256:[0-9a-f]*"' | head -n1 | cut -d'"' -f4)"
        [[ -n "$child" ]] || { echo "fail 没有 $arch 架构的镜像" > "$out"; return; }
        body="$(registry_curl "$token" --max-time "$wait" -H "$accept" "$base/$repo/manifests/$child" | tr -d ' \n\r\t')"
    fi

    # 取最大的一层用于测速
    layer="$(sed -n 's/.*"layers":\[\(.*\)/\1/p' <<<"$body" | grep -o '{[^{}]*}' \
        | sed -n 's/.*"digest":"\(sha256:[0-9a-f]*\)".*"size":\([0-9]*\).*/\2 \1/p' \
        | sort -rn | head -n1 | cut -d' ' -f2)"
    [[ -n "$layer" ]] || { echo "fail 清单解析失败" > "$out"; return; }
    echo "ok $digest $layer $token" > "$out"
}

# 测试全部候选源，把通过的按速度从快到慢写回 REGISTRY_MIRRORS
rank_mirrors() {
    local repo="${CHARON_IMAGE#docker.io/}"
    repo="${repo%:*}"
    local -a extra=() candidates=() passed=()
    local host h arch tmp status digest layer token hub_digest="" result code speed size limit i

    read -r -a extra <<<"${CHARON_MIRRORS:-}"
    for i in "${!extra[@]}"; do
        h="${extra[$i]#https://}"
        h="${h%/}"
        if [[ "$h" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]]; then
            extra[i]="$h"
        else
            echo "   ⚠️  忽略 CHARON_MIRRORS 中格式不对的一项（应为主机名）"
            unset 'extra[i]'
        fi
    done

    if [[ "${CHARON_SKIP_MIRROR_TEST:-}" == "1" ]] || ! command -v curl &> /dev/null; then
        echo "   ℹ️ 跳过测速（CHARON_SKIP_MIRROR_TEST=1 或没有 curl），使用默认顺序"
        REGISTRY_MIRRORS=(${CACHE_MIRROR:+"$CACHE_MIRROR"} "${extra[@]}" "${REGISTRY_MIRRORS[@]}")
        return 0
    fi

    for host in ${CACHE_MIRROR:+"$CACHE_MIRROR"} "${extra[@]}" "$HUB_HOST" "${REGISTRY_MIRRORS[@]}" "$TENCENT_MIRROR"; do
        [[ " ${candidates[*]} " == *" $host "* ]] || candidates+=("$host")
    done

    case "$(uname -m)" in
        aarch64|arm64) arch=arm64 ;;
        armv7l)        arch=arm ;;
        *)             arch=amd64 ;;
    esac

    echo "   ⏳ 测试镜像源（网络差时可能需要约 1 分钟）..."
    tmp="$(mktemp -d)"
    for i in "${!candidates[@]}"; do
        # 先写默认结果；|| true 使单个源的任何失败都不会中止脚本
        echo "fail 超时或连接中断" > "$tmp/$i"
        probe_mirror "${candidates[$i]}" "$repo" "$tmp/$i" "$arch" 2>/dev/null || true &
    done
    wait

    # Hub 可直连时以它的 latest 为准
    for i in "${!candidates[@]}"; do
        if [[ "${candidates[$i]}" == "$HUB_HOST" ]]; then
            read -r status digest _ < "$tmp/$i" || true
            [[ "$status" != "ok" ]] || hub_digest="$digest"
        fi
    done
    [[ -n "$hub_digest" ]] || echo "   ⚠️  无法直连 Docker Hub，不能校验各源的 latest 是否最新"

    limit=$(( 30 / ${#candidates[@]} + 1 ))
    for i in "${!candidates[@]}"; do
        host="${candidates[$i]}"
        status="" digest="" layer="" token=""
        read -r status digest layer token < "$tmp/$i" || true
        if [[ "$status" != "ok" ]]; then
            result="$(cut -d' ' -f2- "$tmp/$i" 2>/dev/null || true)"
            echo "   ✗ $(mask_host "$host"): ${result:-测试失败}"
            continue
        fi
        if [[ -n "$hub_digest" && "$digest" != "$hub_digest" ]]; then
            echo "   ✗ $(mask_host "$host"): latest 与 Docker Hub 不一致（过期）"
            continue
        fi
        # 下载超时也算数: 按已下载部分计算速度
        result="$(registry_curl "$token" -o /dev/null -r 0-3145727 --connect-timeout 4 --max-time "$limit" \
            -w '%{http_code} %{speed_download} %{size_download}' "$(mirror_base "$host")/$(mirror_repo "$host" "$repo")/blobs/$layer" || true)"
        read -r code speed size <<<"$result" || true
        speed="${speed%.*}"
        if [[ ( "$code" != "200" && "$code" != "206" ) || "${size%.*}" == "0" ]]; then
            echo "   ✗ $(mask_host "$host"): 下载失败 (HTTP ${code:-000})"
            continue
        fi
        echo "   ✓ $(mask_host "$host"): $(( speed / 1024 )) KB/s（清单 ${digest:0:12}）"
        passed+=("$speed $host")
    done
    rm -rf "$tmp"

    REGISTRY_MIRRORS=()
    if (( ${#passed[@]} == 0 )); then
        echo "   ⚠️  没有源通过测试，不配置镜像源，直接使用 Docker Hub"
        return 0
    fi
    mapfile -t REGISTRY_MIRRORS < <(printf '%s\n' "${passed[@]}" | sort -rn | cut -d' ' -f2)
}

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

# ------------------------------------------------------------------------------
# 提权: 优先 sudo（按提示输入自己的密码）；没有 sudo 或当前用户无 sudo 权限时
# 改用 su（输入 root 密码）。密码直接交给 sudo/su，脚本不读取也不保存。
# ------------------------------------------------------------------------------
ROOT_METHOD=""

ensure_root_method() {
    [[ -z "$ROOT_METHOD" ]] || return 0
    if command -v sudo &> /dev/null; then
        if sudo -n true 2>/dev/null; then ROOT_METHOD=sudo; return 0; fi
        echo "   🔐 需要管理员权限，请按提示输入 $CURRENT_USER 的密码（sudo）" >&2
        if sudo -v; then ROOT_METHOD=sudo; return 0; fi
        echo "   ⚠️  无法使用 sudo（密码错误，或 $CURRENT_USER 不在 sudoers 中）" >&2
    else
        echo "   ⚠️  本机没有安装 sudo" >&2
    fi
    if command -v su &> /dev/null && [[ -t 0 ]]; then
        echo "   🔐 改用 su：每个需要管理员权限的步骤会提示输入一次 root 密码" >&2
        ROOT_METHOD=su
        return 0
    fi
    echo "   ❌ 无法获取管理员权限。请让管理员给 $CURRENT_USER 授予 sudo 后重新运行。" >&2
    return 1
}

as_root() {
    ensure_root_method || return 1
    if [[ "$ROOT_METHOD" == "sudo" ]]; then
        sudo "$@"
    else
        local cmd
        printf -v cmd '%q ' "$@"
        su - root -c "$cmd"
    fi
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
# 0. 准备当前用户的运行环境（必须在任何 podman 命令之前）
#    经 su / sudo 切换过来的 shell 会带着 root 的变量和工作目录，
#    例如 XDG_RUNTIME_DIR=/run/user/0，导致 podman 报 permission denied
# ------------------------------------------------------------------------------
ENV_FIXED=false

USER_HOME="$(getent passwd "$USER_UID" | cut -d: -f6 || true)"
if [[ -n "$USER_HOME" && ( ! -d "${HOME:-}" || ! -O "${HOME:-}" ) ]]; then
    export HOME="$USER_HOME"
    ENV_FIXED=true
fi

for var in XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME; do
    if [[ -n "${!var:-}" ]] && { ! mkdir -p "${!var}" 2>/dev/null || [[ ! -O "${!var}" ]]; }; then
        unset "$var"
        ENV_FIXED=true
    fi
done

# 当前目录不可访问时（如停在 /root），podman 会报错
[[ -r . && -x . ]] || cd "$HOME"

if [[ ! -d "${XDG_RUNTIME_DIR:-}" || ! -O "${XDG_RUNTIME_DIR:-}" ]]; then
    export XDG_RUNTIME_DIR="/run/user/$USER_UID"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    ENV_FIXED=true
fi

# linger: 创建 /run/user/<uid> 并启动用户级 systemd，退出登录后服务也不停止
is_lingering() {
    [[ "$(loginctl show-user "$CURRENT_USER" -p Linger --value 2>/dev/null || true)" == "yes" ]]
}

if ! is_lingering; then
    echo ""
    echo "启用 linger：否则退出 SSH 后用户级服务会被停止，开机也不会自启"
    loginctl --no-ask-password enable-linger "$CURRENT_USER" 2>/dev/null \
        || as_root loginctl enable-linger "$CURRENT_USER"
    if ! is_lingering; then
        echo "❌ linger 启用失败"
        exit 1
    fi
fi

# 刚启用 linger 时，用户级 systemd 需要几秒才能就绪
for _ in {1..20}; do
    systemctl --user show-environment &> /dev/null && break
    sleep 0.5
done
if ! systemctl --user show-environment &> /dev/null; then
    echo "❌ 无法连接用户级 systemd。请退出后直接用 $CURRENT_USER 登录（SSH 或控制台）再运行。"
    exit 1
fi
if [[ ! -d "$XDG_RUNTIME_DIR" || ! -O "$XDG_RUNTIME_DIR" ]]; then
    echo "❌ 运行时目录不可用: $XDG_RUNTIME_DIR。请直接用 $CURRENT_USER 登录后再运行。"
    exit 1
fi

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
    echo "   需要管理员权限安装软件包: $*"
    if [[ "$PKG_MANAGER" == "apt" ]]; then
        as_root sh -c 'apt-get update -qq && apt-get install -y "$@"' sh "$@"
    else
        as_root dnf install -y "$@"
    fi
}

if ! command -v podman &> /dev/null; then
    pkg_install podman
else
    echo "   ✅ Podman 已安装: $(podman --version)"
fi
command -v openssl &> /dev/null || pkg_install openssl
if ! command -v ss &> /dev/null; then
    if [[ "$PKG_MANAGER" == "apt" ]]; then pkg_install iproute2; else pkg_install iproute; fi
fi
if [[ "$PKG_MANAGER" == "apt" ]] && ! dpkg -s dbus-user-session &> /dev/null; then
    pkg_install dbus-user-session
    systemctl --user daemon-reload
    systemctl --user start dbus.socket || true
fi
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
        echo "   $binary 缺少 setuid 位，需要管理员权限添加"
        as_root chmod u+s "$binary"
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
    echo "   缺少 subuid/subgid 映射，需要管理员权限为 $CURRENT_USER 分配 $range"
    as_root usermod "${MAP_ARGS[@]}" "$CURRENT_USER"
    if [[ -n "$(podman ps -q 2>/dev/null)" ]]; then
        echo "   ⚠️  映射已添加。请执行 podman system migrate（会停止您正在运行的容器）后重跑本脚本。"
        exit 1
    fi
    podman system migrate
fi
echo "   ✅ subuid/subgid 映射存在"

# 低端口绑定
PORT_START_FILE="/proc/sys/net/ipv4/ip_unprivileged_port_start"
if (( $(cat "$PORT_START_FILE") > 80 )); then
    echo ""
    echo "   普通用户当前只能绑定 $(cat "$PORT_START_FILE") 及以上端口，绑定 80/443 需要修改内核参数。"
    echo "   将用管理员权限写入 /etc/sysctl.d/99-charon.conf 并执行 sysctl --system。"
    echo "   注意: 修改后本机任何用户都可以监听 80 及以上端口。"
    ALLOW_SYSCTL=""
    read -t 60 -r -p "   是否继续？(y/N) [60秒后默认 N]: " ALLOW_SYSCTL || true
    case "$ALLOW_SYSCTL" in
        [yY][eE][sS]|[yY]) ;;
        *) echo "   ❌ 未修改内核参数，无法绑定 80/443，脚本退出。"; exit 1 ;;
    esac
    as_root sh -c 'echo net.ipv4.ip_unprivileged_port_start=80 > /etc/sysctl.d/99-charon.conf && sysctl --system > /dev/null'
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
echo "🌐 [3/8] 测速并配置 Podman 镜像源..."

ask_cache
rank_mirrors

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
    [[ "$mirror" != "$CACHE_HTTP" ]] || echo 'insecure = true'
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
    # shellcheck disable=SC2016  # 参数由内层 sh 展开
    as_root sh -c 'mkdir -p "$1" && chown "$2" "$1"' sh "$CHARON_BASE_DIR" "$USER_UID:$(id -g)"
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
    echo "⚠️  检测到旧版系统级安装。需要停用并删除 /etc/systemd/system 中的旧单元（需管理员权限），"
    echo "   再改装为用户级服务。密钥和数据保留，代理会短暂中断。"
    MIGRATE=""
    read -t 30 -r -p "   继续迁移？(y/N) [30秒后默认 N]: " MIGRATE || true
    case "$MIGRATE" in
        [yY][eE][sS]|[yY]) ;;
        *) echo "   已取消，旧服务保持原样。"; exit 0 ;;
    esac
    as_root systemctl disable --now "$CHARON_SERVICE_NAME.socket" "$CHARON_SERVICE_NAME.service" || true
    as_root rm -f "$LEGACY_SERVICE" "$LEGACY_SOCKET"
    as_root systemctl daemon-reload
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
        echo "❌ 端口 $port 已被占用（需要管理员权限查看占用进程）："
        ensure_root_method
        listeners="$(as_root ss -Hlnp"$proto" "sport = :$port")"
        pids="$(grep -o 'pid=[0-9]*' <<<"$listeners" | cut -d= -f2 | sort -u || true)"
        if [[ -z "$pids" ]]; then
            echo "   $listeners"
        fi
        for pid in $pids; do
            echo "   PID $pid: $(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline" || true)"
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
if [[ "$ENV_FIXED" == "true" ]]; then
    echo "⚠️  当前 shell 不是 $CURRENT_USER 的完整登录会话。执行下列命令前请先用该用户重新登录（SSH 或控制台）。"
fi
echo "🔍 常用命令："
echo "   查看服务状态:  systemctl --user status $CHARON_SERVICE_NAME.service"
echo "   查看容器状态:  podman ps -a --filter name=$CHARON_SERVICE_NAME"
echo "   查看日志:      journalctl --user -u $CHARON_SERVICE_NAME.service -f"

# ------------------------------------------------------------------------------
# 首次部署时，创建管理员账户需要日志中的 setup code；在脚本结束前打印出来
# 参数: 读取容器日志所用的 podman 命令
# ------------------------------------------------------------------------------
show_setup_code() {
    local status="" code=""
    echo ""
    echo "⏳ 等待 Charon 就绪，检查是否需要创建管理员账户..."
    for _ in {1..30}; do
        status="$(curl -s --noproxy '*' --max-time 3 http://127.0.0.1:8080/api/v1/setup 2>/dev/null | tr -d ' \n' || true)"
        if [[ "$status" == *'"setupRequired":false'* ]]; then
            echo "✅ 管理员账户已存在，直接登录即可（不需要 setup code）"
            return 0
        fi
        # 每次启动都会生成新的 code，只认当前容器日志里最后一条
        code="$("$@" logs "$CHARON_SERVICE_NAME" 2>&1 \
            | sed -n 's/.*Setup code: \([A-Z2-7]*\)\..*/\1/p' | tail -n 1 || true)"
        if [[ -n "$code" ]] && { [[ -n "$status" ]] || ! command -v curl &> /dev/null; }; then
            break
        fi
        sleep 2
    done

    echo "=========================================="
    if [[ -n "$code" ]]; then
        echo "🔑 创建管理员账户用的 Setup code:"
        echo ""
        echo "   $code"
        echo ""
        echo "   在管理界面创建账户时填入。服务重启后会换成新的 code。"
    elif grep -q '^CHARON_SETUP_TOKEN=.' "$CHARON_ENV_FILE" 2>/dev/null \
        || [[ "$status" == *'"setup_code_required":true'* ]]; then
        echo "🔑 需要 setup code，但没有从日志中读到。"
        echo "   若设置过 CHARON_SETUP_TOKEN，请使用它的值；否则执行:"
        echo "   $* logs $CHARON_SERVICE_NAME 2>&1 | grep 'Setup code:'"
    else
        echo "ℹ️  暂时无法确认是否需要 setup code。如创建账户时要求填写，请执行:"
        echo "   $* logs $CHARON_SERVICE_NAME 2>&1 | grep 'Setup code:'"
    fi
    echo "=========================================="
}

show_setup_code podman
