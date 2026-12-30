# Google Cloud 部署与 Clash Verge 导入手册

本手册指导你在 **Google Cloud Compute Engine（GCE）Linux 虚拟机** 上部署本项目的 `sing-box`（`VLESS + REALITY + xtls-rprx-vision`）代理服务，并导出可直接导入 **Clash Verge Rev** 的完整配置文件或 HTTPS 订阅链接。

> 开始前请先对照 [外部资源准备清单](gcp-resources.md) 确认账号、结算卡、预算告警与客户端已就绪。

---

## 一、架构与端口规划

| 服务 | 默认状态 | 监听端口 | 用途说明 |
|---|---|---|---|
| `sing-box`（VLESS + REALITY） | **默认启用** | `TCP 443` | 主代理入口（免域名直连，伪装标准 TLS 1.3，抗 UDP 限速最稳） |
| `sing-box`（Hysteria2） | **默认启用** | `UDP 443` | QUIC 抗丢包加速入口（免域名自签证书，专门改善晚高峰高丢包宽带速度） |
| `caddy`（`sub-https` profile） | **默认关闭**（填写 `SUB_DOMAIN` 后自动启用） | `TCP 80` + `TCP 8443` | `80` 用于 Let's Encrypt 自动签发证书；`8443` 用于提供 `https://<域名>:8443/<64位随机Token>/clash.yaml` 订阅接口，与 `443` 零冲突 |
| SSH | 管理入口 | IAP 隧道或限制个人 IP `/32` 的 `TCP 22` | 运维和拉取配置文件 |

---

## 二、在 Google Cloud 创建虚拟机与防火墙

### 1. 先设置预算告警（强烈建议）
在 GCP 控制台左上角导航菜单进入 **结算（Billing）**，先确认当前项目已关联结算账号并进入该结算账号页面，然后在左侧栏进入 **费用控制 -> 预算和上限**（或旧版界面 **费用管理 -> 预算和提醒**，直达链接：<https://console.cloud.google.com/billing/budgets>）。点击 **新建**，在第 1 步「定义」选择 **仅提醒（适用于所有服务）**（不要选“强制执行支出上限”，后者不支持 Compute Engine），范围保持所有项目与所有服务，设置月度金额（例如 $5 或 $10）并勾选邮件提醒即可。

### 2. 创建 GCE Linux 虚拟机（控制台操作）
进入 **Compute Engine -> VM 实例 -> 创建实例**：

1. **名称**：例如 `cvpn-gcp`
2. **区域（Region）**：
   - 追求低成本永久免费机型：选 `us-west1`（俄勒冈，离国内相对较近的美西区）或 `us-central1` / `us-east1`；
   - 追求低延迟（消耗 $300 试用金或按量付费）：可选 `asia-east1`（台湾）、`asia-northeast1`（东京）、`asia-east2`（香港）或 `asia-southeast1`（新加坡）。
3. **机器类型**：`E2 -> e2-micro`（2 共享 vCPU，1 GB 内存，跑 `sing-box` 绰绰有余）。
4. **启动磁盘**：点击“更改”：
   - 操作系统：**Ubuntu**，版本：**Ubuntu 24.04 LTS**（x86/64）；
   - 磁盘类型：**标准永久性磁盘（Standard persistent disk）**，大小 **30 GB**（免费区务必不要选平衡盘/SSD）。
5. **网络配置（重要！）**：展开 **高级选项 -> 网络 -> 网络接口**：
   - **网络标记（Network tags）**：输入 `cvpn-proxy`（供下方防火墙规则精确绑定）；
   - **外部 IPv4 地址**：选择 **预留静态外部 IP 地址**（建议命名 `cvpn-gcp-ip`），避免关机重启后 IP 变化；
   - **网络服务层级（Network Service Tier）**：务必改为 **标准（Standard）**（每区域每月 200 GiB 免费出站，避开 Premium 发往中国大陆的高额流量费）。
6. 点击 **创建**，记下分配到的**公网 IPv4 地址**（后文记作 `<GCP_IP>`）。

### 3. 配置 VPC 防火墙规则
进入 **VPC 网络 -> 防火墙 -> 创建防火墙规则**：

1. **主代理端口规则（必建）**：
   - 名称：`allow-cvpn-reality-443`
   - 流量方向：入站（Ingress）
   - 目标标记：`cvpn-proxy`
   - 来源 IPv4 范围：`0.0.0.0/0`
   - 协议和端口：勾选 TCP，填写 `443`（若你在 `.env` 修改了 `PROXY_PORT`，请同步改这里）

