#!/bin/bash
#
# Charon Proxy 反向代理 - 一键安装脚本（Rootful Podman 版）
# 适用系统: Ubuntu 22.04 / 24.04 LTS
#
# 设计目标:
#   - 一个脚本装完即用，Web 界面配置反向代理
#   - 以 rootful podman + host network 运行，root 直接绑 80/443，无需 socket activation
#   - 迁移只需带走: charon-proxy.env  和  charon-data/  两样东西
#
# 用法（以普通用户 ubuntu 运行，脚本内部按需 sudo）:
#   chmod +x install-rootful-podman-charon.sh
#   ./install-rootful-podman-charon.sh
#
set -euo pipefail

# ==============================================================================
# 🎯 配置区域
# ==============================================================================
CHARON_BASE_DIR="/opt/podman/charon-proxy"
CHARON_ENV_FILE="$CHARON_BASE_DIR/charon-proxy.env"
CHARON_SERVICE_NAME="charon-proxy"
TIMEZONE="Asia/Shanghai"
# 生产建议锁定具体版本（如 :0.40.7）而不是 :latest，避免自动升级引入回归
CHARON_IMAGE="docker.io/styxworks/charon:latest"

REGISTRY_MIRRORS=(
    "docker.1ms.run"
    "docker.m.daocloud.io"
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
echo "🔧 开始配置 Charon Proxy 反向代理（Rootful 模式）..."
echo "   集中目录: $CHARON_BASE_DIR"
echo "   服务名:   $CHARON_SERVICE_NAME"
echo ""

# ==============================================================================
# 🔍 是否启用本地容器自动发现（rootful podman socket）
# ==============================================================================
echo "🔍 是否启用本地容器自动发现？"
echo "   仅当你要代理【本机上的其他容器】时才需要；只代理远程/内网主机则无需启用。"
read -t 15 -r -p "   启用容器自动发现？(y/N) [15秒后默认 N]: " ENABLE_DISCOVERY || true
case "${ENABLE_DISCOVERY:-}" in
    [yY][eE][sS]|[yY]) ENABLE_DISCOVERY=true;  echo "   ✅ 将启用容器自动发现" ;;
    *)                 ENABLE_DISCOVERY=false; echo "   ℹ️ 跳过容器自动发现" ;;
esac

# ------------------------------------------------------------------------------
# 0. 检查 80/443 是否被其他进程占用（本服务已在运行时跳过，端口由它自己占用）
# ------------------------------------------------------------------------------
if ! systemctl is-active --quiet "$CHARON_SERVICE_NAME.service"; then
    PORT_BUSY=false
    for port in 80 443; do
        listeners="$(sudo ss -Hltnp "sport = :$port")"
        [[ -n "$listeners" ]] || continue
        PORT_BUSY=true
        echo "❌ 端口 $port 已被占用："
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
# 1. 安装 Podman
# ------------------------------------------------------------------------------
echo ""
echo "📦 [1/6] 检查并安装 Podman..."
if ! command -v podman &> /dev/null; then
    sudo apt update -qq
    sudo apt install -y podman
else
    echo "   ✅ Podman 已安装: $(podman --version)"
fi

# ------------------------------------------------------------------------------
# 2. 配置国内镜像加速器（写入 conf.d，不覆盖系统原文件）
# ------------------------------------------------------------------------------
echo ""
echo "🌐 [2/6] 测速并配置 Podman 镜像源..."
ask_cache
rank_mirrors

sudo mkdir -p /etc/containers/registries.conf.d
{
    echo '# 由 install-rootful-podman-charon.sh 生成'
    echo 'unqualified-search-registries = ["docker.io"]'
    echo ''
    echo '[[registry]]'
    echo 'prefix = "docker.io"'
    echo 'location = "docker.io"'
    for mirror in "${REGISTRY_MIRRORS[@]}"; do
        echo ''
        echo '[[registry.mirror]]'
        echo "location = \"$mirror\""
        [[ "$mirror" != "$CACHE_HTTP" ]] || echo 'insecure = true'
    done
} | sudo tee /etc/containers/registries.conf.d/99-charon-mirrors.conf > /dev/null
echo "   ✅ 已写入 /etc/containers/registries.conf.d/99-charon-mirrors.conf"

