#!/bin/sh
# ============================================================================
# interrupt_guard.sh —— 大模型 TTS 播报「语音打断」守卫
# 放到音箱 /data/interrupt_guard.sh，chmod +x，开机自启见文档
#
# 原理（复用项目 aivs_guard 的思想，不引入 KWS、不需要新录音通道）：
#   1) LLM 播报期间，用户喊「小爱同学，闭嘴」会产生一个【新的原生 dialog】，
#      其 ASR 文本会写进 AIVS 日志 —— 守卫 tail 这个日志、匹配关键词。
#   2) 命中关键词且当前确实在播报 → 立即停止播放：
#      - kill 本地 TTS 播放进程（dirac_aplay / aplay，设备端 ettsc 路线）
#      - ubus mediaplayer stop（原生 mediaplayer 队列 / 原生 TTS 兜底路线）
#      - 清 busy 标记（如客户端有写）
#   3) 播报过程中原生家电控制仍照常（AEC 回声消除），本守卫只认停止词，不误伤。
#
# 配置（写在 /data/native_first.env，由 Web 面板「语音播报」页保存）：
#   INTERRUPT_ENABLED=1                    # 1 开启打断守卫；0 关闭
#   INTERRUPT_KEYWORDS='闭嘴|别说了|停止'    # 明文关键词（用户可读），| 分隔
#   INTERRUPT_KEYWORDS_U='\u95ed\u5634|...' # 同一批词的 \uXXXX 转义（前端生成，匹配日志用）
#   INTERRUPT_LOG=/data/aivs.log           # 要监听的 ASR 日志；留空则自动探测
#   INTERRUPT_BUSY_FILE=/data/.llm_busy    # LLM 播报中标记文件；留空则不检查
#   INTERRUPT_DEBUG=0                      # 1 写详细审计日志
#
# 用法：
#   sh interrupt_guard.sh start     # 后台启动（daemon）
#   sh interrupt_guard.sh stop      # 停止守卫
#   sh interrupt_guard.sh status    # 查看运行状态
#   sh interrupt_guard.sh run       # 前台运行（调试用）
#   sh interrupt_guard.sh selftest  # 自测：验证关键词匹配逻辑（无需音箱）
#   sh interrupt_guard.sh once LINE # 对单行文本测一次匹配（调试用）
# ============================================================================

CFG="${INTERRUPT_CFG:-/data/native_first.env}"
BASE_DIR=/data
PID_FILE="$BASE_DIR/.interrupt_guard.pid"
AUDIT_LOG="$BASE_DIR/interrupt_guard.log"
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)

# ---------- 配置读取（${VAR:-默认}，兼容被注释/缺失） ----------
load_cfg(){
  [ -f "$CFG" ] || return 0
  # 逐行读 KEY=VALUE，跳过注释；用 . 引入前先只挑出我们需要的键，避免执行任意内容
  for k in INTERRUPT_ENABLED INTERRUPT_KEYWORDS INTERRUPT_KEYWORDS_U \
           INTERRUPT_LOG INTERRUPT_BUSY_FILE INTERRUPT_DEBUG; do
    v=$(sed -n 's/^[[:space:]]*'"$k"'=\(.*\)$/\1/p' "$CFG" | tail -1)
    # 去掉包裹引号
    v=$(printf '%s' "$v" | sed 's/^["'"'"']//; s/["'"'"']$//')
    case "$k" in
      INTERRUPT_ENABLED) INTERRUPT_ENABLED="$v" ;;
      INTERRUPT_KEYWORDS) INTERRUPT_KEYWORDS="$v" ;;
      INTERRUPT_KEYWORDS_U) INTERRUPT_KEYWORDS_U="$v" ;;
      INTERRUPT_LOG) INTERRUPT_LOG="$v" ;;
      INTERRUPT_BUSY_FILE) INTERRUPT_BUSY_FILE="$v" ;;
      INTERRUPT_DEBUG) INTERRUPT_DEBUG="$v" ;;
    esac
  done
}

INTERRUPT_ENABLED="${INTERRUPT_ENABLED:-1}"
INTERRUPT_KEYWORDS="${INTERRUPT_KEYWORDS:-闭嘴|别说了|停止|停一下|闭嘴吧|住嘴|别讲|不要说|安静}"
INTERRUPT_KEYWORDS_U="${INTERRUPT_KEYWORDS_U:-}"
INTERRUPT_LOG="${INTERRUPT_LOG:-}"
INTERRUPT_BUSY_FILE="${INTERRUPT_BUSY_FILE:-$BASE_DIR/.llm_busy}"
INTERRUPT_DEBUG="${INTERRUPT_DEBUG:-0}"
load_cfg

