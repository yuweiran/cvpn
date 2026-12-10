# Google Cloud 自用代理（Clash Verge 方案）外部资源准备清单

本文档列出除**本代码仓库（`cvpn`）**和 **Google Cloud 账号**之外，从零搭建并日常使用本项目的 GCP 代理（`sing-box` VLESS + REALITY，适配 Clash Verge 订阅/导入）所需的全部外部资源、费用说明与核对清单。

> 本仓库同时保留了原有的 WireGuard 方案（`deploy/compose.yaml` + `README.cvpn.md`）。如果你需要从中国大陆网络直连海外 Google Cloud 并获得类似 Clash Verge 订阅的国内外自动分流体验，请使用本清单对应的 `deploy/gcp-proxy/` 方案。

---

## 一、快速核对表（先看这里）

### 1. 必选资源（无论是否购买域名都需要）

- [ ] **Google 账号 + 国际信用卡/借记卡（Visa / Mastercard / Amex）**
  - 用于开通 Google Cloud Billing（结算账号）。即使使用 $300 / 90 天新人试用金或 Always Free 永久免费机型，GCP 也强制要求绑定有效外币卡。
- [ ] **GCP 预算告警（Budget Alert）**
  - 强烈建议在开通 VM 前就建好（例如设置每月 $5 / $10 提醒邮件），避免误选计费项或流量异常产生高额账单。
