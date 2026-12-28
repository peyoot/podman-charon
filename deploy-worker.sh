#!/bin/bash
#
# 通过 Cloudflare API 部署 worker.js（Docker Hub 只读中继）
# 用法: ./deploy-worker.sh [--dry-run] [--force]
# 参数从脚本同目录的 .env 或环境变量读取，见 env.example
#
set -euo pipefail

# 读取脚本同目录的 .env。只解析下列变量，不执行文件内容；
# 命令行里已设置的环境变量优先
load_dotenv() {
    local file line key value
    local keys=" CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID CLOUDFLARE_WORKER_NAME CLOUDFLARE_ALLOW_CIDRS CLOUDFLARE_CUSTOM_DOMAIN CLOUDFLARE_ZONE_ID DOCKERHUB_USERNAME DOCKERHUB_TOKEN "
    file="$SCRIPT_DIR/.env"
    [[ -f "$file" && -r "$file" ]] || return 0
    if [[ -n "$(find "$file" -perm /077 2>/dev/null)" ]]; then
        echo "⚠️  $file 可被其他用户读取，建议执行: chmod 600 $file"
    fi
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

die() {
    echo "❌ $*" >&2
    exit 1
}

# 调用 Cloudflare API。token 经 stdin 传给 curl，不出现在进程列表
# 成功返回 0；响应原文存入 CF_RAW，去掉空白的副本存入 CF_BODY（供匹配），状态码存入 CF_CODE
cf_api() {
    local method="$1" path="$2" response
    shift 2
    response="$(printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN" \
        | curl -sS -H @- --connect-timeout 10 --max-time 60 -X "$method" -w '\n%{http_code}' "$@" \
            "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID$path")" \
        || die "无法连接 Cloudflare API"
    CF_CODE="${response##*$'\n'}"
    CF_RAW="${response%$'\n'*}"
    CF_BODY="$(tr -d ' \n\r\t' <<<"$CF_RAW")"
    [[ "$CF_CODE" == 2* && "$CF_BODY" == *'"success":true'* ]]
}

cf_fail() {
    die "$1 失败 (HTTP $CF_CODE): $CF_RAW"
}

# 绑定域名返回 409 时说明占用情况和处理办法。只查询，不改动已有配置
domain_in_use() {
    local error="$CF_RAW" owner=""
    if cf_api GET "/workers/domains?hostname=$CLOUDFLARE_CUSTOM_DOMAIN"; then
        owner="$(grep -o '"service":"[^"]*"' <<<"$CF_BODY" | head -n1 | cut -d'"' -f4 || true)"
    fi
    echo "❌ 绑定域名失败 (HTTP 409): $error"
    echo
    echo "Worker 代码和变量已上传，$CLOUDFLARE_CUSTOM_DOMAIN 的现有指向没有改动。处理办法（任选一种）:"
    echo "  A. 换一个未使用的子域名: 修改 CLOUDFLARE_CUSTOM_DOMAIN 后重新运行本脚本"
    echo "  B. 沿用这个域名（从移除到重新绑定期间域名不可用）:"
    if [[ -n "$owner" && "$owner" != "$CLOUDFLARE_WORKER_NAME" ]]; then
        echo "     1) 它绑定在 Worker \"$owner\" 上: 在该 Worker 的 Settings → Domains & Routes 中移除"
        echo "     2) 重新运行本脚本"
    else
        echo "     1) 如果它是某个 Pages 项目的域名: 在 DNS 中删除指向 *.pages.dev 的 CNAME 记录，"
        echo "        再到该项目的 Custom domains 中移除域名"
        echo "     2) 否则检查 DNS 记录和其他 Worker 是否占用了它"
        echo "     3) 重新运行本脚本"
    fi
    exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=false
FORCE=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --force) FORCE=true ;;
        -h|--help)
            echo "用法: $0 [--dry-run] [--force]"
            echo "  --dry-run  只检查参数并打印要做的事，不访问 Cloudflare"
            echo "  --force    同名 Worker 已存在时不询问，直接覆盖"
            echo "参数见 env.example"
            exit 0 ;;
        *) die "未知参数: $arg" ;;
    esac
done

load_dotenv

CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-}"
CLOUDFLARE_WORKER_NAME="${CLOUDFLARE_WORKER_NAME:-charon-hub-relay}"
CLOUDFLARE_ALLOW_CIDRS="${CLOUDFLARE_ALLOW_CIDRS:-}"
CLOUDFLARE_CUSTOM_DOMAIN="${CLOUDFLARE_CUSTOM_DOMAIN:-}"
CLOUDFLARE_ZONE_ID="${CLOUDFLARE_ZONE_ID:-}"
DOCKERHUB_USERNAME="${DOCKERHUB_USERNAME:-}"
DOCKERHUB_TOKEN="${DOCKERHUB_TOKEN:-}"

