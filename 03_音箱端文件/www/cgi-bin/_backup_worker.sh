#!/bin/sh
# 备份任务后台 worker —— 由 api_backup.sh 以 sh worker.sh <parts> 方式启动
# 参数：$1 = all 或逗号分隔的分区名
# 环境变量：BACKUP_DIR PROGRESS RESULT（由调用方 export）

PARTS="$1"
SH_UTIL=""
command -v nanddump >/dev/null 2>&1 && SH_UTIL=nanddump

do_one(){
  p="$1"
  case "$p" in
    mtd[0-9]*) num="${p#mtd}"; dev="/dev/$p"; label="$p" ;;
    *)
      num=$(awk -v n="$p" '$0 ~ ("\"" n "\""){ sub(/:/,"",$1); print $1; exit }' /proc/mtd 2>/dev/null)
      [ -z "$num" ] && { echo "FAIL $p 未找到分区" >> "$RESULT"; return 1; }
      dev="/dev/$num"; label="$p"
      ;;
  esac
  # 部分分区的字符设备节点缺失（mtd0 就没有），按 sysfs 的 90:(2N) 现建
  if [ ! -c "$dev" ]; then
    kv=$(cat "/sys/class/mtd/mtd$num/dev" 2>/dev/null)
    if [ -n "$kv" ]; then
      mknod "$dev" c "${kv%%:*}" "${kv##*:}" 2>/dev/null
      chmod 600 "$dev" 2>/dev/null
    fi
  fi
  [ -c "$dev" ] || { echo "FAIL $label 设备节点 $dev 不存在" >> "$RESULT"; echo "DONE $label" >> "$PROGRESS"; return 1; }
  out="$BACKUP_DIR/${label}_$(date +%Y%m%d_%H%M%S).img"
  echo "START $label -> $out" >> "$PROGRESS"
  ok=1
  if [ "$SH_UTIL" = "nanddump" ]; then
    nanddump -f "$out" "$dev" >>"$PROGRESS" 2>&1 || ok=0
  else
    dd if="$dev" of="$out" bs=64k >>"$PROGRESS" 2>&1 || ok=0
  fi
  if [ "$ok" -eq 1 ] && [ -s "$out" ]; then
    sha256sum "$out" > "$out.sha256" 2>/dev/null
    echo "OK $label $(wc -c < "$out") bytes" >> "$RESULT"
  else
    rm -f "$out" 2>/dev/null
    echo "FAIL $label 备份失败" >> "$RESULT"
  fi
  echo "DONE $label" >> "$PROGRESS"
}

: > "$PROGRESS"
: > "$RESULT"

if [ "$PARTS" = "all" ]; then
  awk '/^mtd[0-9]+:/{for(i=1;i<=NF;i++) if($i ~ /^"/){gsub(/"/,"",$i); print $i; break}}' /proc/mtd 2>/dev/null | while read -r name; do
    do_one "$name"
  done
else
  printf '%s\n' "$PARTS" | tr ',' '\n' | while read -r name; do
    [ -n "$name" ] && do_one "$name"
  done
fi

echo "ALLDONE" >> "$PROGRESS"