- [ ] **电脑端代理客户端：Clash Verge Rev**
  - 支持 Windows / macOS / Linux，底层使用 Mihomo（Clash Meta）内核，原生支持本项目生成的 `VLESS + REALITY` 与国内外分流规则。
  - **务必只从官方渠道获取**：[Clash Verge Rev GitHub Releases](https://github.com/clash-verge-rev/clash-verge-rev/releases)（切勿通过搜索引擎广告或第三方下载站下载，以防木马）。
- [ ] **本地 SSH / 文件传输工具**
  - Windows 10/11 已自带 OpenSSH（`ssh`、`scp`），可直接使用 `.\scripts\gcp-proxy.ps1 fetch -SshTarget <USER>@<VM_IP>` 拉取配置。
  - **推荐安装** [Google Cloud CLI (`gcloud`)](https://cloud.google.com/sdk/docs/install)：可直接通过 **IAP 隧道**登录 VM 和拉取 `clash-verge.yaml`，无需向公网开放 TCP 22 端口。
  - 若暂不安装 `gcloud`，也可先用 GCP 网页控制台自带的浏览器 SSH 与 Cloud Shell。
- [ ] **首次部署的基础网络条件**
  - 本地电脑在**部署前**需要能访问 Google Cloud 控制台以及下载 Clash Verge Rev 安装包。
  - 一旦海外 GCP VM 创建完成，VM 自身拉取 GitHub 仓库与 Docker 镜像无需额外代理。

### 2. 手机端补充资源（仅在手机也要使用时准备）

- [ ] **iOS / iPadOS：非中国大陆地区 Apple ID（必选）**
  - 中国大陆区 App Store 已下架主流代理/VPN 客户端，必须切换美区、港区或日区等外区 Apple ID 下载。
  - 推荐客户端（任选其一）：
    - **sing-box**（官方免费，需外区 Apple ID）
    - **Shadowrocket（小火箭）**（一次性付费约 $2.99，支持直接扫描/粘贴 `vless://` 链接或导入 Clash 订阅，最省心）
    - **Stash**（一次性付费，原生兼容 Clash YAML 配置文件）
- [ ] **Android：官方开源客户端（免费）**
  - 推荐 **FlClash**、**Clash Meta for Android**、**sing-box** 或 **v2rayNG**。
  - 若手机没有 Google Play 商店，直接从各自项目的官方 GitHub Releases 下载 APK 安装。

### 3. 可选资源（按你想要的订阅导入方式选择）

| 订阅/导入方式 | 是否需要额外资源 | 额外费用 | 适用人群 |
|---|---|---|---|
| **方式 1：本地文件直导**（默认） | **不需要**（直接拉取 `clash-verge.yaml` 拖入 Clash Verge） | $0 | 个人单节点长期自用，最简单、零额外维护 |
| **方式 2：免域名 HTTPS 订阅** | **1 个 Cloudflare 免费账号**（部署 `deploy/gcp-proxy/cf-worker/worker.js`） | $0（免费额度 10 万次请求/天） | 不想买域名，但希望有 `https://...` 订阅链接随时同步多设备 |
| **方式 3：独立域名原生 HTTPS 订阅** | **1 个独立域名**（如 Cloudflare Registrar / Porkbun / Namecheap 购买）+ 可选证书通知邮箱 | 约 $2–$12 / 年 | 希望像机场一样直接用 `https://你的域名:8443/<随机Token>/clash.yaml` 一键订阅更新 |

- [ ] （仅方式 2）注册 [Cloudflare 免费账号](https://dash.cloudflare.com/) 并启用 Workers 子域（`*.workers.dev`）。
- [ ] （仅方式 3）准备一个独立域名，并在域名 DNS 面板添加指向 GCP VM 公网 IPv4 的 **A 记录**（若托管在 Cloudflare，该子域请**关闭橙色云朵代理 / 设为 DNS Only**，以便 Caddy 直接完成 Let's Encrypt 证书验证）。

---

## 二、Google Cloud 侧资源规格与费用避坑清单

以下不是额外购买的外部资源，但在创建 Google Cloud 资源时若选错会导致**账单暴涨或无法使用**，请逐项核对：

### 1. 必须选对产品形态
- **必须使用**：**Compute Engine（GCE）Linux 虚拟机**（推荐 Ubuntu 24.04 LTS 或 Debian 12）。
- **不能使用**：Cloud Run、App Engine、Cloud Functions 等无服务器产品（无法稳定承载标准长连接自定义代理或原项目的 WireGuard 内核模块）。

### 2. 网络层级（最关键的账单陷阱）

| 网络层级 | 免费出站额度 | 超额单价参考 | 路由特点 | 建议 |
|---|---|---|---|---|
| **Standard Tier（标准层级）** | 每区域每月 **200 GiB** 免费出站 | 美区约 $0.085 / GiB（以控制台最新报价为准） | 经由公网 ISP 路由，晚高峰延迟/丢包可能高于骨干网 | **个人自用强烈推荐优先选择**，避免发往中国大陆的高额流量费 |
| **Premium Tier（高级层级，GCP 默认）** | 每月仅 **1 GiB** 免费且**不含中国大陆与澳大利亚** | 发往中国大陆约 **$0.23 / GiB** | 走 Google 全球骨干网，延迟更稳但极贵 | 仅建议在 $300 试用金期间测试，或明确接受高流量单价时使用 |

> 配合本项目生成的 `clash-verge.yaml` 国内外分流规则（国内网站直连、国外网站走代理），个人日常办公/浏览每月出站流量通常远低于 200 GiB。

### 3. 虚拟机规格、区域与磁盘费用

| 配置项 | Always Free（永久免费额度）条件 | 超出条件 / 亚洲机房说明 |
|---|---|---|
| **机型** | 1 台非抢占式 `e2-micro`（按月总小时数计，支持 24×7 运行） | 跑 `sing-box`（内存占用 < 50 MB）完全够用 |
| **区域** | **仅限美国 3 个区**：`us-west1`（俄勒冈）、`us-central1`（爱荷华）、`us-east1`（南卡罗来纳） | 亚洲区（台湾 `asia-east1`、东京 `asia-northeast1`、香港 `asia-east2`、新加坡 `asia-southeast1`）延迟更低，但**不在永久免费额度内**，会产生 VM 费用（新人 $300 试用金可抵扣） |
| **系统盘** | **最大 30 GB 标准持久盘（Standard Persistent Disk / HDD）** | 创建 VM 时 GCP 默认可能勾选 Balanced Persistent Disk（平衡盘），**必须手动改为 Standard Persistent Disk** 才符合免费额度 |
| **公网 IPv4** | **不包含在永久免费额度内** | 挂载中的公网 IPv4 约 **$0.005/小时（约 $3.65/月）**；**未挂载的闲置预留静态 IP** 约 **$0.010/小时（约 $7.3/月）**，删除 VM 时务必同步释放静态 IP |

> 结论：即便全部选在美国永久免费区 + Standard Tier（月流量 < 200 GiB）+ 30 GB 标准盘，**到期后每月仍会有约 $3.65 的公网 IPv4 固定费用**（具体以你的 GCP 账单控制台实时报价为准）。

---

## 三、数据安全与备份清单

- [ ] **离线备份关键文件**：部署完成后，将服务器上的 `deploy/gcp-proxy/.env` 和 `deploy/gcp-proxy/runtime/secrets.env` 备份到你自己的加密密码管理器或本地离线目录。
  - 这两个文件已被 `.gitignore` 和 `.dockerignore` 屏蔽，**切勿提交到公开 Git 仓库**，也不要把包含密钥的 `clash-verge.yaml` 或订阅链接发给他人或上传到第三方在线订阅转换网站。
- [ ] **合规与服务条款提醒**：自建个人代理请自行了解并遵守所在地区的法律法规以及 Google Cloud 服务条款（Terms of Service），仅用于合法合规的个人学习与自用网络需求。

---

## 四、下一步

完成上述必选资源准备后，按 [GCP 部署与 Clash Verge 导入手册](gcp-clash-deploy.md) 一步步创建 VM 并完成部署。