# ------------------------------------------------------------------------------
# 3. （可选）启用系统级 Podman socket，供容器发现使用
# ------------------------------------------------------------------------------
echo ""
echo "🔌 [3/6] 配置 Podman socket..."
if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    sudo systemctl enable --now podman.socket
    PODMAN_SOCK_PATH="/run/podman/podman.sock"
    [[ -S "$PODMAN_SOCK_PATH" ]] || { echo "   ❌ socket 不存在: $PODMAN_SOCK_PATH"; exit 1; }
    echo "   ✅ Podman socket 就绪: $PODMAN_SOCK_PATH"
else
    PODMAN_SOCK_PATH=""
    echo "   ℹ️ 已跳过"
fi

# ------------------------------------------------------------------------------
# 4. 创建目录 + 管理密钥文件(.env)
# ------------------------------------------------------------------------------
echo ""
echo "🔑 [4/6] 创建目录并管理密钥文件..."
sudo mkdir -p "$CHARON_BASE_DIR/charon-data"

if [[ -f "$CHARON_ENV_FILE" ]]; then
    echo "   ⏳ 检测到已存在密钥文件: $CHARON_ENV_FILE"
    if sudo grep -q '^CHARON_JWT_SECRET=.\+' "$CHARON_ENV_FILE" && \
       sudo grep -q '^CHARON_ENCRYPTION_KEY=.\+' "$CHARON_ENV_FILE"; then
        echo "   ✅ 密钥文件格式正确，沿用现有密钥（迁移场景）。"
    else
        echo "   ❌ 密钥文件存在但格式不符（必须含非空的 CHARON_JWT_SECRET 与 CHARON_ENCRYPTION_KEY）。"
        echo "      为避免破坏数据，脚本退出。如确需重建密钥（会导致已有加密数据无法解密）："
        echo "      sudo mv $CHARON_ENV_FILE ${CHARON_ENV_FILE}.bak"
        exit 1
    fi
else
    echo "   ⏳ 未检测到密钥文件，正在生成..."
    NEW_JWT_SECRET="$(openssl rand -hex 32)"
    NEW_ENCRYPTION_KEY="$(openssl rand -base64 32)"
    sudo tee "$CHARON_ENV_FILE" > /dev/null <<EOF
# Charon Proxy 密钥文件 - 请妥善备份，勿泄露
# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')
CHARON_JWT_SECRET=$NEW_JWT_SECRET
CHARON_ENCRYPTION_KEY=$NEW_ENCRYPTION_KEY
EOF
    echo "   ✅ 已生成新密钥: $CHARON_ENV_FILE"
    echo "   🔐 请务必备份！丢失 CHARON_ENCRYPTION_KEY 将无法解密已有数据。"
fi
sudo chmod 600 "$CHARON_ENV_FILE"

# ------------------------------------------------------------------------------
# 5. 预拉取镜像
# ------------------------------------------------------------------------------
echo ""
echo "📥 [5/6] 预拉取 Charon 镜像..."
if sudo podman image exists "$CHARON_IMAGE" 2>/dev/null; then
    echo "   ✅ 镜像已存在"
else
    sudo podman pull "$CHARON_IMAGE" || { echo "   ❌ 镜像拉取失败"; exit 1; }
    echo "   ✅ 镜像拉取成功"
fi

# ------------------------------------------------------------------------------
# 6. 生成 systemd 系统服务并启动
# ------------------------------------------------------------------------------
echo ""
echo "⚙️ [6/6] 生成 systemd 单元并启动..."

