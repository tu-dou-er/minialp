# Hostless Alpine – Argo VLESS WS

精简容器：Cloudflare 固定 Tunnel + Xray VLESS/WebSocket + 普通博客首页 + UUID 订阅接口。

## 工作方式

- Cloudflare Tunnel 的 Public Hostname 指向 `http://localhost:8000`
- 容器内 Nginx 在 `127.0.0.1:8000` 接收 HTTP/WebSocket
- `/ws` 反向代理到 Xray `127.0.0.1:10000`
- `/` 显示普通博客，不展示代理信息
- `/<UUID>` 返回 Base64 编码的单节点 VLESS 订阅
- `/health` 提供 Hostless 健康检查

## Hostless 环境变量

必填：

- `TUNNEL_TOKEN`：Cloudflare 固定 Tunnel Token
- `DOMAIN`：公网主机名，例如 `node.example.com`（不带协议和端口）
- `UUID`：标准 UUID

可选：

- `PORT=8000`：HTTP 入口/健康检查端口（监听容器网卡，供 Hostless 健康检查使用）
- `XRAY_PORT=10000`：Xray 容器内部监听端口
- `WS_PATH=/ws`：WebSocket 路径

## Cloudflare 一次性设置

在 Cloudflare Zero Trust 创建一个 remotely-managed Cloudflared Tunnel，复制 Tunnel Token。

为该 Tunnel 添加 Public Hostname：

- Hostname：与 `DOMAIN` 完全一致，例如 `node.example.com`
- Service type：HTTP
- URL：`localhost:8000`

不要把 Public Hostname 的 Service URL 填成 `10000`。Tunnel 访问的是 Nginx HTTP 入口，Nginx 再将 `/ws` 转给 Xray。

## 构建和部署

1. 将整个目录上传到 GitHub 仓库根目录。
2. Hostless Build System 选择 Docker，Dockerfile Path 填 `Dockerfile`。
3. 添加上述环境变量。
4. Hostless 应用端口设置为 `8000`。
5. 重新构建并部署。
6. 检查 Cloudflare Tunnel 显示 Healthy/Connected。

## 客户端

订阅地址：

`https://DOMAIN/UUID`

将 `DOMAIN` 替换成真实域名，`UUID` 替换成环境变量中的 UUID。把该 URL 作为订阅地址添加到支持 Base64 VLESS 订阅的客户端。

单节点参数：

- 地址：`DOMAIN`
- 端口：`443`
- UUID：环境变量 `UUID`
- 加密：`none`
- 传输：WebSocket
- WS 路径：`WS_PATH`
- TLS：开启
- SNI/Host：`DOMAIN`

## 安全说明

- 博客首页不显示代理参数、UUID 或订阅链接。
- UUID URL 本身就是订阅凭证；任何拿到完整 URL 的人都能获取节点配置。不要公开分享。
- HTTP access log 不记录请求路径，订阅响应设置 no-store。
- 如需更强隔离，可在后续版本加入独立 `SUB_TOKEN`，将订阅地址与 VLESS UUID 分开。
- Cloudflare Tunnel/Cloudflare 网络策略、域名代理状态和 Hostless 的运行策略均会影响可用性。
- 本项目不提供 UDP 转发；它是 VLESS over WebSocket over HTTP(S)/Cloudflare Tunnel。
- 本项目运行时不写 `/app` 或 `/home`；生成的 Xray/Nginx 配置及临时文件放在 `/tmp`。
- Xray 与 cloudflared 以非 root 用户运行。软件包和二进制在 Docker 构建阶段安装。

## 故障排查

- Tunnel 不连接：检查 `TUNNEL_TOKEN` 是否完整、未过期，Cloudflare Tunnel 状态和日志。
- 域名打不开：检查 Public Hostname 是否精确匹配 `DOMAIN`，Service 是否为 `http://localhost:8000`。
- 首页正常但 WS 不通：检查 `WS_PATH` 与客户端路径是否完全一致，并确认 Cloudflare 没有额外拦截 WebSocket。
- 订阅返回 404：检查 URL 路径是否与 `UUID` 完全一致。
- 构建失败：检查目标架构是否为 amd64/arm64，以及 GitHub Release 下载是否可用。
