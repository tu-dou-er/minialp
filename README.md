# Hostless Alpine Minimal

一个尽量精简、可通过 Dockerfile 构建的 Alpine Linux 容器环境，预装 Bash、Python 3、pip、Git、curl 和 CA 证书。

> **重要：** 这是 Linux 容器，不是完整 VPS/虚拟机。默认以非 root 用户运行；不能假设拥有 `systemd`、`systemctl`、内核模块、特权模式或完整的 `apk` 管理权限。平台是否提供交互式终端由 Hostless 自身决定，本仓库不能强制开启平台终端。

## 文件

- `Dockerfile`：Alpine 基础镜像、工具安装、端口和容器健康检查
- `server.py`：轻量 HTTP 服务，提供 `/health` 健康检查
- `start.sh`：容器启动脚本

## Hostless 部署建议

1. 将本仓库全部文件上传到一个 GitHub 仓库的根目录。
2. 在 Hostless 创建支持 Dockerfile / Docker 构建的 App，并连接该仓库。
3. 如果平台要求选择构建方式，选择 Dockerfile / Docker，而不是静态站点框架。
4. 容器监听 `0.0.0.0`，端口默认 `8080`。如果 Hostless 注入 `PORT` 环境变量，服务会使用该端口。
5. 健康检查路径填写 `/health`（若平台提供健康检查配置）；协议 HTTP，端口使用平台分配的应用端口或 `8080`。
6. 不需要设置 Build Command、Output Directory 或 npm 命令；Dockerfile 负责构建和启动。

Hostless 的界面字段和 Docker 支持可能因产品版本/套餐而异。如果 Hostless 不允许使用 Dockerfile，或不允许运行长期后台容器，这个仓库无法绕过该限制。

## 容器内可用命令

```sh
bash
python3 --version
python3 -m pip --version
git --version
curl --version
cat /etc/alpine-release
```

镜像使用非 root 用户 `app`。因此 `apk add` 等系统级安装命令通常没有权限。若需要额外 Alpine 软件包，应在 Dockerfile 的 `RUN apk add --no-cache ...` 中预先添加，然后重新构建。

## 本地测试（需要 Docker）

```sh
docker build -t hostless-alpine-minimal .
docker run --rm -p 8080:8080 hostless-alpine-minimal
```

另开终端验证：

```sh
curl http://127.0.0.1:8080/health
curl http://127.0.0.1:8080/
```

## 可选：交互式终端

如果 Hostless 控制台在应用成功运行后提供 Web Terminal / Exec / Console，可通过它执行命令。若平台只提供构建日志而不提供运行时 Exec，Dockerfile 本身无法创建平台终端。不要把 SSH 服务暴露到公网来替代平台终端，除非你已了解并配置好认证、密钥和网络安全。

## 许可

MIT
