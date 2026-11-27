# Prometheus + Grafana Ubuntu 26.04 QuickInstall

**Ubuntu 26.04 LTS (Resolute) 上一键部署 Prometheus + Grafana 监控栈**，原生 apt 包 + systemd 托管，无 Docker 依赖。

| 组件 | 来源 | 实测版本 |
|---|---|---|
| Prometheus | Ubuntu 26.04 官方归档 | 2.53.5 |
| node_exporter | Ubuntu 26.04 官方归档 | 1.10.2 |
| Grafana | Grafana 官方 apt 源（flat `stable`，与发行版代号无关） | 13.3.2 |
| Alertmanager（可选） | Ubuntu 26.04 官方归档 | 0.28.1 |

特点：

- 🖥️ **原生部署**：apt 包 + systemd，无容器层，排障直观；`systemctl status prometheus grafana-server` 就是全部
- 📦 **在线 / 离线双模式**：离线包内含完整依赖闭包（apt 空状态解析，不会漏包）
- 💾 **数据统一落 `/data`**：`/data/prometheus`、`/data/grafana`、`/data/alertmanager`，可指定独立数据盘
- 📊 **开箱可用**：自动 provision Prometheus 数据源 + 自带「Linux 基础监控」面板（CPU/内存/磁盘/网络/负载/IO）
- 🔔 **可选告警**：`--install-alertmanager` 一并部署 Alertmanager + 6 条基础告警规则（实例失联/CPU/内存/磁盘/负载），Grafana 数据源同步注入
- 🔐 **密码自动生成**：Grafana 管理员密码随机生成并存 `/root/.grafana-admin-password`（600）；重跑自动同步已有数据库
- ♻️ **可重入**：失败修复后直接重跑；已存在的 node_exporter 会复用而非抢占 9100
- 🤝 **与 Zabbix 可共存**：9090/3000/9100/9093 不与 Zabbix 的 80/10050/10051 冲突

---

## 快速开始

```bash
git clone https://github.com/<your-username>/prometheus-grafana-ubuntu26-quickinstall.git
cd prometheus-grafana-ubuntu26-quickinstall
sudo bash install-monitoring.sh
```

完成后脚本会打印访问地址与 Grafana 管理员密码（同时保存在 `/root/.grafana-admin-password`）：

```
Prometheus : http://<IP>:9090
Grafana    : http://<IP>:3000
node_exp   : http://<IP>:9100/metrics
```

登录 Grafana → **Dashboards → Linux → Linux 基础监控**，即可看到 6 个面板。

### 常用参数

```bash
# 数据落别的盘 + 改端口
sudo bash install-monitoring.sh --data-dir /opt/monitoring --grafana-port 3001

# 指定 Grafana 密码、保留 90 天
sudo bash install-monitoring.sh --grafana-admin-password 'S3cret!' --retention 90d

# 同时采集其它机器的 node_exporter
sudo bash install-monitoring.sh --extra-targets 10.0.0.11:9100,10.0.0.12:9100

# 机器上已有 9100 占用的旧 exporter，想换成包内的
sudo bash install-monitoring.sh --replace-node-exporter

# 顺带部署 Alertmanager + 基础告警规则
sudo bash install-monitoring.sh --install-alertmanager
```

<details>
<summary>全部参数</summary>

| 参数 | 默认值 | 说明 |
|---|---|---|
| `--data-dir <dir>` | `/data` | 数据根目录：`<dir>/prometheus`、`<dir>/grafana` |
| `--prometheus-port <p>` | `9090` | Prometheus 监听端口 |
| `--grafana-port <p>` | `3000` | Grafana 监听端口 |
| `--grafana-admin-password <p>` | 自动生成 | Grafana 管理员密码 |
| `--timezone <tz>` | `Asia/Shanghai` | Grafana 默认时区 |
| `--retention <d>` | `30d` | Prometheus 数据保留期 |
| `--scrape-interval <d>` | `15s` | 全局抓取间隔 |
| `--extra-targets <ip:port,...>` | — | 额外 node_exporter 目标 |
| `--replace-node-exporter` | — | 替换已占用 9100 的旧 exporter |
| `--install-alertmanager` | 不安装 | 同时安装 Alertmanager + 基础告警规则 |
| `--alertmanager-port <p>` | `9093` | Alertmanager 监听端口 |
| `--no-alert-rules` | — | 安装 Alertmanager 但不装自带告警规则 |
| `--skip-dashboard` | — | 不部署自带面板 |
| `--no-firewall` | — | 不改 ufw 规则 |
| `--offline <dir\|tar.gz>` | — | 离线安装 |
| `--config <file>` | — | 从配置文件读取参数 |
| `--non-interactive` | — | 非交互（全部用默认值/参数） |

