# 内网离线部署步骤（Prometheus + Grafana 全栈）

适用：目标内网机与制作机同为 **Ubuntu 26.04 / amd64**（跨版本/跨架构不可用）。

需要带进内网的只有 **2 个文件**（面板 JSON 已内置在离线包里，无需单独拷）：

| 文件 | 说明 |
|---|---|
| `install-monitoring.sh` | 安装脚本（v1.0.2+） |
| `monitoring-offline-ubuntu26.04-amd64-YYYYMMDD.tar.gz` | 离线包（约 570MB，255 个 deb） |
| （可选）同名 `.tar.gz.sha256` | 传输完整性校验 |

---

## 第 0 步：在外网制作机准备文件

```bash
# 离线包已在 /root/offline-build-monitoring/
# 确认脚本为最新版（v1.0.2+）：
grep -m1 '^SCRIPT_VERSION' install-monitoring.sh
```

把两个文件从外网机传到中转（Windows / 移动硬盘 / 文件中转机）：

```bash
# 在 Windows 上执行（Git Bash / SecureCRT 的 SFTP 均可）
scp root@<外网IP>:/root/prometheus-grafana-ubuntu26-quickinstall/install-monitoring.sh ./
scp root@<外网IP>:/root/offline-build-monitoring/monitoring-offline-*.tar.gz* ./
```

## 第 1 步：内网机接收文件

```bash
mkdir -p /root/monitoring-install
# 把 install-monitoring.sh 和 monitoring-offline-*.tar.gz 放入该目录
cd /root/monitoring-install
chmod +x install-monitoring.sh
```

（可选）校验完整性：

```bash
sha256sum -c monitoring-offline-*.tar.gz.sha256
```

## 第 2 步：安装前自查（10 秒）

```bash
df -h /data || true      # 有独立 /data 盘最好；没有则数据落在根分区
ss -tln | grep -E ':(3000|9090|9093|9100) '   # 端口占用情况（9100 被占脚本会自动复用）
```

> 与旧版 Zabbix agent（10050/10051/10051）不冲突；若 9100 已有 node_exporter 在跑，脚本会**复用**它而不抢占。

## 第 3 步：一键离线安装（约 3-5 分钟）

```bash
sudo bash install-monitoring.sh \
    --offline ./monitoring-offline-ubuntu26.04-amd64-20261127.tar.gz \
    --install-alertmanager \
    --non-interactive
```

安装结束会打印访问地址和 Grafana 管理员密码，全部日志在
`/var/log/prometheus-grafana-install.log`。

## 第 4 步：安装后验证

```bash
systemctl is-active prometheus grafana-server prometheus-alertmanager
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:9090/-/healthy
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:3000/api/health
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:9093/-/healthy
curl -s http://localhost:9090/api/v1/targets | grep -o '"health":"[a-z]*"' | sort | uniq -c
```

期望：三个服务 active、三个端点 200、targets 全部 up。

浏览器访问 `http://<内网IP>:3000`，账号 `admin`，密码：

```bash
cat /root/.grafana-admin-password
```

进入 **Dashboards → Linux → Linux 基础监控** 查看 6 个面板。

## 第 5 步（可选）：告警通知接入真实接收器

默认接收器是占位 webhook，不会真正发通知。编辑
`/etc/prometheus/alertmanager.yml`，把 `webhook_configs` 换成钉钉/企业微信/邮件等
真实地址，然后 `systemctl restart prometheus-alertmanager`。

## 追加更多内网被监控机

1. **被监控机**安装 node_exporter（离线包里自带 deb，无需再制作离线包）：

```bash
# 从离线包中解出 deb（或在监控机上解好拷过去）
tar xzf monitoring-offline-*.tar.gz --wildcards '*/debs/prometheus-node-exporter*.deb'
sudo dpkg -i */debs/prometheus-node-exporter*.deb   # 首次装还需 collectors 依赖，一并 dpkg -i
curl -s localhost:9100/metrics | head -3            # 验证
```

2. **监控机**追加抓取目标（幂等，可反复执行）：

```bash
sudo bash install-monitoring.sh \
    --offline ./monitoring-offline-*.tar.gz \
    --install-alertmanager \
    --extra-targets 10.75.32.81:9100,10.75.32.82:9100 \
    --non-interactive
```

## 常见问题

- **dpkg 提示 "unpacked but NOT configured"**：安装日志会列出具体包名。通常是基础系统包版本错位，按日志里的指引执行 `dpkg --force-depends --configure <pkg>` 或联外后 `apt-get install -f`。
- **Grafana 登录不上**：密码以 `/root/.grafana-admin-password` 为准；重跑脚本会自动用 `grafana cli` 同步密码。
- **服务起不来**：`journalctl -u prometheus -u grafana-server -n 30 --no-pager`，及 `tail -40 /var/log/prometheus-grafana-install.log`。
