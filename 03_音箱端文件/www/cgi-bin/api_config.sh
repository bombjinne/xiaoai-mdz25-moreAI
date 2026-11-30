#!/bin/sh
# ============================================================
# api_config.sh —— 配置读取 / 保存
#   GET  ?action=ping              联通性探测
#   GET  ?action=get               返回全部配置 JSON
#   POST ?action=set  target=...   更新指定 env 文件
# ============================================================
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SELF_DIR/common.sh"

json_header
parse_params

ACTION=$(get_param action)

# 重启对话客户端（若存在）
restart_client(){
  local pid
  [ -f /data/native_first_client.sh ] || return 0
  pid=$(cat /tmp/native_first.pid 2>/dev/null)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    sleep 1
  fi
  sh /data/native_first_client.sh >/tmp/native_first_client.log 2>&1 &
  echo $! > /tmp/native_first.pid
}

case "$ACTION" in
  ping)
    echo '{"ok":true}'
    ;;

  get)
    CFG=$(env_pairs_merged "/data/native_first.env" "/data/music.env")
    echo "{\"ok\":true,\"cfg\":{$CFG}}"
    ;;

  set)
    TARGET=$(get_param target)
    case "$TARGET" in
      native_first.env) F="/data/native_first.env"; NEED_RESTART=1 ;;
      music.env)        F="/data/music.env" ;;
      *) json_fail "未知的配置目标"; cgi_cleanup; exit 0 ;;
    esac
    if [ ! -f "$F" ]; then
      # 文件不存在时创建空文件，避免丢失
      : > "$F" 2>/dev/null || { json_fail "无法创建 $F"; cgi_cleanup; exit 0; }
    fi
    set_env_file "$F" "$KV_FILE"
    [ "$NEED_RESTART" = "1" ] && restart_client
    json_ok "配置已保存，客户端已重载"
    ;;

  *)
    json_fail "未知操作: $ACTION"
    ;;
esac

cgi_cleanup