</details>

---

## 内网离线部署

### 第 1 步：在有外网的 Ubuntu 26.04 机器上制作离线包

```bash
sudo bash make-offline-package.sh --output /root/offline-build
# 需要 Alertmanager 也进离线包：
sudo bash make-offline-package.sh --output /root/offline-build --alertmanager
# 制作机已装过本栈 / 有更快的 apt 缓存时，用已有 deb 做种子，秒级完成大包：
sudo bash make-offline-package.sh --output /root/offline-build --alertmanager \
    --seed-cache /var/cache/apt/archives
```

> 离线包会**自动剔除 systemd / libc / dbus 等核心系统包**（约 18 个）——这些包每台
> Ubuntu 主机必然已有，而闭包解析按仓库最新快照下载，若目标主机基础包较旧，
> 带上它们会造成「解包成功但配置失败」的版本错位。安装侧如果检测到未配置残留，
> 会明确列出包名并给出修复命令。

**制作后请校验完整性**：

```bash
f=monitoring-offline-ubuntu26.04-amd64-20260101.tar.gz
tar tzf $f | grep -c '\.deb$'          # 正常 300+ 个
tar tzf $f | grep -E 'prometheus_|grafana_|node-exporter'
```

### 第 2 步：拷到内网机器安装

```bash
sha256sum -c monitoring-offline-*.tar.gz.sha256
sudo bash install-monitoring.sh --offline monitoring-offline-*.tar.gz
```

> 离线包与制作机的 **系统版本 + 架构** 强绑定，跨版本（如 24.04 → 26.04）不可用。

---

## 追加被监控主机

在**被监控机**上装 node_exporter：

```bash
sudo apt-get install -y prometheus-node-exporter
# 确认：curl -s localhost:9100/metrics | head
```

在**监控服务器**上把目标加进 Prometheus 并热加载：

```bash
sudo sed -i "s|- targets: \[\(.*\)\]|- targets: [\1, '10.0.0.11:9100']|" /etc/prometheus/prometheus.yml
sudo promtool check config /etc/prometheus/prometheus.yml
curl -X POST http://localhost:9090/-/reload
```

或直接重跑安装脚本带 `--extra-targets`（会重写配置文件并重启，幂等）。

确认目标在线：Prometheus 页面 → **Status → Targets**，或

```bash
curl -s http://localhost:9090/api/v1/targets | grep -o '"health":"[a-z]*"' | sort | uniq -c
```

---

## 目录与文件

| 路径 | 用途 |
|---|---|
| `/etc/prometheus/prometheus.yml` | 抓取配置（脚本生成，可手工改后 `curl -X POST localhost:9090/-/reload`） |
| `/etc/default/prometheus` | Prometheus 启动参数（数据目录、保留期、端口） |
| `/etc/systemd/system/grafana-server.service.d/override.conf` | Grafana 数据目录/端口/管理员密码 |
| `/etc/systemd/system/prometheus-alertmanager.service.d/override.conf` | Alertmanager 数据目录/端口 |
| `/etc/prometheus/alertmanager.yml` | 告警通知路由（需自行配置接收器） |
| `/etc/prometheus/alert_rules.yml` | 基础告警规则（可选安装） |
| `/etc/grafana/provisioning/` | 数据源与面板自动配置 |
| `/data/prometheus`、`/data/grafana`、`/data/alertmanager` | 数据（TSDB / Grafana 数据库与面板 / Alertmanager 静默与通知记录） |
| `/root/.grafana-admin-password` | Grafana 管理员凭据（600） |
| `/var/log/prometheus-grafana-install.log` | 安装日志 |

---

## 常见问题

<details>
<summary>9100 已被占用 / 已有 node_exporter 在跑？</summary>

