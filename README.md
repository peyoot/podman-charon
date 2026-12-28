# Rootless Podman Charon installer

This is a Charon installation tool that uses Podman to achieve rootless operation. Charon is a web UI management panel based on Caddy, supporting automatic HTTPS, WAF, CrowdSec IDS, and Docker discovery, with a single container and zero configuration files. This solution is suitable for scenarios where you want a secure reverse proxy with web management using minimal resources. It uses a pre-packaged script to achieve one-click installation and configuration, making migration easy.

这是一个使用podman来实现rootless的Charon安装工具，Charon是基于Caddy 的Web UI 管理面板，支持自动 HTTPS、WAF、CrowdSec IDS 和 Docker 发现，单容器零配置文件。本方案适合希望用最少的资源获得带 Web 管理的安全反向代理的场景，用打包好的脚本来实现一键安装配置，方便迁移。

Image / 镜像: [`styxworks/charon`](https://hub.docker.com/r/styxworks/charon) · Upstream / 上游: <https://github.com/StyxWorks/charon>

## Which script / 选哪个脚本

| Script / 脚本 | Service / 服务 | Run as / 运行用户 |
|---|---|---|
| `install-podman-charon.sh` | rootless, `systemctl --user` | normal user / 普通用户 |
| `install-rootful-podman-charon.sh` | rootful, `systemctl` | normal user with sudo / 有 sudo 权限的普通用户 |

Use only one of them on a host: they share the directory `/opt/podman/charon-proxy` and the name `charon-proxy`.

同一台机器只用其中一个：两者共用目录 `/opt/podman/charon-proxy` 和名称 `charon-proxy`。

## Rootless install / Rootless 安装

Log in directly as the user (for example over SSH), not through `su` or `sudo`.

请直接用该用户登录（如 SSH），不要通过 `su` 或 `sudo` 切换。

```bash
chmod +x install-podman-charon.sh
```

```bash
./install-podman-charon.sh
```

When root is needed (installing packages, linger, sysctl) the script asks for your `sudo` password. If `sudo` is missing or your user may not use it, it asks for the root password through `su` instead.

需要管理员权限时（装软件包、linger、sysctl），脚本会提示输入你的 `sudo` 密码；没有 `sudo` 或当前用户无权使用时，改用 `su` 提示输入 root 密码。

Admin UI / 管理界面: `http://<server-ip>:8080`

Creating the first admin account needs the setup code from the log; both install scripts print it before they exit. A new code is issued on every restart until the account exists.

首次创建管理员账户需要日志中的 setup code，两个安装脚本结束前会打印出来。账户创建之前，每次重启都会换新的 code。

The script needs `apt` or `dnf`, and cgroup v2. It uses sudo only to install packages, set up subuid/subgid and linger, write `/etc/sysctl.d/99-charon.conf` (asks first; afterwards any local user can listen on ports 80 and up), create `/opt/podman/charon-proxy`, and remove an older system-level install (asks first). It does not change firewall rules: open 80/tcp, 443/tcp, 443/udp and 8080/tcp yourself.

脚本需要 `apt` 或 `dnf`，以及 cgroup v2。sudo 仅用于：安装软件包、配置 subuid/subgid 和 linger、写入 `/etc/sysctl.d/99-charon.conf`（会先询问；之后本机任何用户都能监听 80 及以上端口）、创建 `/opt/podman/charon-proxy`、移除旧版系统级安装（会先询问）。脚本不改防火墙，请自行放行 80/tcp、443/tcp、443/udp、8080/tcp。

### Network mode / 网络模式

```bash
./install-podman-charon.sh --network-mode=host
```

```bash
./install-podman-charon.sh --network-mode=pasta
```

| Mode / 模式 | Real client IP / 真实客户端 IP | Notes / 说明 |
|---|---|---|
| `host` (default / 默认) | yes / 有 | — |
| `pasta` | yes / 有 | Podman >= 4.4 + `passt`; otherwise falls back to `host` / 否则改用 `host` |
| `slirp4netns` | **no / 无** | Not recommended / 不推荐 |

> **Warning:** with `slirp4netns` the source IP is rewritten, so WAF and CrowdSec cannot act on real client IPs.
>
> **警告：** `slirp4netns` 模式下源 IP 会被改写，WAF/CrowdSec 无法按真实 IP 工作。

Pass the same `--network-mode` every time you re-run the script; without it the mode goes back to `host`.

重跑脚本时请带上相同的 `--network-mode`，否则会回到 `host`。

### Container discovery / 容器自动发现

Off by default; answer `y` when asked. Requires Podman >= 4.3. It mounts your user's Podman socket into the container, which gives Charon control over all of your containers.

默认关闭，询问时输入 `y` 启用。需要 Podman >= 4.3。它会把当前用户的 Podman socket 挂进容器，Charon 因此能控制该用户的所有容器。

In the rootful script, discovery mounts the system Podman socket and adds the container user to the socket's group (usually root). Anyone who controls Charon then effectively has root on the host.

rootful 脚本启用发现时会挂载系统级 Podman socket，并把容器用户加入 socket 所属组（通常是 root 组）。控制了 Charon 就相当于拥有宿主机 root 权限。

### Manage / 常用命令

```bash
systemctl --user status charon-proxy.service
```

```bash
journalctl --user -u charon-proxy.service -f
```

```bash
podman ps -a --filter name=charon-proxy
```

### Update the image / 更新镜像

Re-running the script does not pull a newer `latest`. / 重跑脚本不会拉取新的 `latest`。

```bash
podman pull docker.io/styxworks/charon:latest && systemctl --user restart charon-proxy.service
```

## Rootful install / Rootful 安装

```bash
chmod +x install-rootful-podman-charon.sh
```

```bash
./install-rootful-podman-charon.sh
```

```bash
sudo systemctl status charon-proxy.service
```

```bash
sudo podman pull docker.io/styxworks/charon:latest && sudo systemctl restart charon-proxy.service
```

## Registry mirrors / 镜像源

Both Charon install scripts test the registry sources on every run and configure those that pass, fastest first. Candidates: `docker.xuanyuan.me`, `docker.m.daocloud.io`, `docker.1ms.run`, `mirror.ccs.tencentyun.com` (reachable only inside Tencent Cloud) and Docker Hub itself. A source is dropped if it cannot serve `styxworks/charon`, or if its `latest` differs from Docker Hub's. If Docker Hub is unreachable, that last check is skipped and the script says so. The test usually takes seconds and can take about a minute on a bad network. The Orthrus script does not configure mirrors.

两个 Charon 安装脚本每次运行都会测试镜像源，把通过的按下载速度从快到慢写入配置。候选：`docker.xuanyuan.me`、`docker.m.daocloud.io`、`docker.1ms.run`、`mirror.ccs.tencentyun.com`（仅腾讯云内网可访问）以及 Docker Hub 本身。拉不到 `styxworks/charon`，或 `latest` 与 Docker Hub 不一致的源会被淘汰；无法直连 Docker Hub 时跳过后一项校验并给出提示。测速通常只需几秒到十几秒，网络差时约 1 分钟。Orthrus 脚本不配置镜像源。

Add your own sources with `CHARON_MIRRORS` (space-separated): a self-hosted pull-through cache, the Cloudflare relay below, or an Aliyun accelerator. Each entry is `[http://|https://]host[:port][/path]`. They are speed-tested with the others, so one is used first only if it is the fastest. An `http://` entry is written with `insecure = true`; use it only on a trusted network. Sources that need a login are not supported. Aliyun accelerator addresses are per account; Aliyun states they are only for use on Aliyun products and no longer sync the newest images.

用 `CHARON_MIRRORS`（空格分隔）添加自己的源：自建 pull-through cache、下面的 Cloudflare 中继或阿里云加速地址。每项格式为 `[http://|https://]主机[:端口][/路径]`。它们和其他源一起测速，最快时才排在最前。`http://` 的源会写入 `insecure = true`，仅用于可信内网。不支持需要登录的源。阿里云加速地址按账号分配，阿里云声明其仅限阿里云产品使用，且不再同步最新镜像。

```bash
CHARON_MIRRORS="your-id.mirror.aliyuncs.com http://192.168.1.10:5000" ./install-podman-charon.sh
```

To keep settings between runs, put them in `.env` next to the scripts. The scripts read only the variables listed in [`env.example`](env.example); variables set on the command line win. `.env` is ignored by git.

要保留设置，可写入脚本同目录的 `.env`。脚本只读取 [`env.example`](env.example) 中列出的变量，命令行里设置的优先。`.env` 不会被 git 提交。

```bash
cp env.example .env && chmod 600 .env
```

Skip the test and use the default order / 跳过测速、使用默认顺序：

```bash
CHARON_SKIP_MIRROR_TEST=1 ./install-podman-charon.sh
```

The rootful script takes the same two variables. / rootful 脚本支持同样的两个变量。

### Cloudflare Workers relay / 自建中继

[`worker.js`](worker.js) relays Docker Hub through Cloudflare Workers (it does not cache). It is pull only and serves only the addresses in `ALLOW_CIDRS`. To deploy it through the API, fill in the `CLOUDFLARE_*` variables in `.env`, then run the script below; it asks before replacing a Worker with the same name. `workers.dev` may be unreachable from some networks, so bind your own domain. You can also paste `worker.js` into the dashboard and set `ALLOW_CIDRS` yourself.

Anonymous pulls through the relay share Docker Hub's per-IP limit with other Workers users and often get HTTP 429. Set `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` (both) so the relay uses your account's limit instead. Use a "Public Repo Read-only" access token, never your password; every allowed address spends this account's quota.

[`worker.js`](worker.js) 通过 Cloudflare Workers 中继 Docker Hub（不做缓存），只支持拉取，且只服务 `ALLOW_CIDRS` 中的地址。用 API 部署：在 `.env` 中填写 `CLOUDFLARE_*` 变量后运行下面的脚本；覆盖同名 Worker 前会询问。部分网络访问不了 `workers.dev`，建议绑定自有域名。也可以手动把 `worker.js` 粘贴到控制台并自行设置 `ALLOW_CIDRS`。

匿名拉取时，中继和其他 Workers 用户共用 Docker Hub 的按 IP 限额，经常返回 HTTP 429。同时设置 `DOCKERHUB_USERNAME` 和 `DOCKERHUB_TOKEN` 后，改按你的账号计算限额。请使用权限为 "Public Repo Read-only" 的访问令牌，不要用账号密码；白名单内的机器都消耗该账号的额度。

```bash
./deploy-worker.sh --dry-run
```

```bash
./deploy-worker.sh
```

Then pass the address to the install script / 然后把地址交给安装脚本：`CHARON_MIRRORS="https://relay.example.com"`

## Upgrading from the old image / 从旧镜像升级

Back up first, then run the same script you installed with. Keys and data in `/opt/podman/charon-proxy` are kept. If the service is already running, answer `y` when asked to restart, otherwise the old container keeps running.

先备份，再运行当初安装用的脚本。`/opt/podman/charon-proxy` 中的密钥和数据会保留。如服务正在运行，询问是否重启时输入 `y`，否则仍在运行旧容器。

```bash
sudo tar -czf ~/charon-backup.tar.gz -C /opt/podman charon-proxy
```

The backup contains your secret keys; keep it private. / 备份包含密钥，请妥善保管。

Older versions of the rootless script also replaced `/etc/containers/registries.conf`; check that file if you have other registry settings.

旧版 rootless 脚本曾覆盖 `/etc/containers/registries.conf`，如有其他镜像仓库设置请检查该文件。

## Migrate to another server / 迁移

Copy `charon-proxy.env` and `charon-data/` to `/opt/podman/charon-proxy` on the new server, then run the script. Without the original `CHARON_ENCRYPTION_KEY`, encrypted data cannot be read.

把 `charon-proxy.env` 和 `charon-data/` 复制到新机器的 `/opt/podman/charon-proxy`，再运行脚本。没有原来的 `CHARON_ENCRYPTION_KEY` 将无法解密数据。

## Orthrus agent (other hosts) / Orthrus agent（其他主机）

Run `install-orthrus-agent.sh` on an internal host so Charon can discover its containers. The agent connects out to Charon, so that host needs no inbound port.

在内网主机上运行 `install-orthrus-agent.sh`，让 Charon 发现该主机的容器。agent 主动外连 Charon，该主机无需开放入站端口。

> **Important:** the Orthrus tunnel carries only the Docker API (discovery), not website traffic. To proxy to a container on that host, Charon must still reach its published port (same LAN or a VPN).
>
> **注意：** Orthrus 隧道只承载 Docker API（容器发现），不转发网站流量。要反代该主机上的容器，Charon 仍需能访问其发布的端口（同一局域网或 VPN）。

1. In Charon: **Hecate** → **Agent** → **Add Agent**; note the Agent ID and Auth Key. / 在 Charon 面板创建 agent，记下 Agent ID 和 Auth Key。
2. Save the key on the internal host (it stays out of your shell history). / 在内网主机保存 key（不会进入命令历史）：

```bash
(umask 077; read -rsp 'Auth Key: ' k && printf '%s' "$k" > orthrus_auth_key)
```

3. Install, replacing the URL and Agent ID. / 安装（替换 URL 和 Agent ID）：

```bash
./install-orthrus-agent.sh --server-url wss://charon.example.com --agent-id 00000000-0000-0000-0000-000000000000 --auth-key-file orthrus_auth_key
```

Add `--dry-run` to see what would be done. The script keeps its own copy of the key, so you can delete `orthrus_auth_key` afterwards; to re-run the script you need a key file again. / 加 `--dry-run` 只预览。脚本会另存一份 key 副本，之后可删除 `orthrus_auth_key`；重跑脚本时需要再提供 key 文件。

Uninstall (with `sudo` if you installed with `sudo`) / 卸载（用 `sudo` 安装的需用 `sudo`）：

```bash
./install-orthrus-agent.sh --uninstall
```

| Runtime / 运行时 | Supported / 支持 | Notes / 说明 |
|---|---|---|
| Docker (rootful) | yes / 支持 | user must be in the `docker` group, or use `sudo` / 用户需在 `docker` 组或用 `sudo` |
| Podman rootful (`sudo`) | yes / 支持 | the socket is usually root:root, so the agent joins GID 0 / socket 通常属 root 组，agent 加入 GID 0 |
| Podman rootless | Podman >= 4.3 | needs `systemctl --user enable --now podman.socket` / 需先启用用户级 socket |
| Docker rootless | no / 不支持 | see the upstream guide / 见上游指南 |

The agent is read-only by default; write access is enabled per agent in Charon. Re-running does not pull a newer image; use `--force` for that.

agent 默认只读，写权限需在 Charon 侧按 agent 单独开启。重跑不会拉取新镜像，如需更新请加 `--force`。
