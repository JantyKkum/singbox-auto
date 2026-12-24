# singbox-auto

面向 **VLESS Reality / AnyTLS Reality + Hysteria 2** 的轻量级 **SNI 自动优选、无侵入上游部署包装、大陆直连净池巡检与 HY2 真实证书增强**工具集。

零 Python 依赖，纯 POSIX `sh` / Bash + `curl` + `openssl` + `jq`，原生兼容 **Alpine Linux (BusyBox / OpenRC)**、**Debian / Ubuntu** 与 **RedHat / Rocky / Alma / CentOS (systemd)**，针对 64MB–128MB 内存的极简 LXC / NAT 小鸡深度优化。

---

## 核心设计理念与架构

本项目坚持三条工程原则：

1. **协议分治（Protocol Separation）**：
   - **VLESS Reality / AnyTLS Reality**：自动优选**非热门、大陆直连无阻断、低延迟、非大型 CDN 源站、支持 TLS 1.3 + `h2` + `X25519` / `X25519MLKEM768` 且证书剩余有效期 > 30 天**的区域基础设施域名，**绝不使用自己名下域名**。
   - **Hysteria 2 (QUIC/UDP)**：使用你名下**独立隔离域名**签发真实 Let's Encrypt ACME 证书（Cloudflare DNS-01）+ `masquerade` 回落伪装站点，彻底告别硬编码 `www.bing.com` 与 `insecure=1`；无域名 NAT 机提供带 `subjectAltName` 的 ECDSA 自签增强 + `pinSHA256` 证书钉扎。