# 可选：容器发现时挂载 podman socket。为空时仅多一个空格，不影响 systemd 解析。
if [[ "$ENABLE_DISCOVERY" == "true" ]]; then
    # 镜像以非 root 用户 charon 运行，需加入 socket 所属组才能访问（通常为 GID 0，即 root 组）
    SOCK_GID="$(sudo stat -c '%g' "$PODMAN_SOCK_PATH")"
    DISCOVERY_ARG="--group-add $SOCK_GID -v $PODMAN_SOCK_PATH:/var/run/docker.sock:ro"
    if [[ "$SOCK_GID" == "0" ]]; then
        DISCOVERY_ARG="-e ALLOW_DOCKER_SOCK_GID_0=true $DISCOVERY_ARG"
    fi
else
    DISCOVERY_ARG=""
fi

# 关键：ExecStart 写成【单行】，避免反斜杠续行遇到空变量时断裂
UNIT_FILE="/etc/systemd/system/$CHARON_SERVICE_NAME.service"
OLD_UNIT="$(cat "$UNIT_FILE" 2>/dev/null || true)"
WAS_ACTIVE=false
if systemctl is-active --quiet "$CHARON_SERVICE_NAME.service"; then
    WAS_ACTIVE=true
fi

sudo tee "$UNIT_FILE" > /dev/null <<EOF
[Unit]
Description=Charon Proxy Reverse Proxy (Rootful Podman, host network)
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
NotifyAccess=all
Environment=PODMAN_SYSTEMD_UNIT=%n
Restart=on-failure
RestartSec=5
TimeoutStartSec=300
ExecStart=/usr/bin/podman run --rm --replace --name $CHARON_SERVICE_NAME --network=host --sdnotify=conmon --env-file $CHARON_ENV_FILE $DISCOVERY_ARG -v $CHARON_BASE_DIR/charon-data:/app/data:U -e TZ=$TIMEZONE $CHARON_IMAGE
ExecStop=/usr/bin/podman stop -t 10 $CHARON_SERVICE_NAME

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl reset-failed "$CHARON_SERVICE_NAME.service" 2>/dev/null || true
sudo systemctl enable --now "$CHARON_SERVICE_NAME.service"

# enable --now 不会重启已在运行的服务；配置（如镜像名）有变化时询问是否重启
if [[ "$WAS_ACTIVE" == "true" && "$OLD_UNIT" != "$(cat "$UNIT_FILE")" ]]; then
    echo ""
    echo "⚠️ 服务配置已变化，当前运行的仍是旧容器。重启会短暂中断代理（数据保留）。"
    RESTART_NOW=""
    read -t 30 -r -p "   现在重启？(y/N) [30秒后默认 N]: " RESTART_NOW || true
    case "$RESTART_NOW" in
        [yY][eE][sS]|[yY]) sudo systemctl restart "$CHARON_SERVICE_NAME.service" ;;
        *) echo "   ℹ️ 稍后手动执行: sudo systemctl restart $CHARON_SERVICE_NAME.service" ;;
    esac
fi

sleep 3
if sudo systemctl is-active "$CHARON_SERVICE_NAME.service" &>/dev/null; then
    echo "   ✅ 服务已启动"
else
    echo "   ❌ 服务未能启动，最近日志："
    sudo journalctl -u "$CHARON_SERVICE_NAME.service" -n 30 --no-pager
    exit 1
fi

echo ""
echo "=========================================="
echo "✅ Charon Proxy 配置完成！"
echo "=========================================="
echo "📌 管理界面: http://你的服务器IP:8080"
echo "📌 密钥文件: $CHARON_ENV_FILE"
echo "📌 数据目录: $CHARON_BASE_DIR/charon-data"
echo ""
echo "💡 迁移到新机：复制 $CHARON_ENV_FILE 和 $CHARON_BASE_DIR/charon-data/ 到相同路径，再运行本脚本。"
echo ""
echo "🔍 常用命令："
echo "   状态: sudo systemctl status $CHARON_SERVICE_NAME.service"
echo "   日志: sudo journalctl -u $CHARON_SERVICE_NAME.service -f"
echo "   容器: sudo podman ps -a --filter name=$CHARON_SERVICE_NAME"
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

show_setup_code sudo podman
