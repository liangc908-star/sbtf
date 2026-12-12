#!/usr/bin/env bash
# ============================================================================
#  sbtf —— sing-box 流量统计（旁挂式）
#
#  适用：yonggekkk/sing-box-yg 一键脚本
#        该脚本生成的 sb.json 已内置 clash_api（127.0.0.1:9090），
#        sbtf 直接读取它的 /traffic 与 /connections 两个接口做累计统计。
#
#  特点：不修改 sb.sh、不修改 sb.json、不重启内核，
#        脚本升级 / 换内核 / 改端口 / 换 UUID 均不受影响。
#
#  安装：sudo bash sbtf.sh install
#  查看：sbtf
#  其他：sbtf install | uninstall | show | today | month | reset | check | daemon
# ============================================================================
set -uo pipefail

DATA="${SBTF_DATA:-/etc/s-box/traffic.json}"
CONF="${SBTF_CONF:-/etc/s-box/traffic.conf}"
API="${SBTF_API:-127.0.0.1:9090}"
SB="${SBTF_SB:-/etc/s-box/sb.json}"
SECRET="${SBTF_SECRET:-}"
UNIT=/etc/systemd/system/sbtf.service
BIN="${SBTF_BIN:-/usr/local/bin/sbtf}"

R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[36m'; W=$'\033[1m'; N=$'\033[0m'
if [ ! -t 1 ]; then R=; G=; Y=; B=; W=; N=; fi

say()  { printf '%s\n' "$*"; }
info() { printf '%s\n' "${B}$*${N}"; }
ok()   { printf '%s\n' "${G}$*${N}"; }
warn() { printf '%s\n' "${Y}$*${N}"; }
err()  { printf '%s\n' "${R}$*${N}" >&2; }

# ---------------------------------------------------------------- 配置 / 状态
load_conf() {
  [ -f "$CONF" ] && . "$CONF"
  MONTH_LIMIT_GB="${MONTH_LIMIT_GB:-0}"
  STOP_ON_LIMIT="${STOP_ON_LIMIT:-0}"
  TG_TOKEN="${TG_TOKEN:-}"
  TG_CHAT="${TG_CHAT:-}"
  return 0
}

T_UP=0; T_DOWN=0; NOTIFIED=""
declare -A D_UP=() D_DOWN=() I_UP=() I_DOWN=()

load() {
  T_UP=0; T_DOWN=0; NOTIFIED=""
  D_UP=(); D_DOWN=(); I_UP=(); I_DOWN=()
  [ -f "$DATA" ] || return 0
  local k u d
  T_UP=$(jq -r '.total.up // 0' "$DATA" 2>/dev/null) || T_UP=0
  T_DOWN=$(jq -r '.total.down // 0' "$DATA" 2>/dev/null) || T_DOWN=0
  NOTIFIED=$(jq -r '.notified // ""' "$DATA" 2>/dev/null) || NOTIFIED=""
  UPDATED=$(jq -r '.updated // 0' "$DATA" 2>/dev/null) || UPDATED=0
  case "$UPDATED" in ''|*[!0-9]*) UPDATED=0 ;; esac
  [ -n "$T_UP" ] || T_UP=0
  [ -n "$T_DOWN" ] || T_DOWN=0
  local leg_up=0 leg_dn=0 dk
  # 分隔符必须用非空白字符：IFS 里含制表符时，首列为空会被 bash 当作前导空白吞掉，
  # 导致 up/down 整体左移（历史上就踩过这个坑）
  while IFS='|' read -r k u d; do
    # 非日期键（历史遗留的空键/脏键）不丢弃，统一归到 updated 所在日，避免数据凭空蒸发
    if [[ "$k" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      D_UP[$k]=${u:-0}; D_DOWN[$k]=${d:-0}
    else
      leg_up=$(( leg_up + ${u:-0} )); leg_dn=$(( leg_dn + ${d:-0} ))
    fi
  done < <(jq -r '(.days // {}) | to_entries[] | "\(.key)|\(.value.up // 0)|\(.value.down // 0)"' "$DATA" 2>/dev/null)
  if [ $(( leg_up + leg_dn )) -gt 0 ]; then
    dk=$(date -d "@$(jq -r '.updated // 0' "$DATA" 2>/dev/null)" +%F 2>/dev/null) || dk=$(today_key)
    [[ "$dk" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || dk=$(today_key)
    D_UP[$dk]=$(( ${D_UP[$dk]:-0} + leg_up ))
    D_DOWN[$dk]=$(( ${D_DOWN[$dk]:-0} + leg_dn ))
  fi
  while IFS='|' read -r k u d; do
    [ -n "${k:-}" ] || continue
    I_UP[$k]=${u:-0}; I_DOWN[$k]=${d:-0}
  done < <(jq -r '(.inbounds // {}) | to_entries[] | "\(.key)|\(.value.up // 0)|\(.value.down // 0)"' "$DATA" 2>/dev/null)
}

today_key() {
  local d
  d=$(date +%F 2>/dev/null)
  [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || d=$(date +%Y-%m-%d 2>/dev/null)
  [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || d=1970-01-01
  printf '%s' "$d"
}

jesc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

flush() {
  local tmp="$DATA.tmp" k first su=0 sd=0
  # 累计一律由"每日"汇总得出，保证「累计」与「今日/本月」永远自洽
  if [ ${#D_UP[@]} -gt 0 ]; then
    for k in "${!D_UP[@]}"; do
      su=$(( su + ${D_UP[$k]:-0} ))
      sd=$(( sd + ${D_DOWN[$k]:-0} ))
    done
  fi
  T_UP=$su; T_DOWN=$sd
  {
    printf '{"total":{"up":%s,"down":%s},"days":{' "$T_UP" "$T_DOWN"
    first=1
    if [ ${#D_UP[@]} -gt 0 ]; then
      for k in "${!D_UP[@]}"; do
        if [ $first -eq 1 ]; then first=0; else printf ','; fi
        printf '"%s":{"up":%s,"down":%s}' "$(jesc "$k")" "${D_UP[$k]:-0}" "${D_DOWN[$k]:-0}"
      done
    fi
    printf '},"inbounds":{'
    first=1
    if [ ${#I_UP[@]} -gt 0 ]; then
      for k in "${!I_UP[@]}"; do
        if [ $first -eq 1 ]; then first=0; else printf ','; fi
        printf '"%s":{"up":%s,"down":%s}' "$(jesc "$k")" "${I_UP[$k]:-0}" "${I_DOWN[$k]:-0}"
      done
    fi
    printf '},"notified":"%s","updated":%s}\n' "$NOTIFIED" "$(date +%s)"
  } >"$tmp" 2>/dev/null && mv -f "$tmp" "$DATA"
}

# ---------------------------------------------------------------- 工具函数
api() { # api <path> [timeout]
  local path="$1" t="${2:-5}"
  if [ -n "$SECRET" ]; then
    curl -s --max-time "$t" -H "Authorization: Bearer $SECRET" "http://$API$path"
  else
    curl -s --max-time "$t" "http://$API$path"
  fi
}

human() {
  awk -v b="${1:-0}" 'BEGIN{split("B KB MB GB TB PB",u," ");i=1;while(b>=1024&&i<6){b/=1024;i++}
    if(i==1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i]}'
}

human_dur() { # 秒 -> 3分钟 / 2小时 / 5天
  local s="${1:-0}"
  if   [ "$s" -lt 60 ];   then printf '%s 秒' "$s"
  elif [ "$s" -lt 3600 ]; then printf '%s 分钟' "$(( s / 60 ))"
  elif [ "$s" -lt 86400 ];then printf '%s 小时' "$(( s / 3600 ))"
  else printf '%s 天' "$(( s / 86400 ))"; fi
}

day_total() { # day_total <字段 up|down|sum> <日期>
  local f="$1" k="$2" v=0
  case "$f" in
    up)   v=$(( ${D_UP[$k]:-0} )) ;;
    down) v=$(( ${D_DOWN[$k]:-0} )) ;;
    *)    v=$(( ${D_UP[$k]:-0} + ${D_DOWN[$k]:-0} )) ;;
  esac
  printf '%s' "$v"
}

month_bytes() { # 本月总字节
  local ym="$1" kb=0 k
  if [ ${#D_UP[@]} -gt 0 ]; then
    for k in "${!D_UP[@]}"; do
      [[ "$k" == "$ym"-* ]] && kb=$(( kb + ${D_UP[$k]:-0} + ${D_DOWN[$k]:-0} ))
    done
  fi
  printf '%s' "$kb"
}

tg_send() {
  [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
  curl -s --max-time 10 -o /dev/null \
    "https://api.telegram.org/bot$TG_TOKEN/sendMessage" \
    --data-urlencode "chat_id=$TG_CHAT" \
    --data-urlencode "text=$1" 2>/dev/null
}

# ---------------------------------------------------------------- 采集
declare -A C_UP=() C_DOWN=()
PRIMED=0   # 0 = 首次采样只建立基线，不计入流量（否则会把内核启动以来的历史算进去）

poll_conn() {
  local json id tag cu cd du dd
  local -A n_up=() n_down=()
  json=$(api /connections 4) || return 0
  [ -n "$json" ] || return 0
  while IFS='|' read -r id tag cu cd; do
    [ -n "${id:-}" ] || continue
    tag="${tag:-unknown}"; cu="${cu:-0}"; cd="${cd:-0}"
    n_up[$id]=$cu; n_down[$id]=$cd
    [ "$PRIMED" = "1" ] || continue
    du=$(( cu - ${C_UP[$id]:-0} ))
    dd=$(( cd - ${C_DOWN[$id]:-0} ))
    # 只要有一向有增长就同时登记该 tag，避免"只有下行"的入口漏掉
    if [ "$du" -gt 0 ] || [ "$dd" -gt 0 ]; then
      [ "$du" -gt 0 ] || du=0
      [ "$dd" -gt 0 ] || dd=0
      I_UP[$tag]=$(( ${I_UP[$tag]:-0} + du ))
      I_DOWN[$tag]=$(( ${I_DOWN[$tag]:-0} + dd ))
    fi
  done < <(printf '%s' "$json" | jq -r '.connections[]? |
      [(.id|tostring),
       ((.metadata.type // .inbound // "unknown") | split("/") | last),
       (.upload // 0), (.download // 0)] | join("|")' 2>/dev/null)
  # 用本次快照替换基线，避免已关闭连接的记录无限增长
  C_UP=(); C_DOWN=()
  for id in "${!n_up[@]}"; do C_UP[$id]=${n_up[$id]}; C_DOWN[$id]=${n_down[$id]}; done
  PRIMED=1
}

check_quota() {
  awk -v l="$MONTH_LIMIT_GB" 'BEGIN{exit !(l>0)}' || return 0
  local ym kb limit
  ym=$(date +%Y-%m)
  kb=$(month_bytes "$ym")
  limit=$(awk -v g="$MONTH_LIMIT_GB" 'BEGIN{printf "%.0f", g*1024*1024*1024}')
  if [ "$kb" -gt "$limit" ] && [ "$NOTIFIED" != "$ym" ]; then
    NOTIFIED="$ym"
    warn "本月流量已超限：$(human "$kb") / ${MONTH_LIMIT_GB} GB"
    tg_send "【sing-box 流量告警】$(hostname) 本月已用 $(human "$kb")，限额 ${MONTH_LIMIT_GB} GB"
    if [ "$STOP_ON_LIMIT" = "1" ]; then
      warn "已按配置停止 sing-box 服务"
      systemctl stop sing-box 2>/dev/null || rc-service sing-box stop 2>/dev/null
    fi
    flush
  fi
}

daemon() {
  command -v jq >/dev/null 2>&1 || { err "缺少 jq，请先安装：apt install -y jq"; exit 1; }
  mkdir -p "$(dirname "$DATA")"
  load_conf
  load
  local line u d today ticks=0 last_day now last_flush
  today=$(today_key)
  last_flush=$(date +%s)
  trap 'flush; exit 0' TERM INT
  poll_conn
  while :; do
    while IFS= read -r line; do
      u=0; d=0
      [[ $line =~ \"up\"[[:space:]]*:[[:space:]]*([0-9]+) ]] && u=${BASH_REMATCH[1]}
      [[ $line =~ \"down\"[[:space:]]*:[[:space:]]*([0-9]+) ]] && d=${BASH_REMATCH[1]}
      if [ "$u" -eq 0 ] && [ "$d" -eq 0 ]; then continue; fi
      ticks=$(( ticks + 1 ))
      if [ $(( ticks % 30 )) -eq 0 ]; then today=$(today_key); fi
      # 兜底：today 为空会写出空日期键（历史踩过），宁可当场重取
      [ -n "$today" ] || today=$(today_key)
      T_UP=$(( T_UP + u )); T_DOWN=$(( T_DOWN + d ))
      D_UP[$today]=$(( ${D_UP[$today]:-0} + u ))
      D_DOWN[$today]=$(( ${D_DOWN[$today]:-0} + d ))
      if [ $(( ticks % 10 )) -eq 0 ]; then poll_conn; fi
      # 落盘：攒够 30 个事件，或距上次落盘超过 60 秒（轻量使用时保证文件不会长时间不动）
      now=$(date +%s)
      if [ $(( ticks % 30 )) -eq 0 ] || [ $(( now - last_flush )) -ge 60 ]; then
        flush; last_flush=$now
        [ $(( ticks % 30 )) -eq 0 ] && check_quota
      fi
    done < <(curl -sN --max-time 0 "http://$API/traffic" 2>/dev/null)
    # 流中断（sing-box 重启 / 网络抖动）→ 落盘后重连
    flush
    sleep 3
  done
}

# ---------------------------------------------------------------- 展示
show() {
  load_conf
  load
  local today ym yday kb limit pct
  today=$(today_key); ym=$(date +%Y-%m)
  yday=$(date -d 'yesterday' +%F 2>/dev/null || date -v-1d +%F 2>/dev/null || echo '-')

  say ""
  info "================ sing-box 流量统计 ================"
  printf '%s累计%s  上行 %-12s 下行 %-12s 合计 %s\n' "$W" "$N" \
    "$(human "$T_UP")" "$(human "$T_DOWN")" "$(human $(( T_UP + T_DOWN )))"
  printf '%s今日%s  上行 %-12s 下行 %-12s 合计 %s\n' "$W" "$N" \
    "$(human "$(day_total up "$today")")" "$(human "$(day_total down "$today")")" \
    "$(human "$(day_total sum "$today")")"
  if [ "$yday" != "-" ] && [ -n "${D_UP[$yday]:-}" ]; then
    printf '%s昨日%s  上行 %-12s 下行 %-12s 合计 %s\n' "$W" "$N" \
      "$(human "$(day_total up "$yday")")" "$(human "$(day_total down "$yday")")" \
      "$(human "$(day_total sum "$yday")")"
  fi

  kb=$(month_bytes "$ym")
  if awk -v l="$MONTH_LIMIT_GB" 'BEGIN{exit !(l>0)}'; then
    limit=$(awk -v g="$MONTH_LIMIT_GB" 'BEGIN{printf "%.0f", g*1024*1024*1024}')
    pct=$(awk -v a="$kb" -v b="$limit" 'BEGIN{printf "%.1f", (b>0? a*100/b:0)}')
    printf '%s本月%s  合计 %-12s 限额 %s GB（已用 %s%%）\n' "$W" "$N" \
      "$(human "$kb")" "$MONTH_LIMIT_GB" "$pct"
  else
    printf '%s本月%s  合计 %s\n' "$W" "$N" "$(human "$kb")"
  fi

  # 存活提示：0 B 到底是没流量，还是采集停了/没权限读数据
  local age=0
  if [ ! -f "$DATA" ]; then
    printf '%s注意%s  还没有数据文件 %s，确认服务已起：systemctl status sbtf\n' "$Y" "$N" "$DATA"
  elif ! [ -r "$DATA" ]; then
    printf '%s注意%s  无权读取 %s（试试 sudo sbtf）\n' "$Y" "$N" "$DATA"
  elif [ "$UPDATED" -eq 0 ]; then
    printf '%s注意%s  数据文件里没有时间戳，采集可能异常\n' "$Y" "$N"
  else
    age=$(( $(date +%s) - UPDATED ))
    [ "$age" -lt 0 ] && age=0
    if [ "$age" -gt 120 ]; then
      printf '%s注意%s  已 %s 无新数据（采集可能已停：systemctl status sbtf）\n' \
        "$Y" "$N" "$(human_dur "$age")"
    fi
  fi

  if [ ${#I_UP[@]} -gt 0 ]; then
    say ""
    info "---- 按入口（协议）拆分 ----"
    local k
    for k in "${!I_UP[@]}"; do
      printf '  %-14s 上 %-10s 下 %-10s 合计 %s\n' "$k" \
        "$(human "${I_UP[$k]:-0}")" "$(human "${I_DOWN[$k]:-0}")" \
        "$(human $(( ${I_UP[$k]:-0} + ${I_DOWN[$k]:-0} )))"
    done
    say "  （按连接快照推算，长期累计与总量偏差通常 <2%）"
  fi

  if [ ${#D_UP[@]} -gt 0 ]; then
    say ""
    info "---- 最近 7 天 ----"
    local i d
    for i in 6 5 4 3 2 1 0; do
      d=$(date -d "-$i day" +%F 2>/dev/null || date -v-${i}d +%F 2>/dev/null) || continue
      [ -n "${D_UP[$d]:-}" ] || continue
      printf '  %s  %s\n' "$d" "$(human "$(day_total sum "$d")")"
    done
  fi
  say ""
  say "数据文件：$DATA     采集服务：systemctl status sbtf"
}

check() {
  local r
  say "接口：http://$API"
  r=$(api /connections 5)
  if [ -n "$r" ]; then
    ok "clash_api 可访问，当前连接数：$(printf '%s' "$r" | jq -r '.connections|length' 2>/dev/null || echo '?')"
  else
    err "clash_api 不可访问。请确认："
    say "  1) sing-box 正在运行：systemctl status sing-box"
    say "  2) sb.json 内 experimental.clash_api.external_controller 为 127.0.0.1:9090"
    if ! grep -q '"clash_api"' "$SB" 2>/dev/null; then
      say "  → 当前配置里没有 clash_api，执行：sbtf ensure && systemctl restart sing-box"
    fi
    return 1
  fi
  [ -f "$DATA" ] && ok "统计数据：$DATA（$(human "$(jq -r '(.total.up//0)+(.total.down//0)' "$DATA" 2>/dev/null)")）" \
                 || warn "尚未产生统计数据"
  if systemctl is-active --quiet sbtf 2>/dev/null; then ok "采集服务 sbtf：运行中"
  elif command -v rc-service >/dev/null 2>&1 && rc-service sbtf status >/dev/null 2>&1; then ok "采集服务 sbtf：运行中(openrc)"
  else warn "采集服务 sbtf：未运行"; fi
}

# ---------------------------------------------------------------- 注入 clash_api
# 新版 sb.sh（sing-box 1.12+）生成的 sb.json 不再包含 experimental 段，
# 这里以纯文本方式在文件末尾追加，保证前面所有行号不变
# —— sb.sh 用 sed -i "184s/..." 按行号改分流规则，整体 jq 重排会把它改坏。
ensure() {
  [ -f "$SB" ] || { err "未找到 $SB"; return 1; }
  if grep -q '"clash_api"' "$SB"; then return 0; fi
  command -v python3 >/dev/null 2>&1 || { err "缺少 python3"; return 1; }
  cp -f "$SB" "$SB.bak-sbtf" || return 1
  python3 - "$SB" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
i = s.rstrip().rfind('}')
head = s[:i].rstrip()
if head.endswith(','):
    head = head[:-1]
block = '''
  ,
  "experimental": {
    "clash_api": {
      "external_controller": "127.0.0.1:9090"
    }
  }
}
'''
open(p, 'w', encoding='utf-8').write(head + block)
PY
  if /etc/s-box/sing-box check -c "$SB" >/tmp/sbtf.check 2>&1; then
    ok "已在 sb.json 注入 clash_api（原文件备份为 sb.json.bak-sbtf）"
    CHANGED=1
  else
    err "配置校验失败，已回滚："
    head -1 /tmp/sbtf.check
    mv -f "$SB.bak-sbtf" "$SB"
    return 1
  fi
}

# ---------------------------------------------------------------- 安装 / 卸载
install_svc() {
  [ "$(id -u)" = "0" ] || { err "请用 root 运行：sudo bash $0 install"; exit 1; }
  command -v jq >/dev/null 2>&1 || { err "缺少 jq，请先安装：apt install -y jq"; exit 1; }

  # 支持三种来源：本地文件、管道（root 下 wget -qO- | bash -s -- install）、已在 $BIN
  if [ "$(readlink -f "$0" 2>/dev/null)" = "$(readlink -f "$BIN" 2>/dev/null)" ]; then
    ok "命令已在 $BIN"
  elif [ -f "$0" ] && head -n 1 "$0" 2>/dev/null | grep -q 'bash'; then
    cat "$0" >"$BIN" && chmod 755 "$BIN" && ok "已安装命令：$BIN"
  else
    err "无法自复制（\$0=$0）"
    say "请先保存成文件再执行："
    say "  sudo wget -qO /tmp/sbtf.sh <脚本链接> && sudo bash /tmp/sbtf.sh install"
    exit 1
  fi

  if [ ! -f "$CONF" ]; then
    cat >"$CONF" <<'EOF'
# sbtf 配置（改完执行 systemctl restart sbtf 生效）
# 每月流量上限（GB），0 = 不告警
MONTH_LIMIT_GB=0
# 超额后是否自动停止 sing-box：1 停 / 0 只告警
STOP_ON_LIMIT=0
# 可选：Telegram 告警（bot token 与 chat id，留空不推送）
TG_TOKEN=
TG_CHAT=
EOF
    ok "已生成配置：$CONF"
  fi

  # 新版 sb.sh 不生成 clash_api，这里注入并挂到 sing-box 每次启动前，
  # 这样 sb.sh 重装 / 换端口 / 换 UUID 之后也不会丢
  if [ -f /etc/systemd/system/sing-box.service ]; then
    mkdir -p /etc/systemd/system/sing-box.service.d
    cat >/etc/systemd/system/sing-box.service.d/zz-sbtf-ensure.conf <<EOF
[Service]
ExecStartPre=-$BIN ensure
EOF
    ok "已挂载 sing-box 启动前钩子"
  fi
  if [ -f /etc/systemd/system/sing-box.service ] || [ -f /etc/init.d/sing-box ]; then
    CHANGED=0
    ensure
    if [ "$CHANGED" = "1" ]; then
      warn "需重启 sing-box 生效（节点会瞬断 1~2 秒）"
      systemctl daemon-reload 2>/dev/null
      systemctl restart sing-box 2>/dev/null || rc-service sing-box restart 2>/dev/null
      sleep 2
      systemctl is-active sing-box >/dev/null 2>&1 && ok "sing-box 已重启并运行" || warn "请检查：systemctl status sing-box"
    fi
  fi

  if [ -d /run/systemd/system ]; then
    cat >"$UNIT" <<EOF
[Unit]
Description=sbtf - sing-box traffic statistics
After=network.target sing-box.service

[Service]
Type=simple
ExecStart=$BIN daemon
Restart=always
RestartSec=5
Nice=10

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable sbtf >/dev/null 2>&1
    systemctl restart sbtf
    sleep 2
    if systemctl is-active --quiet sbtf; then ok "systemd 服务 sbtf 已启动"
    else err "服务启动失败，查看：journalctl -u sbtf -n 30 --no-pager"; fi
  elif command -v rc-service >/dev/null 2>&1; then
    cat >/etc/init.d/sbtf <<EOF
#!/sbin/openrc-run
name="sbtf"
command="$BIN"
command_args="daemon"
command_background=true
pidfile="/run/sbtf.pid"
depend() { after net sing-box; }
EOF
    chmod 755 /etc/init.d/sbtf
    rc-update add sbtf default >/dev/null 2>&1
    rc-service sbtf restart >/dev/null 2>&1
    ok "openrc 服务 sbtf 已启动"
  else
    warn "未识别 init 系统，可手动后台运行：nohup $BIN daemon >/var/log/sbtf.log 2>&1 &"
  fi

  say ""
  check
  say ""
  ok "安装完成。随时运行：sbtf"
}

uninstall_svc() {
  [ "$(id -u)" = "0" ] || { err "请用 root 运行"; exit 1; }
  systemctl stop sbtf 2>/dev/null; systemctl disable sbtf 2>/dev/null
  rm -f "$UNIT"; systemctl daemon-reload 2>/dev/null
  rm -f /etc/systemd/system/sing-box.service.d/zz-sbtf-ensure.conf
  rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null
  rc-service sbtf stop 2>/dev/null; rc-update del sbtf default 2>/dev/null
  rm -f /etc/init.d/sbtf
  rm -f "$BIN"
  ok "已卸载 sbtf（统计历史保留在 $DATA，删除该文件即可清零）"
}

reset_data() {
  [ "$(id -u)" = "0" ] || { err "请用 root 运行"; exit 1; }
  load_conf; load
  printf '{"total":{"up":0,"down":0},"days":{},"inbounds":{},"notified":"","updated":%s}\n' "$(date +%s)" >"$DATA"
  systemctl restart sbtf 2>/dev/null || rc-service sbtf restart 2>/dev/null
  ok "统计数据已清零"
}

# ---------------------------------------------------------------- 入口
case "${1:-show}" in
  install)   install_svc ;;
  uninstall) uninstall_svc ;;
  ensure)    ensure; exit 0 ;;
  daemon)    daemon ;;
  show)      show ;;
  check)     check ;;
  reset)     reset_data ;;
  today)     load_conf; load; k=$(date +%F)
             printf '今日：上 %s / 下 %s / 合计 %s\n' \
               "$(human "$(day_total up "$k")")" "$(human "$(day_total down "$k")")" \
               "$(human "$(day_total sum "$k")")" ;;
  month)     load_conf; load; k=$(date +%Y-%m); kb=$(month_bytes "$k")
             printf '本月：%s' "$(human "$kb")"
             awk -v l="$MONTH_LIMIT_GB" 'BEGIN{exit !(l>0)}' && printf ' / 限额 %s GB' "$MONTH_LIMIT_GB"
             printf '\n' ;;
  *)         say "用法：sbtf [install|uninstall|show|today|month|check|reset|ensure]"; exit 1 ;;
esac
