#!/bin/sh
# ============================================================
# api_llm.sh —— 测试 OpenAI 兼容接口连通性
#   POST  base=...&key=...&model=...
# ============================================================
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SELF_DIR/common.sh"

json_header
parse_params

BASE=$(get_param base)
KEY=$(get_param key)
MODEL=$(get_param model)
[ -n "$BASE" ] && [ -n "$KEY" ] || { json_fail "请先填写 API Base 和 Key"; cgi_cleanup; exit 0; }
[ -n "$MODEL" ] || MODEL="agnes-3.0-flash"

URL="${BASE%/}/chat/completions"
PAYLOAD="{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":5}"

RESP=$(curl -sS --max-time 20 -X POST "$URL" \
  -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" \
  -d "$PAYLOAD" 2>&1)

case "$RESP" in
  *'"choices"'*)
    json_ok "连接成功，模型 $MODEL 可用"
    ;;
  *'"error"'*)
    MSG=$(printf '%s' "$RESP" | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
    json_fail "接口返回错误：${MSG:-鉴权失败或模型名有误}"
    ;;
  *)
    json_fail "连接失败：$(printf '%s' "$RESP" | cut -c1-100)"
    ;;
esac

cgi_cleanup
