#!/bin/sh
# ============================================================
# log_guard.sh —— 日志体积守卫
#   /tmp 是 tmpfs（吃内存，121MB），/data 只有 24MB（已用 6.4MB）
#   不清的话日志迟早写满：写满 /data 会让面板、脚本全部失效
#   用法：sh /data/log_guard.sh          # 手动跑一次
#        init.sh 已内置每 10 分钟自动跑一次
# ============================================================
GUARD_LOG=/data/log_guard.log

trim(){
  f="$1"; cap="$2"
  [ -f "$f" ] || return 0
  sz=$(wc -c < "$f" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) return 0;; esac
  [ "$sz" -gt "$cap" ] || return 0
  t=/tmp/.trim.$$
  # 尾部截断：保留 inode，正在追加写的进程不会断
  tail -c "$cap" "$f" > "$t" 2>/dev/null && cat "$t" > "$f" 2>/dev/null
  rm -f "$t" 2>/dev/null
  echo "[$(date '+%m-%d %H:%M:%S')] trim $(basename "$f") ${sz}B -> ${cap}B" >> "$GUARD_LOG"
}

# /tmp 里的普通日志：单个 1MB
for f in /tmp/*.log; do
  [ -f "$f" ] || continue
  trim "$f" 1048576
done

# 对话/语音类日志：单个 512KB
for f in /data/*.log; do
  [ -f "$f" ] || continue
  case "$f" in
    */log_guard.log|*/chat_history.log) continue ;;
  esac
  trim "$f" 524288
done

# 对话归档是功能数据，给大一点（2MB）
trim /data/chat_history.log 2097152

# 系统日志目录
for f in /data/log/*.log /data/log/messages; do
  [ -f "$f" ] || continue
  trim "$f" 1048576
done

# 原生命令流（会被 mico 追加）：4MB
trim /tmp/mico_aivs_lab/instruction.log 4194304

# 音乐缓存：超过 2 天的删掉（酷我直链很快过期，缓存留着也没用）
[ -d /tmp/music_cache ] && find /tmp/music_cache -type f -mtime +2 -delete 2>/dev/null

# 守卫自己的日志：64KB
trim "$GUARD_LOG" 65536
