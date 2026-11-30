#!/bin/sh
# ============================================================
# api_chat.sh —— 对话记录查询（区分小爱原生 / 大模型）
#   GET ?action=list&limit=30&src=all|native|llm
#   GET ?action=raw&file=native|client|history&lines=80
#
# 数据来源：
#   原生实时：/tmp/mico_aivs_lab/instruction.log   小米原生识别/播报指令流（会被轮转，只在内存）
#   原生归档：/data/chat_history.log               本脚本把每轮增量落到 /data，持久、重启不丢
#   大模型   ：/tmp/native_first_client.log         native_first_client.sh 运行日志
#
# 判定规则：
#   同一 dialog_id 里出现 Nlp.StartAnswer → 这一轮是小爱原生回答
#   /tmp/native_first_client.log 里 LLM/QUERY 相关行 → 这一轮交给了大模型
# ============================================================
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SELF_DIR/common.sh"

json_header
parse_params

ACTION=$(get_param action)
LIMIT=$(get_param limit)
case "$LIMIT" in ''|*[!0-9]*) LIMIT=30;; esac
SRC=$(get_param src); [ -n "$SRC" ] || SRC=all
LINES=$(get_param lines)
case "$LINES" in ''|*[!0-9]*) LINES=80;; esac

NATIVE_LOG=/tmp/mico_aivs_lab/instruction.log
CLIENT_LOG=/tmp/native_first_client.log
HISTORY=/data/chat_history.log