2. **可选域名 HTTPS 订阅规则（仅当你使用“独立域名原生 HTTPS 订阅”时创建）**：
   - 名称：`allow-cvpn-sub-https`
   - 目标标记：`cvpn-proxy`
   - 来源 IPv4 范围：`0.0.0.0/0`
   - 协议和端口：勾选 TCP，填写 `80,8443`（与 `.env` 的 `SUB_HTTP_PORT`、`SUB_HTTPS_PORT` 保持一致）

> **等效 `gcloud` 命令参考**（可在 GCP 网页右上角 **Cloud Shell** 中直接执行）：
> ```bash
> gcloud compute firewall-rules create allow-cvpn-reality-443 \
>   --direction=INGRESS --priority=1000 --network=default --action=ALLOW \
>   --rules=tcp:443 --source-ranges=0.0.0.0/0 --target-tags=cvpn-proxy
>
> # Hysteria2 抗丢包加速（UDP 443）规则：
> gcloud compute firewall-rules create allow-cvpn-hy2-443 \
>   --direction=INGRESS --priority=1000 --network=default --action=ALLOW \
>   --rules=udp:443 --source-ranges=0.0.0.0/0 --target-tags=cvpn-proxy
>
> # 仅启用独立域名 HTTPS 订阅时执行：
> gcloud compute firewall-rules create allow-cvpn-sub-https \
>   --direction=INGRESS --priority=1000 --network=default --action=ALLOW \
>   --rules=tcp:80,tcp:8443 --source-ranges=0.0.0.0/0 --target-tags=cvpn-proxy
> ```

---

## 三、在 GCP VM 上一键部署服务

在 GCP 控制台点击该 VM 的 **SSH** 按钮登录（或在本地用 `gcloud compute ssh` / `ssh` 登录）。

### 1. 安装 Docker Engine 与开启 BBR + Swap（推荐）
```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl git
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"

# 开启 Linux TCP BBR 拥塞控制与 QUIC/UDP 缓冲（同时显式保留 ip_forward=1，避免 sysctl --system 重置 Docker 转发）
sudo tee /etc/sysctl.d/99-cvpn-bbr.conf >/dev/null <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.ip_forward = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
EOF
sudo sysctl --system

# 为 1 GB 内存的 e2-micro 添加 1 GB Swap（防止系统自动更新导致内存吃满假死）
if [[ ! -f /swapfile ]]; then
  sudo fallocate -l 1G /swapfile
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi
```
执行完毕后，**退出并重新登录 SSH** 使 `docker` 用户组权限生效（或后续命令前加 `sudo`）。可用 `docker compose version` 确认安装成功。

### 2. 拉取本项目并初始化配置
```bash
git clone https://github.com/yuweiran/cvpn.git
cd cvpn
bash scripts/gcp-proxy.sh init
```

编辑生成的 `deploy/gcp-proxy/.env`（可用 `nano deploy/gcp-proxy/.env`）：
```env
# 必填：替换为你的 GCP VM 公网 IPv4（或指向该 VM 的域名）
SERVER_HOST=1.2.3.4

# 保持默认即可；如 443 被占用可改其他端口并同步修改防火墙
PROXY_PORT=443
REALITY_SNI=www.microsoft.com
NODE_NAME=GCP-REALITY

# --- 仅启用独立域名原生 HTTPS 订阅时填写下方两项，免域名模式留空即可 ---
# SUB_DOMAIN=sub.example.com
# SUB_EMAIL=you@example.com
```

### 3. 拉取镜像、生成密钥并启动
```bash
bash scripts/gcp-proxy.sh pull
bash scripts/gcp-proxy.sh gen-keys
bash scripts/gcp-proxy.sh up
bash scripts/gcp-proxy.sh status
```

看到 `sing-box` 状态为 `Up`（若设置了 `SUB_DOMAIN`，`caddy` 也为 `Up`）即部署成功！运行以下命令查看导入指引：
```bash
bash scripts/gcp-proxy.sh export-info
```

---

## 四、导入到 Clash Verge（3 种方式任选）

### 方式 1：免域名直接导入配置文件（最简单，推荐起步）

1. 在你本地的 **Windows PowerShell** 中（本项目根目录），用辅助脚本把 VM 上生成的 `clash-verge.yaml` 拉回本机：
   - 如果使用标准 SSH（已配置 SSH 密钥）：
     ```powershell
     .\scripts\gcp-proxy.ps1 fetch -SshTarget <VM用户名>@<GCP_IP> -IdentityFile "C:\path\to\key"
     ```
   - 如果安装了 `gcloud` CLI（支持 IAP 隧道，无需暴露公网 SSH）：
     ```powershell
     .\scripts\gcp-proxy.ps1 fetch -Instance cvpn-gcp -Zone us-west1-b -TunnelThroughIap
     ```
   - 如果都没配，也可以在 GCP 网页版 SSH 窗口右上角点 **下载文件**，路径填：
     `~/cvpn/deploy/gcp-proxy/runtime/sub/clash-verge.yaml`

