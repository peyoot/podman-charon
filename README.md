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

Admin UI / 管理界面: `http://<server-ip>:8080`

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