# ---------- 从原生命令流里抽出“已结束的轮次”，增量归档 ----------
sync_native(){
  [ -s "$NATIVE_LOG" ] || return 0
  CUR=/tmp/chat_cur.$$
  tail -n 800 "$NATIVE_LOG" 2>/dev/null | awk '
  function jesc(s){ gsub(/\t/," ",s); gsub(/\r/,"",s); gsub(/\n/," ",s); return s }
  {
    line=$0
    if (match(line, /"dialog_id":"[^"]*"/)) did=substr(line, RSTART+13, RLENGTH-14)
    if (line ~ /"name":"RecognizeResult"/ && line ~ /"is_final":true/) {
      if (match(line, /"text":"[^"]*"/)) q=substr(line, RSTART+8, RLENGTH-9)
    }
    # 小爱的回答：SpeechSynthesizer/Speak 的 payload.text（一轮可能有多段，拼起来）
    if (line ~ /"namespace":"SpeechSynthesizer"/ && line ~ /"name":"Speak"/) {
      if (match(line, /"text":"[^"]*"/)) {
        t=substr(line, RSTART+8, RLENGTH-9)
        ans[did] = (ans[did]=="" ? t : ans[did] " " t)
      }
      answered[did]=1
    }
    if (line ~ /"name":"StartAnswer"/) answered[did]=1
    # 只认 Dialog/Finish 作为一轮结束（FinishAnswer / FinishSpeakStream 在它之前）
    if (line ~ /"name":"Finish"/ && line ~ /"namespace":"Dialog"/) {
      if (q != "") printf "native\t%s\t%s\t%s\t%s\n", did, (answered[did]?"1":"0"), jesc(q), jesc(ans[did])
      q=""; ans[did]=""; delete answered[did]
    }
  }
  END { if (q != "") printf "native\t%s\t%s\t%s\t%s\n", did, "0", jesc(q), jesc(ans[did]) }
  ' > "$CUR" 2>/dev/null

  if [ -s "$CUR" ]; then
    while IFS='	' read -r eng id ans q a; do
      [ -z "$id" ] && continue
      grep -q "	$id	" "$HISTORY" 2>/dev/null && continue
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%m-%d %H:%M')" "$eng" "$id" "$ans" "$q" "$a" >> "$HISTORY"
    done < "$CUR"
  fi
  rm -f "$CUR" 2>/dev/null
}

# ---------- 大模型轮次（客户端日志）----------
# 只抓真正的问答行，不再误抓 LLM_VOLUME / LLM_MASTER_* 等启动配置行。
# 真实格式：
#   [LLM-NATIVE] answer(...): 回答正文        → 回答
#   [LLM-NATIVE] direct → model=X text=问题   → 问题
#   [LLM] fallback → backend=X text=问题      → 问题
# 同一轮里 question 在前、answer 在后，按 order 配对输出。
chat_llm(){
  [ -s "$CLIENT_LOG" ] || return 0
  awk -v LIMIT="$LIMIT" '
  function jesc(s){ gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\t/," ",s); gsub(/\r/,"",s); return s }
  /\[LLM-NATIVE\] answer\(/ || /\[LLM\] answer\(/ {
    line=$0
    sub(/^.*answer\([^)]*\):[ \t]*/, "", line)
    gsub(/^[ \t]+|[ \t]+$/, "", line)
    if (line != "") {
      ans[++ac]=line
      tm=$1; gsub(/^\[|\]$/, "", tm); at[ac]=tm
    }
  }
  /\[LLM-NATIVE\] direct →/ || /\[LLM\] fallback →/ {
    line=$0
    sub(/^.*text=/, "", line)
    gsub(/^[ \t]+|[ \t]+$/, "", line)
    if (line != "") { qst[++qc]=line }
  }
  END {
    # 以回答为准输出；问题用最近的一条未配对问题近似对应；只输出最后 LIMIT 条
    start=1; if (ac>LIMIT) start=ac-LIMIT+1
    for (i=start; i<=ac; i++) {
      q=""
      if (qc>0) {
        qi=(qc>=ac)?(qc-ac+i):i
        if (qi>=1 && qi<=qc) q=qst[qi]
      }
      printf "%s{\"engine\":\"llm\",\"time\":\"%s\",\"id\":\"\",\"q\":\"%s\",\"a\":\"%s\",\"answered\":true}",
             (n++?",":""), at[i], jesc(q), jesc(ans[i])
    }
  }' "$CLIENT_LOG"
}

# ---------- 归档读成 JSON ----------
chat_history(){
  [ -s "$HISTORY" ] || return 0
  tail -n "$LIMIT" "$HISTORY" 2>/dev/null | awk -F'\t' '
  function jesc(s){ gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); return s }
  {
    t=$1; eng=$2; id=$3; ans=$4; q=$5
    if (want != "all" && eng != want) next
    printf "%s{\"engine\":\"%s\",\"time\":\"%s\",\"id\":\"%s\",\"q\":\"%s\",\"a\":\"%s\",\"answered\":%s}",
           (n++?",":""), jesc(eng), jesc(t), jesc(id),
           jesc(q), jesc($6), (ans=="1"?"true":"false")
  }' want="$SRC"
}

case "$ACTION" in
  list)
    sync_native
    N=""; L=""
    case "$SRC" in
      all|native) N=$(tail -n "$LIMIT" "$HISTORY" 2>/dev/null | awk -F'\t' '
        function jesc(s){ gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); return s }
        {
          printf "%s{\"engine\":\"%s\",\"time\":\"%s\",\"id\":\"%s\",\"q\":\"%s\",\"a\":\"%s\",\"answered\":%s}",
                 (n++?",":""), jesc($2), jesc($1), jesc($3), jesc($5), jesc($6), ($4=="1"?"true":"false")
        }') ;;
    esac
    case "$SRC" in
      all|llm) L=$(chat_llm) ;;
    esac
    ITEMS="$N"
    if [ -n "$L" ]; then [ -n "$ITEMS" ] && ITEMS="$ITEMS,$L" || ITEMS="$L"; fi

    CLIENT_RUNNING=0
    ps 2>/dev/null | grep -v grep | grep -q 'native_first_client' && CLIENT_RUNNING=1
    [ -s "$CLIENT_LOG" ] && CLIENT_RUNNING=1

    NOTES=""
    if [ "$CLIENT_RUNNING" = "0" ]; then
      NOTES="对话客户端未运行（/data/native_first_client.sh 未部署或未启动），所以现在所有回答都来自小爱原生链路；部署客户端后这里会出现 engine=llm 的记录。"
    fi
    if [ ! -s "$HISTORY" ] && [ ! -s "$NATIVE_LOG" ]; then
      NOTES="${NOTES}原生命令日志也不存在：设备可能刚重启，说一句话让小爱应答一次再来刷新。"
    fi

    echo "{\"ok\":true,\"src\":\"$(json_escape "$SRC")\",\"client_running\":$CLIENT_RUNNING,\"note\":\"$(json_escape "$NOTES")\",\"items\":[${ITEMS}]}"
    ;;

  raw)
    F=$(get_param file)
    case "$F" in
      client)  TARGET="$CLIENT_LOG" ;;
      history) TARGET="$HISTORY" ;;
      *)       TARGET="$NATIVE_LOG" ;;
    esac
    if [ -s "$TARGET" ]; then
      # 逐行 json_escape（处理反斜杠/引号/控制字符），再拼成合法 JSON 字符串。
      T=$(tail -n "$LINES" "$TARGET" 2>/dev/null | cut -c1-400 | while IFS= read -r _line || [ -n "$_line" ]; do
           printf '%s\\n' "$(json_escape "$_line")"
         done)
      echo "{\"ok\":true,\"file\":\"$(json_escape "$TARGET")\",\"text\":\"$T\"}"
    else
      echo "{\"ok\":false,\"msg\":\"$(json_escape "日志不存在：$TARGET")\"}"
    fi
    ;;

  clear)
    : > "$HISTORY" 2>/dev/null
    json_ok "对话归档已清空"
    ;;

  *)
    json_fail "未知操作: $ACTION"
    ;;
esac

cgi_cleanup
