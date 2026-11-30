#!/bin/sh
# ============================================================
# api_system.sh —— 系统状态 / 日志 / 运维
#   GET ?action=status|log|restart
# ============================================================
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SELF_DIR/common.sh"

json_header
parse_params
ACTION=$(get_param action)

# 多行文本转 JSON 安全字符串（换行 -> \n 字面量）
json_multiline(){
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\r$//' | awk '{printf "%s\\n", $0}'
}

# 当前启动槽位：以“/ 挂载在哪个 mtdblock”为最权威依据
current_slot(){
  local m r
  m=$(mount 2>/dev/null | grep ' on / ' | head -1)
  case "$m" in
    *mtdblock4*) echo system0; return 0 ;;
    *mtdblock5*) echo system1; return 0 ;;
  esac
  r=$(fw_printenv -n boot_part 2>/dev/null)
  case "$r" in
    0|1) echo system0 ;;
    2)   echo system1 ;;
    *)   echo unknown ;;
  esac
}

case "$ACTION" in
  status)
    CLIENT="未运行"
    if ps 2>/dev/null | grep -v grep | grep -q 'native_first_client'; then CLIENT="运行中"; fi
    QUEUE=$(grep -c '|' /tmp/music_queue 2>/dev/null)
    case "$QUEUE" in ''|*[!0-9]*) QUEUE=0;; esac
    BOOT=$(current_slot)
    echo "{\"ok\":true,\"web\":\"运行中\",\"client\":\"$CLIENT\",\"queue\":$QUEUE,\"boot\":\"$BOOT\"}"
    ;;

  log)
    SRC=""
    LOG=""
    if [ -s /tmp/native_first_client.log ]; then
      SRC="对话客户端 /tmp/native_first_client.log"
      LOG=$(tail -n 40 /tmp/native_first_client.log 2>/dev/null)
    elif [ -s /tmp/native_first_events.log ]; then
      SRC="客户端事件 /tmp/native_first_events.log"
      LOG=$(tail -n 40 /tmp/native_first_events.log 2>/dev/null)
    elif [ -s /tmp/mico_aivs_lab/instruction.log ]; then
      SRC="小爱原生命令流 /tmp/mico_aivs_lab/instruction.log（客户端未部署）"
      LOG="对话客户端 /data/native_first_client.sh 未部署或未启动，当前只有小爱原生链路在跑。
以下是小爱原生的识别/播报指令流（最后 12 条），可用于确认原生链路是否正常：
$(tail -n 12 /tmp/mico_aivs_lab/instruction.log 2>/dev/null | cut -c1-300)"
    else
      SRC="无"
      LOG="暂无日志：对话客户端未部署，原生指令日志也不存在。
