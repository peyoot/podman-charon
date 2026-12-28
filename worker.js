// worker.js —— Cloudflare Workers 上的 Docker Hub 只读中继（带 CIDR 白名单）
//
// 部署: 运行 ./deploy-worker.sh，或手动粘贴到 Workers（Pages 项目中需改名为 _worker.js）。
// 变量: ALLOW_CIDRS  逗号分隔，支持 IPv4 和 IPv6，如 "203.0.113.0/24,2001:db8::/32"
//       必须设置，留空时拒绝所有请求。
//       DOCKERHUB_USERNAME / DOCKERHUB_TOKEN（可选，须同时设置）: 用自己的账号
//       申请拉取 token，避免与其他用户共用匿名限额。TOKEN 请用权限为
//       "Public Repo Read-only" 的个人访问令牌，并按 Secret 类型保存。
// 它只做拉取转发（GET/HEAD），不支持 push，也不缓存镜像。

const HUB = 'https://registry-1.docker.io'
const AUTH = 'https://auth.docker.io'
const MAX_REDIRECTS = 5

// 允许代为跟随的重定向目标。Docker 更换 CDN 时需要在这里添加
function isAllowedRedirect(target) {
  const host = target.hostname
  return target.protocol === 'https:' && (
    host === new URL(HUB).hostname ||
    host === 'production.cloudfront.docker.com' ||
    host === 'production.cloudflare.docker.com' ||
    /^docker-images-prod\.[0-9a-z]+\.r2\.cloudflarestorage\.com$/.test(host))
}

// 非仓库请求返回的占位页
const FAKE_PAGE = `<!DOCTYPE html><html><head><title>Welcome to nginx!</title></head>
<body><h1>Welcome to nginx!</h1></body></html>`

// ---------------------------------------------------------------- CIDR
function parseIPv4(ip) {
  const parts = ip.split('.')
  if (parts.length !== 4) return null
  let n = 0n
  for (const p of parts) {
    if (!/^\d{1,3}$/.test(p) || +p > 255) return null
    n = (n << 8n) | BigInt(p)
  }
  return { bits: 32, n }
}

function parseIPv6(ip) {
  // 末尾的 IPv4 写法（::ffff:1.2.3.4）先换成两个十六进制段
  const tail = ip.match(/^(.*:)(\d+\.\d+\.\d+\.\d+)$/)
  if (tail) {
    const v4 = parseIPv4(tail[2])
    if (!v4) return null
    ip = tail[1] + (v4.n >> 16n).toString(16) + ':' + (v4.n & 0xffffn).toString(16)
  }
  const halves = ip.split('::')
  if (halves.length > 2) return null
  const head = halves[0] ? halves[0].split(':') : []
  const rest = halves[1] ? halves[1].split(':') : []
  const missing = 8 - head.length - rest.length
  if (halves.length === 1 ? missing !== 0 : missing < 1) return null
  let n = 0n
  for (const g of [...head, ...Array(missing).fill('0'), ...rest]) {
    if (!/^[0-9a-fA-F]{1,4}$/.test(g)) return null
    n = (n << 16n) | BigInt('0x' + g)
  }
  return { bits: 128, n }
}

function parseIP(ip) {
  return ip.includes(':') ? parseIPv6(ip) : parseIPv4(ip)
}

// ::ffff:a.b.c.d 按 IPv4 处理；len 为对应写法的前缀长度
function unmap(addr, len) {
  if (addr.bits === 128 && addr.n >> 32n === 0xffffn && len >= 96) {
    return [{ bits: 32, n: addr.n & 0xffffffffn }, len - 96]
  }
  return [addr, len]
}

function inCIDR(ip, cidr) {
  const [net, len] = cidr.split('/')
  let a = parseIP(ip)
  let b = parseIP(net)
  if (!a || !b) return false
  let bits = len === undefined ? b.bits : /^\d+$/.test(len) ? +len : -1
  if (bits < 0 || bits > b.bits) return false
  ;[a] = unmap(a, a.bits)
  ;[b, bits] = unmap(b, bits)
  if (a.bits !== b.bits) return false
  const shift = BigInt(a.bits - bits)
  return (a.n >> shift) === (b.n >> shift)
}

// ---------------------------------------------------------------- 转发
// 去掉 Cloudflare 和代理链添加的请求头，以及 Cookie
function upstreamHeaders(request) {
  const headers = new Headers(request.headers)
  for (const name of [...headers.keys()]) {
    if (name === 'host' || name === 'cookie' || name.startsWith('cf-') || name.startsWith('x-forwarded-') || name === 'x-real-ip') {
      headers.delete(name)
    }
  }
  return headers
}