2. 拉取后的文件默认保存在本机 `deploy\gcp-proxy\runtime\downloads\clash-verge.yaml`（已被 Git 忽略，不会误提交）。
3. 打开 **Clash Verge Rev -> 订阅（Profiles）**：
   - 将 `clash-verge.yaml` 直接**拖拽进窗口**（或点“新建 -> 类型选 Local -> 选择该文件”）；
   - 点击选中该配置使其生效；
   - 在左侧 **设置（Settings）** 开启 **系统代理（System Proxy）**（如需全局接管终端/桌面应用，也可开启 **TUN 模式**）。

---

### 方式 2：免域名获取 `https://...` 订阅链接（Cloudflare Workers 免费托管）

如果你不想买域名，又希望像机场一样用 `https://...` 链接一键导入到多台电脑/手机：

1. 在 GCP VM 上运行：
   ```bash
   bash scripts/gcp-proxy.sh export-info --show-secrets
   ```
   复制输出中的 `[Cloudflare Worker SUB_TOKEN]` 值，并获取 `deploy/gcp-proxy/runtime/sub/clash-verge.yaml` 的完整文本内容。
2. 登录 [Cloudflare Dashboard](https://dash.cloudflare.com/) -> **Workers & Pages -> Create -> Create Worker**，命名例如 `cvpn-sub` 并先部署默认模板。
3. 点击 **Edit code**，将本仓库中 [deploy/gcp-proxy/cf-worker/worker.js](../deploy/gcp-proxy/cf-worker/worker.js) 的完整代码粘贴进去并点击 **Deploy**。
4. 进入该 Worker 的 **Settings -> Variables and Secrets**，新增 2 个 **Secret（密文变量）**：
   - `SUB_TOKEN`：粘贴第 1 步复制的 64 位随机 Token；
   - `CLASH_YAML`：粘贴 `clash-verge.yaml` 的完整内容。
5. 保存部署后，你的专属 HTTPS 订阅链接就是：
   ```text
   https://<你的worker名>.<你的子域>.workers.dev/<SUB_TOKEN>/clash.yaml
   ```
6. 在 **Clash Verge Rev -> 订阅** 顶部输入框粘贴该 URL，点击 **导入（Import）** 即可。

> 若后续轮换了密钥或修改了 VM IP，只需更新 Worker 里的 `CLASH_YAML` 变量，再在 Clash Verge 点击“更新订阅”即可同步所有设备。

---

### 方式 3：独立域名原生 HTTPS 订阅（Caddy 自动证书）

如果你拥有自己的独立域名（例如 `sub.example.com`）：

1. 在域名 DNS 管理后台添加一条 **A 记录**：`sub.example.com -> <GCP_IP>`（若使用 Cloudflare DNS，务必关闭橙色云朵，保持 **DNS Only / 仅 DNS**）。
2. 在 GCP 防火墙放行 `TCP 80` 和 `TCP 8443`（见第二节第 3 步）。
3. 编辑 GCP VM 上的 `deploy/gcp-proxy/.env`，填写：
   ```env
   SUB_DOMAIN=sub.example.com
   SUB_EMAIL=you@example.com
   ```
4. 重新渲染并拉起 Caddy 服务：
   ```bash
   bash scripts/gcp-proxy.sh pull
   bash scripts/gcp-proxy.sh up
   bash scripts/gcp-proxy.sh export-info --show-secrets
   ```
5. 复制输出的 `https://sub.example.com:8443/<SUB_TOKEN>/clash.yaml`，直接粘贴到 **Clash Verge Rev -> 订阅** 导入即可。首次访问前可先执行 `bash scripts/gcp-proxy.sh logs` 确认 Caddy 已成功签发证书。

---

### 手机端导入（可选）

- **导入 Clash 订阅**：使用方式 2 或方式 3 生成的 `https://...` 订阅链接，可直接导入 **Shadowrocket / Stash / FlClash / Clash Meta for Android**。
- **单节点快速导入**：在 VM 上执行 `bash scripts/gcp-proxy.sh export-info --show-secrets`，复制 `vless://...` 链接（若 VM 安装了 `sudo apt-get install -y qrencode`，还会直接在终端打印二维码）给 Shadowrocket / v2rayNG / sing-box 扫描导入。

---

## 五、验收测试清单

导入配置并开启 Clash Verge 系统代理（规则模式 / `Rule`）后，按顺序检查：

1. **节点延迟测试**：在 Clash Verge 的 **代理（Proxies）** 页面点击测速，确认 `GCP-REALITY` 有正常延迟数值。
2. **国外出口验证**：访问 <https://www.google.com> 或 <https://ipinfo.io/json>，确认能正常打开且显示 IP 为你的 `<GCP_IP>`。
3. **国内直连分流验证**（省流关键）：访问国内测速/IP 查询站点（如 <https://myip.ipip.net>），确认显示的仍是你的**本地宽带/运营商 IP**，说明国内流量没有绕行 GCP。
4. **公网探测隔离验证**：
   - 未启用 `SUB_DOMAIN` 时，用浏览器直接访问 `https://<GCP_IP>` 会看到伪装目标站（如 Microsoft）的证书或超时回落，不会暴露代理后台；
   - 启用 `SUB_DOMAIN` 后，直接访问 `https://<SUB_DOMAIN>:8443/`（不带随机 Token）应返回 `404`。

---

## 六、常用运维命令与排障

### 常用命令一览

| 操作 | GCP Linux VM 命令 |
|---|---|
| 初始化 `.env` | `bash scripts/gcp-proxy.sh init` |
| 拉取最新镜像 | `bash scripts/gcp-proxy.sh pull` |
| 生成密钥（已有不覆盖） | `bash scripts/gcp-proxy.sh gen-keys` |
| 轮换全部密钥（客户端需重新导入） | `bash scripts/gcp-proxy.sh gen-keys --force && bash scripts/gcp-proxy.sh up` |
| 仅重新渲染配置 | `bash scripts/gcp-proxy.sh render` |
| 校验 `.env` / Compose / `sing-box` 配置 | `bash scripts/gcp-proxy.sh check` |
| 启动或应用配置改动 | `bash scripts/gcp-proxy.sh up` |
| 停止服务（保留密钥与证书） | `bash scripts/gcp-proxy.sh down` |
| 查看运行状态 | `bash scripts/gcp-proxy.sh status` |
| 查看实时日志 | `bash scripts/gcp-proxy.sh logs` |
| 查看导入命令（隐藏密钥） | `bash scripts/gcp-proxy.sh export-info` |
| 查看完整订阅 URL 与 VLESS 链接 | `bash scripts/gcp-proxy.sh export-info --show-secrets` |

### 常见排障

1. **Clash Verge 测速全部超时（Timeout）**
   - 检查 GCP VPC 防火墙规则是否已放行 `TCP 443` 且**目标标记 `cvpn-proxy` 已绑定到该 VM**；
   - 在 VM 上执行 `bash scripts/gcp-proxy.sh status` 和 `bash scripts/gcp-proxy.sh logs` 查看容器是否报错；
   - 在 VM 上测试伪装目标站是否支持 TLS 1.3：
     ```bash
     curl -I --tlsv1.3 https://www.microsoft.com
     ```
     如果延迟高或不通，在 `.env` 把 `REALITY_SNI` 换成 `www.apple.com` 或 `dl.google.com` 后重新运行 `bash scripts/gcp-proxy.sh up` 并重新导入配置。
2. **首次导入后国外网站打不开或提示 GeoSite/GeoIP 缺失**
   - Clash Verge Rev 默认内置 `geoip.dat` 与 `geosite.dat`，如仍报缺失，可在 Clash Verge 的 **设置 -> 更新 GeoData** 手动触发一次更新，或先将模式临时切为 **全局（Global）** 触发 GeoData 下载后再切回 **规则（Rule）**。
3. **固定 `sing-box` 镜像版本（推荐稳定运行后执行）**
   - 查看当前拉取的版本号：
     ```bash
     docker run --rm ghcr.io/sagernet/sing-box:latest version
     ```
   - 将 `deploy/gcp-proxy/.env` 中的 `SING_BOX_IMAGE` 锁定为对应稳定标签（如 `ghcr.io/sagernet/sing-box:v1.14.8`），避免后续拉取意外引入不兼容变更。
4. **停用不再使用时的防扣费提醒**
   - 仅仅在 GCP 控制台“停止（Stop）”虚拟机，**硬盘存储与已预留的静态公网 IPv4 仍会继续计费**（闲置静态 IP 费用甚至高于挂载中）。彻底停用时，请同时删除 VM 并在 **VPC 网络 -> IP 地址** 中释放不再使用的静态外部 IP。

---

## 七、多节点双协议集群一键部署（4 个美国节点 × REALITY + Hysteria2）

如果你想在 Google Cloud 上同时运行多台美国区域节点（**洛杉矶 + 俄勒冈 + 拉斯维加斯 + 美东**），每台同时开启 **VLESS+REALITY（TCP 443）+ Hysteria2（UDP 443）** 双协议，并自动合并成**同一份 8 节点 `clash-verge.yaml`**（含 `自动选择`、`Hy2 晚高峰加速`、`REALITY 稳定`、`美国节点`、`AI 专用` 策略组），无需手动一台台创建虚拟机，直接在 **GCP Cloud Shell** 中使用 `scripts/gcp-fleet.sh` 即可。

### 1. 在 Cloud Shell 初始化 4 美国节点清单
```bash
if [ ! -d ~/cvpn/.git ]; then
  git clone https://github.com/yuweiran/cvpn.git ~/cvpn
else
  git -C ~/cvpn pull --ff-only
fi
cd ~/cvpn
bash scripts/gcp-fleet.sh init --force
```

默认模板 `deploy/gcp-proxy/fleet.example.conf` 预置 4 台美国节点（复制为本地不提交的 `deploy/gcp-proxy/fleet.conf`）：
- `cvpn-us-la`（`us-west2-a` / `US-洛杉矶`）
- `cvpn-us-or`（`us-west1-b` / `US-俄勒冈`，永久免费区）
- `cvpn-us-lv`（`us-west4-a` / `US-拉斯维加斯`）
- `cvpn-us-east`（`us-east1-b` / `US-美东`，永久免费区）

### 2. 一键建机、部署双协议并合并导出 Clash Verge 配置
```bash
# 1) 自动确保 TCP/UDP 443 防火墙存在，仅创建尚未存在的 VM + STANDARD 静态 IP + 30GB 标准盘
bash scripts/gcp-fleet.sh provision

# 2) 自动逐台安装 Docker、开启 BBR + ip_forward=1 + QUIC 缓冲 + 1G Swap、部署 REALITY+Hysteria2
bash scripts/gcp-fleet.sh deploy

# 3) 自动拉取全部节点信息并合并生成一份 8 节点双协议 ~/clash-verge.yaml
bash scripts/gcp-fleet.sh build-sub
```

运行完 `build-sub` 后，点击 Cloud Shell 右上角 **`⋮` -> 下载（Download）**，输入 **`clash-verge.yaml`** 下载到本机，拖进 Clash Verge 替换旧配置即可看到 4 个美国地区的 **REALITY** 与 **Hy2** 共 8 个节点：
- 家里 Wi-Fi 晚高峰慢时，在 `节点选择` 切到 **`Hy2 晚高峰加速`**；
- 遇到限速 UDP 的网络时，切到 **`REALITY 稳定`**；
- **`AI 专用`**（ChatGPT / Claude / Gemini）默认走 `REALITY 稳定`（全部为美国节点），也可按需切到 `Hy2 晚高峰加速` 或任意指定城市节点。

> - 如果某个可用区临时缺 `e2-micro` 库存，`provision` 会自动清理刚申请的闲置静态 IP 并提示你把 `deploy/gcp-proxy/fleet.conf` 中该行可用区尾字母（如 `-a` 改为 `-b`/`-c`）后重跑 `provision`，已建好的节点会自动跳过。
> - 如果未来买了其他商家的独立 VPS（例如美西双 ISP 住宅 IP），只需将其客户端信息按 `export-node` 格式放入 `deploy/gcp-proxy/runtime/fleet/extra-nodes/<自定义名>.env`（加一行 `REGION_GROUP=US`），再运行 `bash scripts/gcp-fleet.sh build-sub --from-cache` 即可一起合并进同一份订阅！

### 3. 多节点日常巡检与安全删机（自动释放静态 IP）
```bash
# 查看全部节点状态、TCP/UDP 443 防火墙，并自动排查是否存在闲置未绑定的外部静态 IP
bash scripts/gcp-fleet.sh status

# 删除不再需要的节点（同步删除 VM 并自动释放对应外部静态 IP，防止闲置扣费）
# 若节点已不在 fleet.conf 中（例如清理旧东京节点），通过 --zone 指定区域即可：
bash scripts/gcp-fleet.sh teardown cvpn-gcp --zone asia-northeast1-b --yes
```
删机后若仍在 `fleet.conf` 中，移除对应行并重新执行 `bash scripts/gcp-fleet.sh build-sub` 即可刷新配置。