把 native_first_client.sh 放到 /data 并启动，或用串口确认 mico_aivs_lab 是否在写日志。"
    fi
    echo "{\"ok\":true,\"src\":\"$(json_escape "$SRC")\",\"log\":\"$(json_multiline "$LOG")\"}"
    ;;

  restart)
    PID=$(cat /tmp/native_first.pid 2>/dev/null)
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
      kill "$PID" 2>/dev/null
      sleep 1
    fi
    if [ -f /data/native_first_client.sh ]; then
      sh /data/native_first_client.sh >/tmp/native_first_client.log 2>&1 &
      echo $! > /tmp/native_first.pid
      json_ok "对话客户端已重启"
    else
      json_fail "未找到 /data/native_first_client.sh"
    fi
    ;;

  info)
    # ---- CPU 占用：两次 /proc/stat 采样（0.3s 间隔），兼容 BusyBox ----
    CPU=0
    read -r t1 i1 _ < /dev/null 2>/dev/null
    s1=$( awk '/^cpu /{print $2+$3+$4, $5+$6; exit}' /proc/stat 2>/dev/null )
    sleep 0.3 2>/dev/null || sleep 1 2>/dev/null
    s2=$( awk '/^cpu /{print $2+$3+$4, $5+$6; exit}' /proc/stat 2>/dev/null )
    if [ -n "$s1" ] && [ -n "$s2" ]; then
      t1=$(echo "$s1" | awk '{print $1}'); i1=$(echo "$s1" | awk '{print $2}')
      t2=$(echo "$s2" | awk '{print $1}'); i2=$(echo "$s2" | awk '{print $2}')
      dt=$((t2-t1)); di=$((i2-i1))
      [ "$dt" -gt 0 ] && CPU=$(( (dt-di)*100/dt ))
      [ "$CPU" -lt 0 ] 2>/dev/null && CPU=0
      [ "$CPU" -gt 100 ] 2>/dev/null && CPU=100
    fi
    LOAD=$(awk '{print $1}' /proc/loadavg 2>/dev/null)

    # ---- 内存：优先 MemAvailable，回退 MemFree+Buffers+Cached ----
    MT=$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null)
    MA=$(awk '/^MemAvailable:/{print $2; exit}' /proc/meminfo 2>/dev/null)
    MF=$(awk '/^MemFree:/{print $2; exit}' /proc/meminfo 2>/dev/null)
    MB=$(awk '/^Buffers:/{print $2; exit}' /proc/meminfo 2>/dev/null)
    MC=$(awk '/^Cached:/{print $2; exit}' /proc/meminfo 2>/dev/null)
    [ -z "$MT" ] && MT=0
    if [ -n "$MA" ]; then AVAIL=$MA; else AVAIL=$(( ${MF:-0} + ${MB:-0} + ${MC:-0} )); fi
    USED=$((MT-AVAIL)); [ "$USED" -lt 0 ] && USED=0
    MPCT=0; [ "$MT" -gt 0 ] && MPCT=$((USED*100/MT))

    # ---- 存储：/data 可用空间 ----
    DF=$(df -k /data 2>/dev/null | awk 'NR==2{print $2, $3, $4, $5}')
    DT=$(echo "$DF" | awk '{print $1}'); DU=$(echo "$DF" | awk '{print $2}')
    DA=$(echo "$DF" | awk '{print $3}'); DP=$(echo "$DF" | awk '{print $4}')
    [ -z "$DT" ] && DT=0; [ -z "$DU" ] && DU=0; [ -z "$DA" ] && DA=0; [ -z "$DP" ] && DP='-'

    # ---- 系统信息 ----
    KERNEL=$(uname -r 2>/dev/null)
    ARCH=$(uname -m 2>/dev/null)
    UP_S=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
    [ -z "$UP_S" ] && UP_S=0
    UPD=$((UP_S/86400)); UPH=$(( (UP_S%86400)/3600 )); UPM=$(( (UP_S%3600)/60 ))
    UPTIME="${UPD}天 ${UPH}小时 ${UPM}分"
    TEMP=''; for z in /sys/class/thermal/thermal_zone*/temp; do
      [ -f "$z" ] && { v=$(cat "$z" 2>/dev/null); if [ -n "$v" ]; then
        if [ "$v" -ge 1000 ] 2>/dev/null; then TEMP=$((v/1000)); else TEMP=$v; fi; break; fi; }
    done
    # 数值字段不加引号，字符串走 json_escape
    echo "{\"ok\":true,\"cpu\":$CPU,\"load\":\"$(json_escape "$LOAD")\",\"mem_total\":$MT,\"mem_used\":$USED,\"mem_pct\":$MPCT,\"disk_total\":$DT,\"disk_used\":$DU,\"disk_avail\":$DA,\"disk_pct\":\"$(json_escape "$DP")\",\"kernel\":\"$(json_escape "$KERNEL")\",\"arch\":\"$(json_escape "$ARCH")\",\"uptime\":\"$(json_escape "$UPTIME")\",\"temp\":\"$(json_escape "$TEMP")\"}"
    ;;

  cleancache)
    FREED=0
    # 只清理明确的临时/缓存目标，绝不碰 /data/*.env、/data/backup、分区镜像
    for f in /tmp/native_first_client.log /tmp/music_queue /tmp/music_queue.idx \
             /tmp/xiaoai_cgi_kv.\* /tmp/_music_plist.\*; do
      if [ -f "$f" ]; then SZ=$(wc -c < "$f" 2>/dev/null); : > "$f" 2>/dev/null && FREED=$((FREED+SZ)); fi
    done
    # 截断（不清零 inode）比删除安全，避免正在写的文件句柄失效
    [ -f /data/interrupt_guard.log ] && { SZ=$(wc -c < /data/interrupt_guard.log 2>/dev/null); : > /data/interrupt_guard.log 2>/dev/null && FREED=$((FREED+SZ)); }
    # 可选：释放内核页缓存（需 root；失败不影响主流程）
    [ -w /proc/sys/vm/drop_caches ] && sync && echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
    json_ok "已清理缓存，释放约 $((FREED/1024)) KB"
    ;;

  *)
    json_fail "未知操作: $ACTION"
    ;;
esac

cgi_cleanup