logline(){
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$AUDIT_LOG" 2>/dev/null
}
dbg(){ [ "$INTERRUPT_DEBUG" = "1" ] && logline "DBG $*"; return 0; }

# ---------- 关键词匹配：一行文本是否命中停止词 ----------
# 同时匹配明文与 \uXXXX 转义两种形式；用 grep -F 逐词比对，避免正则误伤
match_line(){
  line="$1"
  [ -z "$line" ] && return 1
  # 明文匹配
  if [ -n "$INTERRUPT_KEYWORDS" ]; then
    printf '%s' "$INTERRUPT_KEYWORDS" | tr '|' '\n' | while IFS= read -r w; do
      [ -z "$w" ] && continue
      if printf '%s' "$line" | grep -Fq -- "$w"; then exit 0; fi
    done
    # 注意：子 shell 的 exit 0 只退出 while，需借状态文件传递结果（见下）
  fi
  return 1
}

# 用一个统一函数返回 0=命中 1=未命中（规避 while 子 shell 返回值丢失）
HIT_FLAG="$BASE_DIR/.interrupt_hit.$$"
hit_word(){
  : > "$HIT_FLAG"
  line="$1"
  # 明文词
  OLDIFS=$IFS; IFS='|'
  for w in $INTERRUPT_KEYWORDS; do
    IFS=$OLDIFS
    [ -z "$w" ] && { IFS='|'; continue; }
    printf '%s' "$line" | grep -Fq -- "$w" && { echo "$w" > "$HIT_FLAG"; IFS=$OLDIFS; return 0; }
    IFS='|'
  done
  IFS=$OLDIFS
  # \uXXXX 转义词（日志里中文常以字面 \uXXXX 出现）
  if [ -n "$INTERRUPT_KEYWORDS_U" ]; then
    OLDIFS=$IFS; IFS='|'
    for w in $INTERRUPT_KEYWORDS_U; do
      IFS=$OLDIFS
      [ -z "$w" ] && { IFS='|'; continue; }
      printf '%s' "$line" | grep -Fq -- "$w" && { echo "$w" > "$HIT_FLAG"; IFS=$OLDIFS; return 0; }
      IFS='|'
    done
    IFS=$OLDIFS
  fi
  return 1
}