2. **薄层无侵入包装（Thin Non-invasive Wrapper）**：
   - 不 Fork 魔改上游脚本。实时拉取上游 [`install-singbox-yyds.sh`](https://github.com/caigouzi121380/singbox-deploy)（或可选 `fscarmen/sing-box.sh`），完成锚点校验后精准替换默认 SNI，保留全部上游交互菜单、协议生成与 `sb` 管理面板。
   - 自动兜底修复上游已知边界（如仅选 AnyTLS 时 `.config_cache` 漏写 `REALITY_SNI`、`/usr/local/bin/sb` 硬编码 HY2 `www.bing.com&insecure=1`）。
3. **大陆直连净池闭环（Mainland Clean-Pool Loop）**：
   - 大陆 24/7 常驻机 / Linux NAS 定时以**纯直连模式**探测区域种子库，筛除 GFW 阻断 / RST / 证书异常域名，通过熔断保护后原子发布 `sni-pools.json`，VPS 部署时按 GeoIP 地区就近拉取并做本地 RTT / CDN / TLS 1.3 二次实测打分；断网或拉取失败时无缝回退至脚本内置精简兜底池。

```mermaid
flowchart TD
    A["区域种子库 pools/seed-pools.json + 黑名单 pools/blacklist.txt"] --> B["大陆 NAS / 常驻机 check-cn-sni.sh (强制直连探测 + 熔断保护)"]
    B --> C["原子发布 pools/sni-pools.json (Nginx / Caddy / GitHub)"]
    C --> D["海外 VPS deploy-sb-sni.sh (POSIX sh 自举 + GeoIP 分区 + 本地并发实测打分)"]
    E["内置兜底池 EMBEDDED_POOL (scripts/sync-embedded-pool.sh 同步)"] -. "远端拉取失败/离线回退" .-> D
    D --> F["精准替换上游安装脚本默认 SNI (yyds 7处锚点 / fscarmen TLS_SERVER_DEFAULT)"]
    F --> G["上游交互部署 sing-box + 自动修复 AnyTLS 缓存"]
    G --> H{"是否启用 Hysteria 2"}
    H -- "是" --> I["hooks/hy2-acme.sh (原生 ACME / acme.sh / 无域名 pinSHA256 + masquerade + 修补 sb)"]
    H -- "否" --> J["部署完成 (sb 查看客户端链接)"]
    I --> J
```

---

## 目录结构

```text
.
├── deploy-sb-sni.sh                 # 模块 1：VPS 单文件入口（POSIX sh 自举 + SNI 优选 + 上游包装）
├── check-cn-sni.sh                  # 模块 2：大陆直连 SNI 净池巡检与熔断发布脚本
├── hooks/
│   └── hy2-acme.sh                  # 模块 3：HY2 真实证书（native / acme.sh）+ masquerade + sb 修补 Hook
├── pools/
│   ├── seed-pools.json              # 精选区域非热门基础设施种子库（jp/sg/hk/uk/us/my/de/default）
│   ├── sni-pools.json               # v1 Schema 净池发布模板（可直接供 SNI_POOL_URL 消费）
│   └── blacklist.txt                # 泛滥公共 SNI、主流 CDN 及代理面板特征黑名单
├── scripts/
│   └── sync-embedded-pool.sh        # 将 seed-pools.json + blacklist.txt 同步写入 deploy-sb-sni.sh 内置兜底块
├── tests/
│   ├── test-unit.sh                 # 纯 Bash 7 大自动化单元测试套件（隔离临时目录，不污染宿主）
│   ├── test-docker.sh               # Debian 12 + Alpine 3.20 低配 64MB/64PID 容器验收脚本
│   ├── Dockerfile.alpine            # 极简 Alpine 3.20 测试镜像（含 PREINSTALL_DEPS=0 裸机自举模式）
│   ├── Dockerfile.debian            # Debian 12 测试镜像
│   └── fixtures/
│       └── mock-upstream.sh         # 上游 install-singbox-yyds.sh 隔离仿真夹具
└── README.md
```

---

## 快速开始（Linux VPS）

> **目标环境：Linux VPS（Bash / POSIX sh）**。以下命令中的 `<RAW_BASE_URL>` 请替换为你托管本仓库的 Raw 地址（例如 `https://raw.githubusercontent.com/<your-user>/singbox-auto/main`）。若已 `git clone` 到本机，直接运行当前目录的 `./deploy-sb-sni.sh` 即可。

### 1. Alpine 极简裸机（无 `bash` / `curl` / `jq` / `openssl`）

`deploy-sb-sni.sh` 文件头采用纯 POSIX `sh` 自举：检测到缺少 `bash` 或最小依赖时，自动调用 `apk` / `apt-get` / `dnf` / `yum` 补齐 `bash curl openssl jq ca-certificates`，然后通过 `exec bash` 无缝重入。

```sh
# 方式 A（推荐）：使用 Alpine 自带 BusyBox wget 落盘后由 sh 自举
wget -qO deploy-sb-sni.sh "<RAW_BASE_URL>/deploy-sb-sni.sh" && sh deploy-sb-sni.sh

# 方式 B：单行管道自举（需传入 DEPLOY_SCRIPT_URL 以便补齐 bash 后自动重载）
DEPLOY_SCRIPT_URL="<RAW_BASE_URL>/deploy-sb-sni.sh" wget -qO- "<RAW_BASE_URL>/deploy-sb-sni.sh" | sh
```

### 2. Debian / Ubuntu / RedHat 一键部署

```bash
# 方式 A：下载后执行（支持全部命令行参数）
curl -fsSL "<RAW_BASE_URL>/deploy-sb-sni.sh" -o deploy-sb-sni.sh && bash deploy-sb-sni.sh

# 方式 B：指定大陆净池 URL + GitHub 镜像加速
SNI_POOL_URL="https://pool.example.com/sni-pools.json" \
GH_PROXY="https://ghfast.top" \
bash deploy-sb-sni.sh

# 方式 C：部署完同时自动进入 HY2 真实证书后置 Hook
HY2_ACME=1 \
HY2_HOOK_URL="<RAW_BASE_URL>/hooks/hy2-acme.sh" \
bash deploy-sb-sni.sh
```

> 提示：上游 `yyds` 脚本已把全部 7 处 `addons.mozilla.org` 替换为实测 Top 1 域名。交互询问 Reality SNI 时**直接回车即采用 Top 1**，也可以手动键入终端表格中的 Top 2 / Top 3。

### 3. 纯优选模式（`--only-sni`）

只执行地区识别、候选加载、并发实测与评分排名，打印 Top N 表格后退出，**不下载上游脚本、不修改系统任何文件**：

```bash
bash deploy-sb-sni.sh --only-sni
# 或指定地区与严格排除 Cloudflare：
bash deploy-sb-sni.sh --only-sni --region jp --strict-no-cf --top 8
```

### 4. 预览模式（`--dry-run` / `DRY_RUN=1`）

完整执行实测优选 + 下载上游脚本 + 替换默认 SNI，输出 `diff -u` 精准变更预览和 `bash -n` 语法校验结果，**绝不执行安装、绝不修改系统**：

```bash
DRY_RUN=1 REGION=jp CANDIDATE_LIMIT=8 MAX_JOBS=4 bash deploy-sb-sni.sh
# 等价命令行参数写法：
bash deploy-sb-sni.sh --dry-run --region jp --limit 8 --max-jobs 4
```

### 5. 切换上游适配器（`fscarmen`）

```bash
UPSTREAM_ADAPTER=fscarmen bash deploy-sb-sni.sh
# 或：
bash deploy-sb-sni.sh --adapter fscarmen
```

> **协议分治提示**：`fscarmen/sing-box.sh` 默认将 `TLS_SERVER_DEFAULT` 同时用于 Reality SNI 与自签证书签发。如果同一台 VPS 需要严格区分 Reality 与 Hysteria 2 的域名/证书，推荐优先使用默认 `UPSTREAM_ADAPTER=yyds` 并配合 `hooks/hy2-acme.sh`，或在 `fscarmen` 中仅启用 Reality 协议。

---

## 环境变量速查表

### 模块 1：`deploy-sb-sni.sh`（VPS 优选与上游包装）

| 环境变量 | 对应 CLI 参数 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `UPSTREAM_ADAPTER` | `--adapter <val>` | `yyds` | 上游安装适配器：`yyds` \| `fscarmen` \| `none` |
| `ONLY_SNI` | `--only-sni` | `0` | 设为 `1` 仅输出 Top N 实测 SNI 表格，不调用上游安装 |
| `DRY_RUN` | `--dry-run` | `0` | 设为 `1` 完成优选与补丁替换并输出 `diff -u` / `bash -n`，不安装 |
| `REGION` | `--region <cc>` | 自动 GeoIP | 手动覆盖 ISO-2 地区代码（如 `jp`/`sg`/`hk`/`uk`/`us`/`my`/`de`） |
| `SNI_POOL_URL` | `--pool-url <url\|path>` | 空（内置池） | 大陆净池 JSON 的 HTTP(S) URL 或本地文件路径 |
| `SNI_FALLBACK_ONLY` | `--fallback-only` | `0` | 设为 `1` 跳过远端拉取，直接使用脚本内置精简兜底池 |
| `MAX_JOBS` | `--max-jobs <n>` | `5` | FIFO 令牌桶最大探测并发数（低配小鸡可调至 `2`~`3`） |
| `PROBE_TIMEOUT` | `--timeout <sec>` | `5` | 单域名握手与 HTTP 探测超时（秒） |
| `CANDIDATE_LIMIT` | `--limit <n>` | `20` | 本次实测的最大候选域名数量 |
| `TOP_N` | `--top <n>` | `5` | 终端打印的优选排行榜行数 |
| `STRICT_NO_CF` | `--strict-no-cf` | `0` | 设为 `1` 硬淘汰 Cloudflare IP/响应头站点（默认 `0` 仅降权） |
| `UPSTREAM_URL` | `--upstream-url <url\|path>` | 适配器默认 URL | 自定义上游脚本 URL 或本地文件路径 |
| `GH_PROXY` | `--gh-proxy <url>` | 空 | GitHub Raw 镜像加速前缀（如 `https://ghfast.top`） |
| `SCAN_SUBNET` | `--scan-subnet` | `0` | **高危开关（默认关）**：设为 `1` 才抽样探测同 `/24` 最多 15 个邻居 IP 证书 SAN |
| `HY2_ACME` | `--hy2-acme <val>` | `ask` | 检测到 `ENABLE_HY2=true` 时是否触发后置 Hook：`ask` \| `1` \| `0` |
| `HY2_HOOK_URL` | — | 空 | 单文件下载运行且本地无 `hooks/hy2-acme.sh` 时的远端拉取地址 |
| `DEPLOY_SCRIPT_URL` | — | 空 | 裸机 `wget ... \| sh` 管道自举重入时的脚本下载地址 |
| `NON_INTERACTIVE` | `--non-interactive` | `0` | 设为 `1` 禁用 `/dev/tty` 交互询问 |
| `SINGBOX_CONFIG` | — | `/etc/sing-box/config.json` | sing-box 配置路径（支持测试隔离覆盖） |
| `SINGBOX_PROTOCOLS` | — | `/etc/sing-box/.protocols` | 上游协议标记文件路径 |
| `SINGBOX_CACHE` | — | `/etc/sing-box/.config_cache` | 上游缓存文件路径（用于自动修补 AnyTLS `REALITY_SNI`） |
| `SB_SNI_LIB_ONLY` | — | `0` | 设为 `1` 仅加载函数库供 `source` 单元测试，不执行 `main` |

### 模块 2：`check-cn-sni.sh`（大陆直连净池巡检）

| 环境变量 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `SEED_FILE` | `./pools/seed-pools.json` | 输入的区域种子库 JSON 路径 |
| `BLACKLIST_FILE` | `./pools/blacklist.txt` | 黑名单规则文件（支持精确域名与 `*.domain.com` 通配） |
| `OUTPUT_FILE` | `./pools/sni-pools.json` | 原子输出的净池 JSON 路径 |
| `MAX_JOBS` | `8` | 并发探测任务数（FIFO 命名管道令牌桶） |
| `PROBE_TIMEOUT` | `5` | 单域名探测超时（秒） |
| `TTL_HOURS` | `72` | 输出净池有效时效（小时），VPS 侧超时会给出黄字告警 |
| `MIN_PASS_RATIO` | `0.20` | 熔断阈值：最低通过率（低于该值拒绝覆盖旧池） |
| `MIN_TOTAL_PASS` | `10` | 熔断阈值：最低总通过域名数（低于该值拒绝覆盖旧池） |
| `PROBE_SOURCE` | `cn-direct` | 写入 `probe_meta.source` 的探测源标识（如 `cn-ct-sh`） |
| `PUBLISH_MODE` | `none` | 发布方式：`none`（仅写 `OUTPUT_FILE`）\| `copy` \| `git` |
| `PUBLISH_DIR` | 空 | `PUBLISH_MODE=copy` 时的静态托管目标目录 |
| `EXCLUDE_CF` | `1` | 设为 `1` 在净池巡检阶段排除 Cloudflare 代理域名 |
| `DRY_RUN` | `0` | 设为 `1` 仅探测与打印摘要，不落盘不发布 |
| `SB_SNI_LIB_ONLY` | `0` | 设为 `1` 仅加载函数库供单元测试 `source` |

### 模块 3：`hooks/hy2-acme.sh`（HY2 真实证书与伪装 Hook）

| 环境变量 | 对应 CLI 参数 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `HY2_DOMAIN` | `--domain <fqdn>` | 空（交互询问） | HY2 专属独立域名（如 `hy2-jp1.example.com`），切勿与 Reality SNI 混用 |
| `HY2_CERT_ENGINE` | `--engine <val>` | `auto` | 证书引擎：`auto`（自动优先 `native`、不支持回退 `acme.sh`）\| `native` \| `acme.sh` |
| `CF_Token` | — | 空（交互隐藏输入） | Cloudflare API Token（仅需 `Zone:Read` + `DNS:Edit`） |
| `CF_Account_ID` | — | 空 | 可选：Cloudflare Account ID（`acme.sh` 多账号场景） |
| `CF_Zone_ID` | — | 空 | 可选：Cloudflare Zone ID（`acme.sh` 精确锁定 Zone） |
| `HY2_EMAIL` | `--email <email>` | `acme@<HY2_DOMAIN>` | ACME 账号注册与到期提醒邮箱 |
| `HY2_MASQUERADE` | `--masquerade <url>` | 空（交互可选） | HY2 主动探测回落伪装目标（如 `https://www.wikipedia.org`） |
| `HY2_SELF_SIGN_ENHANCE` | `--self-sign` | `0` | 设为 `1` 启用无域名 NAT 机增强模式：签发带 SAN 的 ECDSA 证书并输出 `pinSHA256` |
| `HY2_SELF_SIGN_SNI` | `--self-sign-sni <fqdn>` | `www.bing.com` | 自签增强模式的 SAN 域名（如填写 `HY2_DOMAIN` 也会自动复用） |
| `DRY_RUN` | `--dry-run` | `0` | 设为 `1` 输出脱敏后的 `config.json` `diff -u` 预览，不修改系统 |
| `NON_INTERACTIVE` | `--non-interactive` | `0` | 设为 `1` 禁用 `/dev/tty` 询问，缺必填项直接报错退出 |
| `SKIP_SERVICE_RESTART` | — | `0` | 设为 `1` 跳过 `rc-service` / `systemctl` 重启（测试隔离用） |
| `SINGBOX_CONFIG` | — | `/etc/sing-box/config.json` | sing-box 配置文件路径 |
| `SINGBOX_PROTOCOLS` | — | `/etc/sing-box/.protocols` | 协议标记文件路径（用于检测 HY2 及 TUIC 共用证书提示） |
| `SINGBOX_CACHE` | — | `/etc/sing-box/.config_cache` | 缓存文件路径（写入 `HY2_SNI` / `HY2_INSECURE` / `HY2_CONNECT_HOST` / `HY2_PIN_SHA256`） |
| `SINGBOX_SB_BIN` | — | `/usr/local/bin/sb` | 管理面板脚本路径（自动幂等修补 HY2 URI 生成逻辑） |
| `SINGBOX_CERT_DIR` | — | `/etc/sing-box/certs` | `acme.sh` 与自签增强模式的证书安装目录 |
| `SINGBOX_ACME_DATA_DIR` | — | `/var/lib/sing-box/acme` | `native` 原生 ACME 模式的证书缓存目录（`chmod 700`） |
| `SINGBOX_BIN` | — | `sing-box` | sing-box 可执行文件名或路径 |
| `SB_SNI_LIB_ONLY` | — | `0` | 设为 `1` 仅加载函数库供单元测试 `source` |

### 辅助工具：`scripts/sync-embedded-pool.sh`

维护种子库或黑名单后，用于把精简兜底池重新同步进 `deploy-sb-sni.sh` 的 `# === EMBEDDED_POOL_BEGIN ===` 与 `# === EMBEDDED_POOL_END ===` 标记块：

```bash
# 检查内置兜底池是否与 pools/seed-pools.json 及 pools/blacklist.txt 同步（CI/测试用）
bash scripts/sync-embedded-pool.sh --check

# 重新同步写入 deploy-sb-sni.sh（每地区默认取前 9 个稳定种子，可用 --limit 调整）
bash scripts/sync-embedded-pool.sh
```

---

## 大陆 NAS / 常驻机 24/7 净池巡检部署指南

> **目标环境：中国大陆 24/7 常驻 Linux 主机 / 软路由 / 群晖 / Unraid / 飞牛 / 树莓派（Bash）**。

### 1. 准备工作与手动试跑

```bash
# 安装最小依赖（Debian/Ubuntu）
sudo apt-get update && sudo apt-get install -y bash curl openssl jq ca-certificates
# Alpine Linux:
# apk add --no-cache bash curl openssl jq ca-certificates

# 部署到固定目录（例如 /opt/singbox-auto）
cd /opt/singbox-auto

# 先用 DRY_RUN=1 验证直连探测结果（不改写文件）
DRY_RUN=1 PROBE_SOURCE="cn-home-telecom" bash ./check-cn-sni.sh

# 正式运行一次，生成 pools/sni-pools.json
PROBE_SOURCE="cn-home-telecom" bash ./check-cn-sni.sh
```

### 2. 关键实战：旁路由 / 透明代理环境的直连绕过配置

> **重要警告**：`check-cn-sni.sh` 启动时会自动清除 `http_proxy`/`https_proxy`/`ALL_PROXY` 并强制传参 `curl --noproxy '*'`，但这只能绕过**环境变量代理**，**无法绕过旁路由的 TPROXY / REDIRECT / TUN 透明代理**！如果巡检流量误走了海外节点，大陆已阻断的域名也会被测成“可用”，导致净池严重污染。

按实际家庭网络拓扑，推荐以下 4 种绕过方案（按可靠性从高到低排序）：

#### 方案 A（最推荐）：为巡检机指定主路由直连网关

- 如果巡检跑在独立容器 / 虚拟机 / 树莓派上，将其网络网关和 DNS 直接指向**主路由（运营商光猫/拨号路由）**，不指向旁路由 IP。

#### 方案 B：OpenWrt（PassWall / OpenClash / HomeProxy）按源 IP 免代理

- 给巡检 NAS 分配静态 DHCP 内网 IP（例如 `192.168.1.50`）：
  - **PassWall**：`访问控制` -> 添加规则 -> 源地址 `192.168.1.50` -> TCP/UDP 代理模式选**不代理**。
  - **OpenClash**：`覆写设置` -> `访问控制` -> `不走代理的局域网设备 IP` 填入 `192.168.1.50`。

#### 方案 C：Mihomo / Clash Meta 配置 `SRC-IP-CIDR` 直连规则

在 Mihomo / Clash 配置文件 `rules:` **最顶部**加入巡检主机的源 IP 直连规则（确保位于所有 `MATCH`、`GEOIP`、`DOMAIN` 规则之前）：

```yaml
rules:
  # 放行大陆 SNI 巡检主机全部流量直连（替换为巡检机实际内网 IP）
  - SRC-IP-CIDR,192.168.1.50/32,DIRECT
```

#### 方案 D：巡检与透明代理运行在同一台 Linux 主机（按专用 UID 绕过）

如果无法拆分 IP，可新建无特权用户 `sni-probe`，在透明代理链放行该 UID：

```bash
# 1. 创建专用巡检用户并赋权
sudo useradd -r -s /usr/sbin/nologin sni-probe
sudo chown -R sni-probe:sni-probe /opt/singbox-auto/pools

# 2. 在透明代理 iptables OUTPUT 链最前面放行该 UID（示例，链名按实际 Mihomo/PassWall 链调整）
PROBE_UID=$(id -u sni-probe)
sudo iptables -t mangle -I OUTPUT -m owner --uid-owner "$PROBE_UID" -j RETURN
# 若使用 nat REDIRECT 链：
# sudo iptables -t nat -I OUTPUT -m owner --uid-owner "$PROBE_UID" -j RETURN
```

> **如何自检确认真正走了大陆直连？** 运行前先执行 `curl --noproxy '*' -fsSL --max-time 5 https://myip.ipip.net` 或 `curl --noproxy '*' -fsSL --max-time 5 https://ipinfo.io/country`——如果返回的不是 `CN` 或不是你家宽公网出口 IP，说明仍被旁路由劫持！

### 3. 定时巡检配置（`cron` 与 `systemd timer`）

建议每 **12 小时**巡检一次（默认 `TTL_HOURS=72` 留足 6 次容错窗口）。

#### 方式一：`cron`（Debian / Ubuntu / NAS / Alpine）

```cron
# 编辑 crontab: crontab -e
# 每天 04:15 与 16:15 巡检并复制到静态发布目录
15 4,16 * * * cd /opt/singbox-auto && PROBE_SOURCE=cn-nas PUBLISH_MODE=copy PUBLISH_DIR=/var/www/sni-pool /usr/bin/env bash ./check-cn-sni.sh >> /var/log/check-cn-sni.log 2>&1
```

> Alpine Linux 务必确认 `crond` 已启用开机自启：`rc-update add crond default && rc-service crond start`。

#### 方式二：`systemd service` + `systemd timer`（推荐用于 Debian / Ubuntu / RedHat）

创建 `/etc/systemd/system/check-cn-sni.service`：

```ini
[Unit]
Description=Mainland China Direct SNI Clean-Pool Probe
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=sni-probe
WorkingDirectory=/opt/singbox-auto
Environment="PROBE_SOURCE=cn-nas-direct"
Environment="MAX_JOBS=8"
Environment="PROBE_TIMEOUT=5"
Environment="TTL_HOURS=72"
Environment="MIN_PASS_RATIO=0.20"
Environment="MIN_TOTAL_PASS=10"
Environment="PUBLISH_MODE=copy"
Environment="PUBLISH_DIR=/var/www/sni-pool"
ExecStart=/usr/bin/env bash /opt/singbox-auto/check-cn-sni.sh
```

创建 `/etc/systemd/system/check-cn-sni.timer`：

```ini
[Unit]
Description=Run Mainland SNI Clean-Pool Probe Twice Daily

[Timer]
OnCalendar=*-*-* 04,16:00:00
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
```

启用定时器：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now check-cn-sni.timer
sudo systemctl list-timers check-cn-sni.timer
```

### 4. 静态发布托管与熔断保护

#### 发布方式 A：Nginx / Caddy 静态发布（推荐，配合 `PUBLISH_MODE=copy`）

Nginx 配置片段：

```nginx
location = /sni-pools.json {
    alias /var/www/sni-pool/sni-pools.json;
    default_type application/json;
    add_header Cache-Control "no-cache, max-age=300";
}
```

Caddyfile 配置片段：

```caddyfile
pool.example.com {
    root * /var/www/sni-pool
    file_server
    header /sni-pools.json Cache-Control "no-cache, max-age=300"
}
```

#### 发布方式 B：GitHub 仓库托管发布（配合 `PUBLISH_MODE=git`）

适合无公网 IPv4 的家庭 NAS。建议建立**独立的只放净池数据文件的仓库**，配置专用 SSH Deploy Key（或最小权限 Fine-grained PAT）：

```bash
cd /opt/singbox-auto-pool-repo
PROBE_SOURCE="cn-nas" \
PUBLISH_MODE="git" \
bash /opt/singbox-auto/check-cn-sni.sh
```

VPS 侧消费：

```bash
SNI_POOL_URL="https://raw.githubusercontent.com/<your-user>/<pool-repo>/main/pools/sni-pools.json" \
bash deploy-sb-sni.sh
```

#### 熔断保护与原子写入说明

- **双重熔断门槛**：当总通过域名数 `< MIN_TOTAL_PASS`（默认 `10`）或通过率 `passed / seed_total < MIN_PASS_RATIO`（默认 `0.20`）时，脚本立即判定为**本地断网 / DNS 劫持 / 出口异常**并触发熔断，返回非 0 退出码，**严禁覆盖现有的 `sni-pools.json`**。
- **原子替换**：只有所有校验通过且临时文件经 `jq empty` 验证为合法 JSON 后，才通过同目录 `mv -f` 原子替换目标文件，杜绝半截写入损坏线上净池。

---

## 模块 3：Hysteria 2 真实证书与 `masquerade` 增强指南

上游 `install-singbox-yyds.sh` 默认为 HY2 生成无 SAN 的 RSA 自签证书（`CN=www.bing.com`），并在 `/usr/local/bin/sb` 中硬编码了 `sni=www.bing.com&alpn=h3&insecure=1`。`hooks/hy2-acme.sh` 提供一键升级方案。

### 1. 创建最小权限 Cloudflare API Token

切勿使用全局 Global API Key，请按以下最小权限创建独立 Token：

1. 登录 Cloudflare Dashboard -> 右上角头像 -> **My Profile** -> **API Tokens** -> **Create Token**。
2. 选择底部 **Create Custom Token** -> **Get started**。
3. **Token name**：如 `singbox-hy2-acme-jp1`。
4. **Permissions**（仅需以下 2 项）：
   - `Zone` -> `Zone` -> `Read`
   - `Zone` -> `DNS` -> `Edit`
5. **Zone Resources**：选择 `Include` -> `Specific zone` -> 仅选中你用于 HY2 的那个根域名（例如 `example.com`）。
6. 点击 **Continue to summary** -> **Create Token**，妥善保存生成的 Token 作为 `CF_Token`。
7. **DNS 记录配置关键提醒**：在 Cloudflare DNS 中为你的 HY2 子域（如 `hy2-jp1.example.com`）添加 `A` / `AAAA` 记录指向 VPS 公网 IP，并将代理状态设为 **仅 DNS（关闭小黄云 / 灰云）**，否则 Cloudflare 代理会拦截非标准 UDP/QUIC 端口流量！

### 2. 双引擎选型对比：`native` 原生 ACME vs `acme.sh`

`HY2_CERT_ENGINE=auto`（默认）会自动运行 `detect_singbox_acme_support`：若检测到 `sing-box` 编译含 `with_acme` 且版本 `>= 1.11` 则优先选用 `native`，否则无缝切换至 `acme.sh`。

| 对比维度 | `native`（sing-box 原生 ACME） | `acme.sh`（通用文件证书模式） |
| :--- | :--- | :--- |
| **sing-box 编译要求** | 需包含 `with_acme` 标签且版本 `>= 1.11` | **无任何编译标签依赖**（全版本通用） |
| **1.11–1.13 与 1.14+ 兼容** | 自动区分：1.11–1.13 写内联 `tls.acme`；1.14+ 优先写规范 `certificate_providers` 并经 `sing-box check` 校验，不通过自动回退内联兼容格式 | 统一写入 `tls.certificate_path` + `tls.key_path`，完全不受 1.14+ ACME Schema 演进影响 |
| **CF_Token 隔离安全** | 写入 `config.json` 并强制 `chmod 600` 保护 | 隔离存于 `~/.acme.sh/account.conf`，`config.json` **不含任何 API 密钥** |
| **证书自动续期机制** | sing-box 进程内置自动续期（不依赖 cron） | 依赖系统 `cron` / `crond` 自动续期并执行 `--reloadcmd` 重启服务 |
| **与 TUIC 共用证书影响** | HY2 改用独立 ACME 状态，**不影响** TUIC 现有证书 | 覆盖 `$SINGBOX_CERT_DIR/{fullchain,privkey}.pem`（若同时启用 TUIC，Hook 会自动发出明确提示） |
| **推荐适用场景** | 官方完整二进制（Debian/Ubuntu/Alpine edge）追求零额外组件 | 精简编译版 sing-box、极简环境或要求 `config.json` 零敏感密钥 |

### 3. 运行方式示例（Linux VPS）

```bash
# 方式 A：交互式引导运行（已部署完 sing-box 后随时可单独执行）
bash hooks/hy2-acme.sh

# 方式 B：非交互一键配置（自动选引擎 + 启用 masquerade 伪装回落）
HY2_DOMAIN="hy2-jp1.example.com" \
HY2_EMAIL="ops@example.com" \
CF_Token="your_cloudflare_api_token" \
HY2_MASQUERADE="https://www.wikipedia.org" \
NON_INTERACTIVE=1 \
bash hooks/hy2-acme.sh

# 方式 C：强制使用 acme.sh 文件证书模式（不将 CF_Token 写入 config.json）
HY2_CERT_ENGINE="acme.sh" \
HY2_DOMAIN="hy2-jp1.example.com" \
CF_Token="your_cloudflare_api_token" \
HY2_MASQUERADE="https://www.wikipedia.org" \
NON_INTERACTIVE=1 \
bash hooks/hy2-acme.sh

# 方式 D：先用 DRY_RUN=1 预览脱敏后的 config.json 变更（不改文件、不签发）
HY2_DOMAIN="hy2-jp1.example.com" \
HY2_MASQUERADE="https://www.wikipedia.org" \
DRY_RUN=1 NON_INTERACTIVE=1 \
bash hooks/hy2-acme.sh
```

### 4. 无域名 NAT 机增强方案（`HY2_SELF_SIGN_ENHANCE=1` + `pinSHA256`）

没有独立域名、只有共享 IP 端口映射的 NAT 小鸡，可以启用自签增强模式，避免使用无 SAN 的老旧自签证书和裸奔 `insecure=1`：

```bash
HY2_SELF_SIGN_ENHANCE=1 \
HY2_SELF_SIGN_SNI="cdn-edge.example.net" \
HY2_MASQUERADE="https://www.wikipedia.org" \
NON_INTERACTIVE=1 \
bash hooks/hy2-acme.sh
```

脚本会自动：
1. 生成包含标准 `subjectAltName=DNS:<sni>` 的 **ECDSA P-256** 自签证书；
2. 计算证书 SHA-256 指纹（小写 Hex + 冒号格式）并写入 `/etc/sing-box/.config_cache` 的 `HY2_PIN_SHA256`；
3. 自动修补 `/usr/local/bin/sb`，使 `sb` 输出 `hy2://...@<IP>:<PORT>/?sni=<sni>&alpn=h3&pinSHA256=<hex>#hy2`（**不再携带 `insecure=1`**）。

### 5. 安全回滚与 `/usr/local/bin/sb` 幂等修补说明

- **自动备份与回滚**：修改 `config.json` 前自动备份为 `config.json.bak.<YYYYMMDDHHMMSS>`；随后执行 `sing-box check -c "$SINGBOX_CONFIG"`，**任何校验失败都会立即回滚原配置并报错退出**，绝不让服务挂掉。
- **幂等修补 `sb`**：`patch_sb_hy2_uri` 会将 `/usr/local/bin/sb` 中硬编码的 `sni=www.bing.com&alpn=h3&insecure=1` 升级为读取 `.config_cache` 中的 `HY2_SNI` / `HY2_CONNECT_HOST` / `HY2_INSECURE` / `HY2_PIN_SHA256`。未开启真实证书时输出与上游完全一致；开启后运行 `sb` 选择 `1) 查看协议链接` 即可直接拿到无 `insecure=1` 的真实链接。

---

## 跨平台与低配 LXC NAT 常见故障排查

| 现象 / 场景 | 根因说明 | 解决方法 |
| :--- | :--- | :--- |
| **纯 IPv6 VPS 链接显示 `YOUR_SERVER_IP`** | 上游 `install-singbox-yyds.sh` 的 `get_public_ip` 正则仅校验 IPv4 地址 | `deploy-sb-sni.sh` 检测到纯 IPv6 时会提前提示；在上游交互提示输入连接 IP/DDNS 时手动填写**公网 IPv6（或 DDNS 域名）**作为 `CUSTOM_IP` |
| **仅启用 `5) AnyTLS Reality` 后 `sb` 链接显示旧 SNI** | 上游脚本仅在 `ENABLE_REALITY=true` 时才往 `.config_cache` 写 `REALITY_SNI` | 通过 `deploy-sb-sni.sh` 部署已内置 `fix_yyds_anytls_cache` 自动从 `config.json` 补写回 `.config_cache`（幂等不重复） |
| **Alpine 上 `acme.sh` 90 天后未自动续期** | 最小化 Alpine 容器/LXC 默认未启动 `crond` 守护进程 | Hook 会自动检测告警；执行 `rc-update add crond default && rc-service crond start` 并运行 `crontab -l` 确认存在 `acme.sh --cron` 任务 |
| **64MB–128MB LXC 小鸡优选时报错 `Cannot fork` / OOM** | 并发过高触发机房容器 `pids.max` 或内存上限 | 降低并发与候选上限：`MAX_JOBS=2 CANDIDATE_LIMIT=8 SNI_FALLBACK_ONLY=1 bash deploy-sb-sni.sh` |
| **裸 Alpine 执行 `wget -qO- <url> \| sh` 提示无法回卷 stdin** | POSIX `sh` 通过管道读脚本后安装 `bash`，无法重放已消耗的管道缓冲 | 改用落盘后执行 `wget -qO deploy-sb-sni.sh <url> && sh deploy-sb-sni.sh`，或在管道命令前传入 `DEPLOY_SCRIPT_URL=<url>` |
| **同时启用 HY2 与 TUIC 时证书路径提醒** | 上游脚本默认让 HY2 与 TUIC 共用 `/etc/sing-box/certs/{fullchain,privkey}.pem` | 优先使用 `HY2_CERT_ENGINE=native`（不影响 TUIC 证书）；若用 `acme.sh` 模式覆盖共用路径，需同步留意 TUIC 客户端证书/SNI 配置 |
| **开启 `--strict-no-cf` 后可用候选极少** | 目标地区少量种子经 Cloudflare 代理被硬淘汰 | 适当扩大 `--limit 30` 或使用经大陆净池预筛的 `SNI_POOL_URL`（已在巡检端提前排除 CF） |
| **`SCAN_SUBNET=1` 触发机房警告邮件** | 同 `/24` 端口扫描在 Hetzner/OVH/AWS 等严管机房易触发 Abuse 投诉 | 默认严格关闭（`SCAN_SUBNET=0`）；仅在明确允许探测的普通环境按需手动开启 |

---

## 自动化测试与验证

所有测试均在隔离临时目录运行，**不触碰宿主机 `/etc/sing-box`、不修改任何系统服务**。

### Linux / WSL Ubuntu 环境（Bash）

```bash
# 1. 运行全量 7 大单元测试套件（语法/LF、JSON Schema 与黑名单交叉检查、
#    deploy-sb-sni 纯函数、上游补丁与 AnyTLS 缓存修复、check-cn-sni 熔断回退、
#    hooks/hy2-acme 配置与 sb 修补、内置兜底池同步检查）
bash tests/test-unit.sh

# 2. 单独校验内置兜底池与种子库是否同步
bash scripts/sync-embedded-pool.sh --check

# 3. 容器化跨发行版 + 低配 LXC 限制验收（Debian 12 + Alpine 3.20，--memory=64m --pids-limit=64）
bash tests/test-docker.sh
# 仅跑容器内单元测试（离线快速模式）：
DOCKER_TEST_MODE=unit SKIP_NET_TESTS=1 bash tests/test-docker.sh

# 4. 端到端真实网络 DRY_RUN 演练（不安装不改系统）
DRY_RUN=1 REGION=jp CANDIDATE_LIMIT=6 MAX_JOBS=4 bash deploy-sb-sni.sh
```

### Windows 本机通过 WSL Ubuntu 运行测试（PowerShell 5.1）

> **目标环境：Windows 10/11 本机（Windows PowerShell 5.1）**。假设已安装 WSL Ubuntu，且仓库路径为 `d:\JianWorkspace\myProject\singbox-auto`（请按实际路径替换）：

```powershell
# 在 WSL Ubuntu 中运行全量单元测试
wsl -d Ubuntu -- bash -lc "cd /mnt/d/JianWorkspace/myProject/singbox-auto; bash tests/test-unit.sh"

# 在 WSL Ubuntu 中校验内置兜底池同步状态
wsl -d Ubuntu -- bash -lc "cd /mnt/d/JianWorkspace/myProject/singbox-auto; bash scripts/sync-embedded-pool.sh --check"

# 在 WSL Ubuntu 中运行 Docker 跨发行版低配容器测试（需已启动 Docker Desktop / WSL Docker）
wsl -d Ubuntu -- bash -lc "cd /mnt/d/JianWorkspace/myProject/singbox-auto; bash tests/test-docker.sh"
```