脚本会检测 9100：若已有实例在监听，**默认复用它**（不装 `prometheus-node-exporter`，避免端口冲突），
README 的 dashboard 依然能用。想换成包内版本则加 `--replace-node-exporter`。
</details>

<details>
<summary>装了 Alertmanager，为什么没收到告警通知？</summary>

脚本默认把通知发到一个占位 webhook（`http://localhost:5001/alert-hook`），不会真正送达。
编辑 `/etc/prometheus/alertmanager.yml` 把 `webhook_configs` 换成你的真实接收器（钉钉/企业微信/邮件/Slack 等）后：

```bash
sudo systemctl restart prometheus-alertmanager
```

告警规则阈值在 `/etc/prometheus/alert_rules.yml`，改完 `curl -X POST http://localhost:9090/-/reload` 热加载。
</details>

<details>
<summary>Grafana 密码忘了怎么办？</summary>

```bash
cat /root/.grafana-admin-password
# 或重设：
sudo grafana cli --homepath /usr/share/grafana admin reset-admin-password '新密码'
```
</details>

<details>
<summary>Ubuntu 仓库里的 Prometheus 2.53.5 太旧，想要 3.x？</summary>

Ubuntu 26.04 官方归档提供的是 2.53.5（仍在维护）。要 3.x 需改用官方二进制或容器，
本项目为保证 systemd/apt 可维护性默认用发行版包；`/etc/prometheus/prometheus.yml` 配置在 3.x 同样适用，
后续升级只需替换二进制并保留数据目录。
</details>

<details>
<summary>数据想迁到新盘 / 换目录？</summary>

```bash
sudo systemctl stop prometheus grafana-server
sudo mv /data/prometheus /新盘/prometheus && sudo mv /data/grafana /新盘/grafana
sudo bash install-monitoring.sh --data-dir /新盘   # 幂等，会改配置并重启
```
</details>

<details>
<summary>和 Zabbix 会冲突吗？</summary>

端口不重叠（Zabbix: 80/10050/10051；本栈: 9090/3000/9100），资源上建议根据机器规格分配。
两套并存很常见：Zabbix 做告警和资产，Prometheus + Grafana 做指标趋势与容量分析。
</details>

<details>
<summary>离线安装后服务起不来？</summary>

```bash
dpkg --audit                    # 有没有半配置的包
journalctl -u prometheus -n 30 --no-pager
journalctl -u grafana-server -n 30 --no-pager
tail -40 /var/log/prometheus-grafana-install.log
```

最常见原因是离线包缺依赖（`dpkg -i` 报依赖错误）——用本仓库最新版 `make-offline-package.sh` 重做包即可。
</details>

## 系统要求

- Ubuntu 26.04 (Resolute)，amd64 / arm64
- 建议 ≥ 4 vCPU / 8 GB RAM / SSD；系统盘 ≥ 20 GB，数据盘按保留期与指标量估算
- 外网模式需要能访问 `archive.ubuntu.com` 与 `apt.grafana.com`

## 变更记录

- **v1.0.1**（2026-11-27，离线全流程实机回归通过）
  - `make-offline-package.sh` 新增 `--seed-cache <dir>`：用已有 apt 缓存/制作机已装 deb 预置下载目录，apt 只补缺失部分（401MB 的 Grafana 包可秒级复用）
  - 离线包自动剔除 systemd / libc / dbus 家族核心系统包，修复「闭包按最新仓库解析导致版本错位、dpkg 解包后无法配置」的坑（实测 269→255 个 deb）
  - 离线安装后检测未配置残留并给出明确修复指引
- **v1.0.0**（2026-11-27，已在 Ubuntu 26.04 实机验证）
  - 首发：Prometheus + Grafana 原生 apt 一键部署，数据落 `/data`，systemd 托管
  - Grafana 自动 provisioning：Prometheus 数据源 + 「Linux 基础监控」面板
  - 可选 `--install-alertmanager`：Alertmanager 0.28 + 6 条基础告警规则，数据落 `/data/alertmanager`
  - 离线包 `make-offline-package.sh`（完整依赖闭包 + SHA256 校验），支持 `--alertmanager`
  - 重跑自愈：Grafana 管理员密码与已有数据库不一致时自动用 `grafana cli` 同步

## License

[MIT](LICENSE)