# ---------- 判断当前是否正在 LLM 播报 ----------
is_speaking(){
  # 优先看 busy 标记文件（客户端若写）
  if [ -n "$INTERRUPT_BUSY_FILE" ] && [ -f "$INTERRUPT_BUSY_FILE" ]; then
    return 0
  fi
  # 兜底：本地 TTS 播放进程在跑（dirac_aplay / aplay）
  if ps 2>/dev/null | grep -E 'dirac_aplay|[a]play' | grep -v grep >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# ---------- 停止播放（组合拳） ----------
stop_playback(){
  word="$1"
  logline "HIT 命中停止词[$word] → 停止播报"
  # 1) 杀本地 TTS 播放进程（设备端 ettsc / dirac 路线）
  pkill -f dirac_aplay 2>/dev/null || true
  pkill -x aplay 2>/dev/null || true
  # BusyBox 可能无 pkill，再用 ps+kill 兜底
  ps 2>/dev/null | grep -E '[d]irac_aplay|[a]play' | awk '{print $1}' | while read -r pid; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
  done
  # 2) 停原生 mediaplayer 队列 / 原生 TTS 兜底
  if command -v ubus >/dev/null 2>&1; then
    ubus -t 1 call mediaplayer player_play_operation '{"action":"stop"}' >/dev/null 2>&1 || true
  fi
  # 3) 清 busy 标记
  [ -n "$INTERRUPT_BUSY_FILE" ] && rm -f "$INTERRUPT_BUSY_FILE" 2>/dev/null
  logline "STOP 已发送停止指令"
}

# ---------- 主循环：tail 日志 ----------
find_log(){
  [ -n "$INTERRUPT_LOG" ] && [ -f "$INTERRUPT_LOG" ] && { echo "$INTERRUPT_LOG"; return; }
  # 常见 AIVS / mibrain 日志候选，按存在性自动选
  for f in /data/aivs.log /data/mibrain.log /tmp/aivs.log /data/log/aivs.log \
           /data/xiaoai.log /tmp/mibrain.log; do
    [ -f "$f" ] && { echo "$f"; return; }
  done
  echo ""
}

run_guard(){
  [ "$INTERRUPT_ENABLED" = "1" ] || { logline "守卫配置为关闭，退出"; return 0; }
  LOG=$(find_log)
  if [ -z "$LOG" ]; then
    logline "未找到可监听的 ASR 日志（INTERRUPT_LOG 未指定且自动探测失败）"
    echo "未找到日志。请设置 INTERRUPT_LOG 指向包含 ASR 文本的日志文件。"
    return 1
  fi
  logline "守卫启动，监听日志: $LOG；关键词: $INTERRUPT_KEYWORDS"
  last_hit_ts=0
  # tail -F 兼容：-F 优先，退回 -f；按行读整个日志（从尾部开始）
  TAIL_BIN=""
  command -v tail >/dev/null 2>&1 && TAIL_BIN=tail
  [ -z "$TAIL_BIN" ] && { logline "无 tail 命令"; return 1; }
  tail -n 0 -F "$LOG" 2>/dev/null | while IFS= read -r line; do
    [ -z "$line" ] && continue
    dbg "LINE $line"
    if hit_word "$line"; then
      WORD=$(cat "$HIT_FLAG" 2>/dev/null)
      rm -f "$HIT_FLAG" 2>/dev/null
      # 1.5 秒内去抖，避免同一句话被重复处理
      now=$(date +%s 2>/dev/null || echo 0)
      if [ $((now - last_hit_ts)) -ge 2 ]; then
        if is_speaking; then
          stop_playback "$WORD"
          last_hit_ts=$now
        else
          dbg "命中[$WORD]但当前未在播报，忽略"
        fi
      fi
    fi
  done
}

# ---------- 自测（无需音箱） ----------
selftest(){
  echo "=== interrupt_guard 关键词匹配自测 ==="
  echo "明文关键词: $INTERRUPT_KEYWORDS"
  echo "转义关键词: ${INTERRUPT_KEYWORDS_U:-（未配置，仅测明文）}"
  echo
  ok=0; fail=0
  check(){ # $1=文本 $2=期望(0命中/1不命中)
    if hit_word "$1"; then got=0; else got=1; fi
    if [ "$got" = "$2" ]; then
      echo "  PASS  期望=$2 实际=$got  < $1"; ok=$((ok+1))
    else
      echo "  FAIL  期望=$2 实际=$got  < $1"; fail=$((fail+1))
    fi
    rm -f "$HIT_FLAG" 2>/dev/null
  }
  check "用户说: 闭嘴" 0
  check "用户说: 别说了别说了" 0
  check "用户说: 停一下" 0
  check "识别结果：小爱同学，停止" 0
  check '\u95ed\u5634' 0  # \uXXXX 转义（若有配置）
  check "用户说: 今天天气怎么样" 1
  check "播放周杰伦的晴天" 1
  check "" 1
  echo
  echo "结果: PASS=$ok FAIL=$fail"
  [ "$fail" -eq 0 ]
}

case "${1:-run}" in
  start)
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
      echo "守卫已在运行 (PID $(cat "$PID_FILE"))"; exit 0
    fi
    "$0" run >/dev/null 2>&1 &
    echo $! > "$PID_FILE"
    echo "守卫已启动 (PID $!)"
    ;;
  stop)
    if [ -f "$PID_FILE" ]; then
      kill "$(cat "$PID_FILE")" 2>/dev/null; rm -f "$PID_FILE"; echo "守卫已停止"
    else echo "守卫未运行"; fi
    ;;
  status)
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
      echo "运行中 (PID $(cat "$PID_FILE"))"; echo "日志: $(find_log)"; echo "关键词: $INTERRUPT_KEYWORDS"
    else echo "未运行"; fi
    ;;
  run) run_guard ;;
  once) hit_word "${2:-}"; echo "命中词: $(cat "$HIT_FLAG" 2>/dev/null || echo 无)"; rm -f "$HIT_FLAG" ;;
  selftest) selftest ;;
  *) echo "用法: $0 {start|stop|status|run|selftest|once <文本>}" ;;
esac