// 官方镜像在 Hub 上的全名是 library/<名字>
function addLibraryToScope(scope) {
  return scope.replace(/(^| )repository:([^/: ]+):/g, '$1repository:library/$2:')
}

// 只保留仓库的拉取权限，避免账号 token 被申请到其他权限
function pullOnlyScopes(values) {
  return values.flatMap(value => value.split(' '))
    .map(scope => scope.match(/^repository:([^:]+):/))
    .filter(Boolean)
    .map(match => `repository:${match[1]}:pull`)
}

// 用中继配置的账号申请 token。不透传客户端的其他参数
// （如 offline_token 会换来长期有效的 refresh token）
async function accountToken(request, url, env) {
  const target = new URL('/token', AUTH)
  target.searchParams.set('service', 'registry.docker.io')
  for (const scope of pullOnlyScopes(url.searchParams.getAll('scope').map(addLibraryToScope))) {
    target.searchParams.append('scope', scope)
  }
  const headers = upstreamHeaders(request)
  headers.set('authorization', 'Basic ' + btoa(`${env.DOCKERHUB_USERNAME}:${env.DOCKERHUB_TOKEN}`))
  const upstream = await fetch(target, { headers })
  const responseHeaders = new Headers(upstream.headers)
  responseHeaders.delete('access-control-allow-origin')
  return new Response(upstream.body, { status: upstream.status, headers: responseHeaders })
}

async function handleToken(request, url, env) {
  if (env.DOCKERHUB_USERNAME && env.DOCKERHUB_TOKEN) {
    if (request.method !== 'GET') return new Response('Method Not Allowed\n', { status: 405, headers: { Allow: 'GET' } })
    return accountToken(request, url, env)
  }
  const target = new URL('/token', AUTH)
  for (const [key, value] of url.searchParams) {
    target.searchParams.append(key, key === 'scope' ? addLibraryToScope(value) : value)
  }
  const init = { method: request.method, headers: upstreamHeaders(request) }
  if (request.method === 'POST') init.body = await request.arrayBuffer()
  return fetch(target, init)
}

async function handleRegistry(request, url) {
  // 只有一段的仓库名（如 nginx）才补 library/；styxworks/charon 保持原样
  const path = url.pathname.replace(/^\/v2\/([^/]+)\/(manifests|blobs|tags)\//, '/v2/library/$1/$2/')
  // 只读中继: 拒绝 push、删除等写操作
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    return new Response('Method Not Allowed: pull only\n', { status: 405, headers: { Allow: 'GET, HEAD' } })
  }

  let target = new URL(path + url.search, HUB)
  let upstream = await fetch(target, {
    method: request.method,
    headers: upstreamHeaders(request),
    redirect: 'manual'
  })

  // 镜像层会重定向到 Hub 的 CDN。由 Worker 代为下载，客户端不必能直连 CDN
  for (let i = 0; i < MAX_REDIRECTS; i++) {
    const location = upstream.headers.get('location')
    if (![301, 302, 303, 307, 308].includes(upstream.status) || !location) break
    target = new URL(location, target)
    if (!isAllowedRedirect(target)) {
      return new Response(`Bad Gateway: redirect to ${target.hostname} is not allowed\n`, { status: 502 })
    }
    // CDN 使用签名链接，带上 Authorization 会被拒绝
    const headers = upstreamHeaders(request)
    headers.delete('authorization')
    upstream = await fetch(target, { method: request.method, headers, redirect: 'manual' })
  }

  const headers = new Headers(upstream.headers)
  // 让客户端回到本中继取 token，而不是直连 auth.docker.io
  const challenge = headers.get('www-authenticate')
  if (challenge) headers.set('www-authenticate', challenge.replace(AUTH, url.origin))
  headers.delete('content-security-policy')
  headers.delete('clear-site-data')
  headers.set('access-control-allow-origin', '*')

  return new Response(upstream.body, { status: upstream.status, headers })
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url)

    // 来源限制。只信任 CF-Connecting-IP，X-Forwarded-For 可以伪造
    const allowList = (env.ALLOW_CIDRS || '').split(',').map(s => s.trim()).filter(Boolean)
    if (allowList.length === 0) {
      return new Response('Forbidden: ALLOW_CIDRS not configured\n', { status: 403 })
    }
    const clientIP = request.headers.get('CF-Connecting-IP') || ''
    if (!allowList.some(cidr => inCIDR(clientIP, cidr))) {
      return new Response(`Forbidden: ${clientIP} is not in ALLOW_CIDRS\n`, { status: 403 })
    }

    if (url.pathname === '/token') return handleToken(request, url, env)
    if (url.pathname === '/v2' || url.pathname.startsWith('/v2/')) return handleRegistry(request, url)

    return new Response(FAKE_PAGE, { headers: { 'Content-Type': 'text/html; charset=utf-8' } })
  }
}
