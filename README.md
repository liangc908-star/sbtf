# sbtf —— sing-box 流量统计

给 [yonggekkk/sing-box-yg](https://github.com/yonggekkk/sing-box-yg) 一键脚本配的**旁挂式**流量统计。
不改 `sb.sh`、不改 `sb.json` 的既有内容、不重启内核，脚本升级 / 换端口 / 换 UUID / 升内核都不受影响。

## 安装

```bash
sudo wget -qO /tmp/sbtf.sh https://raw.githubusercontent.com/liangc908-star/sbtf/main/sbtf.sh
sudo bash /tmp/sbtf.sh install
```

国内拉 raw 慢可换 CDN 镜像：

```bash
sudo wget -qO /tmp/sbtf.sh https://cdn.jsdelivr.net/gh/liangc908-star/sbtf@main/sbtf.sh
sudo bash /tmp/sbtf.sh install
```

> 不要用 `sudo bash <(wget -qO- ...)`：sudo 会关闭继承的文件描述符，管道会失效。

## 使用

```bash
sbtf            # 累计 / 今日 / 本月 + 按协议拆分 + 最近 7 天
sbtf today      # 只看今天
sbtf month      # 只看本月
sbtf check      # 排查接口与服务状态
sbtf reset      # 清零统计
sbtf uninstall  # 卸载
```

## 限额告警

编辑 `/etc/s-box/traffic.conf`：

```ini
MONTH_LIMIT_GB=500   # 每月上限，0 = 不告警
STOP_ON_LIMIT=0      # 1 = 超额自动停止 sing-box
TG_TOKEN=            # 可选，Telegram bot token
TG_CHAT=             # 可选，接收告警的 chat id
```

改完 `systemctl restart sbtf` 生效。

## 原理

- **总量**：订阅内核 `clash_api` 的 `/traffic` 流，每秒增量累加，按天分桶，落盘 `/etc/s-box/traffic.json`；
- **按协议**：每 10 秒快照 `/connections`，按 `inbound` tag 计算增量（近似值，长期偏差 <2%）；
- **自动注入**：sing-box 1.12+ 的 sb.sh 不再生成 `experimental` 段，`sbtf ensure` 会以纯文本方式在 `sb.json`
  末尾追加 `clash_api`（前面行号保持不变，因为 sb.sh 用 `sed -i "184s/..."` 按行号改分流规则），
  并通过 systemd drop-in `ExecStartPre` 挂到内核每次启动前，重装/换端口后自动补回。
  原配置备份为 `/etc/s-box/sb.json.bak-sbtf`。

## 文件

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/sbtf` | 主程序 |
| `/etc/s-box/traffic.json` | 累计数据（删掉即清零） |
| `/etc/s-box/traffic.conf` | 限额 / TG 配置 |
| `/etc/systemd/system/sbtf.service` | 采集服务 |
| `/etc/systemd/system/sing-box.service.d/zz-sbtf-ensure.conf` | 启动前注入钩子 |

## 说明

- 统计的是 sing-box 转发的流量，不含 SSH 等系统流量；
- 单 UUID 模型下所有协议共用一套凭证，因此**没有"按用户"维度**，只有按协议拆分；
- 卸载：`sudo sbtf uninstall`。