[[ -n "$CLOUDFLARE_API_TOKEN" ]] || die "缺少 CLOUDFLARE_API_TOKEN（见 env.example）"
[[ "$CLOUDFLARE_ACCOUNT_ID" =~ ^[0-9a-f]{32}$ ]] || die "CLOUDFLARE_ACCOUNT_ID 应为 32 位十六进制"
[[ "$CLOUDFLARE_WORKER_NAME" =~ ^[a-z0-9_][a-z0-9_-]*$ ]] || die "CLOUDFLARE_WORKER_NAME 只能用小写字母、数字、- 和 _"
ALLOW_CIDRS="${CLOUDFLARE_ALLOW_CIDRS//[[:space:]]/}"
[[ -n "$ALLOW_CIDRS" ]] || die "缺少 CLOUDFLARE_ALLOW_CIDRS（留空时中继拒绝所有请求）"
[[ "$ALLOW_CIDRS" =~ ^[0-9A-Fa-f.:/,]+$ ]] || die "CLOUDFLARE_ALLOW_CIDRS 应为逗号分隔的 IP 或 CIDR"
if [[ -n "$CLOUDFLARE_CUSTOM_DOMAIN" ]]; then
    [[ "$CLOUDFLARE_CUSTOM_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || die "CLOUDFLARE_CUSTOM_DOMAIN 只填域名，不带 https://"
    [[ "$CLOUDFLARE_ZONE_ID" =~ ^[0-9a-f]{32}$ ]] || die "使用自定义域名时需要 CLOUDFLARE_ZONE_ID"
fi
if [[ -n "$DOCKERHUB_USERNAME$DOCKERHUB_TOKEN" ]]; then
    [[ -n "$DOCKERHUB_USERNAME" && -n "$DOCKERHUB_TOKEN" ]] || die "DOCKERHUB_USERNAME 和 DOCKERHUB_TOKEN 需同时设置"
    [[ "$DOCKERHUB_USERNAME" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "DOCKERHUB_USERNAME 格式不对"
    [[ "$DOCKERHUB_TOKEN" =~ ^[A-Za-z0-9_-]+$ ]] || die "DOCKERHUB_TOKEN 格式不对（应为访问令牌 dckr_pat_...，不要用账号密码）"
fi
[[ -f "$SCRIPT_DIR/worker.js" ]] || die "找不到 $SCRIPT_DIR/worker.js"
command -v curl &> /dev/null || die "需要 curl"

echo "Worker:      $CLOUDFLARE_WORKER_NAME"
echo "ALLOW_CIDRS: $ALLOW_CIDRS"
echo "访问入口:    ${CLOUDFLARE_CUSTOM_DOMAIN:-workers.dev 子域名}"
echo "Docker Hub:  ${DOCKERHUB_USERNAME:-匿名（与其他 Workers 用户共用限额）}"
if [[ "$DRY_RUN" == "true" ]]; then
    echo "（dry-run: 未访问 Cloudflare）"
    exit 0
fi

# 覆盖已有的同名 Worker 前先确认
cf_api GET /workers/scripts || cf_fail "读取 Worker 列表"
if [[ "$CF_BODY" == *"\"id\":\"$CLOUDFLARE_WORKER_NAME\""* && "$FORCE" != "true" ]]; then
    echo "⚠️  账户中已有同名 Worker。覆盖会替换它的代码和变量。"
    ANSWER=""
    read -t 30 -r -p "   继续？(y/N): " ANSWER || true
    [[ "$ANSWER" =~ ^[yY]([eE][sS])?$ ]] || die "已取消，未做修改"
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
# 账号凭据按 secret 上传；只写入权限为 600 的临时文件，不经过命令行参数
bindings="$(printf '{"type":"plain_text","name":"ALLOW_CIDRS","text":"%s"}' "$ALLOW_CIDRS")"
if [[ -n "$DOCKERHUB_TOKEN" ]]; then
    bindings+="$(printf ',{"type":"secret_text","name":"%s","text":"%s"}' \
        DOCKERHUB_USERNAME "$DOCKERHUB_USERNAME" DOCKERHUB_TOKEN "$DOCKERHUB_TOKEN")"
fi
printf '{"main_module":"worker.js","compatibility_date":"2026-12-01","bindings":[%s]}' \
    "$bindings" > "$tmp"

echo "⏳ 上传 worker.js..."
cf_api PUT "/workers/scripts/$CLOUDFLARE_WORKER_NAME" \
    -F "metadata=@$tmp;type=application/json" \
    -F "worker.js=@\"$SCRIPT_DIR/worker.js\";filename=worker.js;type=application/javascript+module" \
    || cf_fail "上传"

if [[ -n "$CLOUDFLARE_CUSTOM_DOMAIN" ]]; then
    echo "⏳ 绑定自定义域名..."
    cf_api PUT /workers/domains -H 'Content-Type: application/json' --data \
        "{\"hostname\":\"$CLOUDFLARE_CUSTOM_DOMAIN\",\"service\":\"$CLOUDFLARE_WORKER_NAME\",\"zone_id\":\"$CLOUDFLARE_ZONE_ID\",\"enabled\":true}" \
        || { [[ "$CF_CODE" != "409" ]] || domain_in_use; cf_fail "绑定域名（代码已上传）"; }
    URL="https://$CLOUDFLARE_CUSTOM_DOMAIN"
else
    cf_api POST "/workers/scripts/$CLOUDFLARE_WORKER_NAME/subdomain" \
        -H 'Content-Type: application/json' --data '{"enabled":true}' \
        || cf_fail "启用 workers.dev（代码已上传）"
    subdomain=""
    if cf_api GET /workers/subdomain; then
        subdomain="$(sed -n 's/.*"subdomain":"\([^"]*\)".*/\1/p' <<<"$CF_BODY")"
    fi
    URL="https://$CLOUDFLARE_WORKER_NAME.${subdomain:-<你的子域名>}.workers.dev"
fi

echo "✅ 部署完成: $URL"
echo "   安装 Charon 时使用: CHARON_MIRRORS=\"$URL\""
