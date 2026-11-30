#!/bin/sh
# ============================================================
# CGI 公共库 —— BusyBox ash / 无外部依赖
# 被其他 cgi-bin 脚本 source，不单独执行
# ============================================================

DATA_DIR="${DATA_DIR:-/data}"
KV_FILE="${KV_FILE:-/tmp/xiaoai_cgi_kv.$$}"

# ---- HTTP 响应头 ----
json_header(){
  echo "Content-Type: application/json; charset=utf-8"
  echo "Cache-Control: no-store, no-cache, must-revalidate"
  echo "Pragma: no-cache"
  echo
}
html_header(){
  echo "Content-Type: text/html; charset=utf-8"
  echo
}

# ---- JSON 字符串转义（配置值场景够用：反斜杠、引号、控制符）----
json_escape(){
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\r//g' -e 's/\t/\\t/g' | tr -d '\n'
}
json_ok(){   echo "{\"ok\":true,\"msg\":\"$(json_escape "$1")\"}"; }
json_fail(){ echo "{\"ok\":false,\"msg\":\"$(json_escape "$1")\"}"; }

# ---- URL 解码：用 awk 实现（BusyBox awk 无 strtonum）----
url_decode(){
  awk '
  function h2d(h,   i,c,n){ n=0; for(i=1;i<=length(h);i++){ c=toupper(substr(h,i,1)); n=n*16+index("0123456789ABCDEF",c)-1 } return n }
  {
    s=$0; r=""; i=1
    while(i<=length(s)){
      c=substr(s,i,1)
      if(c=="+"){ r=r " "; i++; continue }
      if(c=="%" && i+2<=length(s)){ r=r sprintf("%c",h2d(substr(s,i+1,2))); i+=3; continue }
      r=r c; i++
    }
    print r
  }'
}

# ---- 读取 POST body ----
read_post_body(){
  local len="${CONTENT_LENGTH:-0}"
  case "$len" in ''|*[!0-9]*) return 0;; esac
  [ "$len" -gt 0 ] || return 0
  dd bs=1 count="$len" 2>/dev/null
}

# ---- 解析请求参数（GET + POST 合并）到 KV_FILE，每行 key<TAB>value ----
# 解码并扁平化：多行值（提示词等含换行）用空格连接成单行，避免 KV_FILE 按行截断
decode_flat(){
  printf '%s' "$1" | url_decode | awk 'BEGIN{ORS=""} NR>1{printf " "} {gsub(/\r/,""); gsub(/\t/," "); printf "%s", $0}' | sed 's/[[:space:]]*$//'
}

parse_params(){
  : > "$KV_FILE"
  # GET：QUERY_STRING（含 action）
  # 注意：printf 末尾必须带 \n，否则最后一段无换行时 dash/ash 的 while read 不会进入循环体
  if [ -n "${QUERY_STRING:-}" ]; then
    printf '%s\n' "$QUERY_STRING" | tr '&' '\n' | while IFS='=' read -r k v; do
      [ -z "$k" ] && continue
      k=$(decode_flat "$k"); v=$(decode_flat "$v")
      printf '%s\t%s\n' "$k" "$v"
    done >> "$KV_FILE"
  fi
  # POST：application/x-www-form-urlencoded
  if [ "${REQUEST_METHOD:-GET}" = "POST" ]; then
    BODY=$(read_post_body)
    [ -n "$BODY" ] && printf '%s\n' "$BODY" | tr '&' '\n' | while IFS='=' read -r k v; do
      [ -z "$k" ] && continue
      k=$(decode_flat "$k"); v=$(decode_flat "$v")
      printf '%s\t%s\n' "$k" "$v"
    done >> "$KV_FILE"
  fi
}

# ---- 取参数值 ----
get_param(){
  [ -f "$KV_FILE" ] || return 0
  awk -F'\t' -v k="$1" '$1==k{ sub(/^[^\t]*\t/,""); print; exit }' "$KV_FILE"
}

# ---- 清理 ----
cgi_cleanup(){ rm -f "$KV_FILE" 2>/dev/null; }

# ---- 读取 env 文件为 JSON 键值对（不含外层花括号）----
env_pairs(){
  local f="$1"
  [ -f "$f" ] || return 0
  awk -F= '
  /^[[:space:]]*#/ { next }
  /^[[:space:]]*$/ { next }
  {
    line=$0
    p=index(line,"="); if(p==0) next
    k=substr(line,1,p-1); v=substr(line,p+1)
    gsub(/^[[:space:]]+|[[:space:]]+$/,"",k)
    gsub(/^[[:space:]]+|[[:space:]]+$/,"",v)
    gsub(/\\/,"\\\\",v); gsub(/"/,"\\\"",v)
    printf "%s\"%s\":\"%s\"", (n++?",":""), k, v
  }' "$f"
}

# ---- 合并多个 env 文件的 JSON 键值对（自动处理逗号分隔）----
env_pairs_merged(){
  local first=1 part
  local f
  for f in "$@"; do
    part=$(env_pairs "$f")
    [ -z "$part" ] && continue
    if [ "$first" -eq 1 ]; then printf '%s' "$part"; first=0
    else printf ',%s' "$part"; fi
  done
}

# ---- 写入 env 文件：保留注释与未涉及的键，更新已提交的键 ----
# 用法：set_env_file <目标文件> <KV文件（过滤后的键值）>
set_env_file(){
  local target="$1" kv="$2"
  [ -f "$target" ] || : > "$target"
  awk -F'\t' '
  NR==FNR {
    if($1!="" && $1!="action" && $1!="target") kv[$1]=$2
    next
  }
  {
    line=$0
    t=line; sub(/^[[:space:]]*#[[:space:]]*/,"",t)
    out=""; hit=0
    for(k in kv){
      if(kv[k]=="__DONE__") continue
      # 匹配 "key=" 或注释掉的 "# key="
      if(index(t,k"=")==1 || index(line,k"=")==1){
        out=k"="kv[k]; kv[k]="__DONE__"; hit=1; break
      }
    }
    if(hit) print out; else print line
  }
  END { for(k in kv) if(kv[k]!="__DONE__" && k!="action" && k!="target") print k"="kv[k] }
  ' "$kv" "$target" > "$target.tmp.$$" && mv "$target.tmp.$$" "$target"
}
