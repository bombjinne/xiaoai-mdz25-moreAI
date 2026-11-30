#!/bin/sh
# ============================================================
# api_backup.sh —— 分区备份 / 下载 / 恢复（严格安全约束）
#   GET  ?action=list              列出 MTD 分区 + 当前根分区 + 已有备份 + 空间
#   POST ?action=backup&part=all|system0|...   后台备份到 /data/backup/
#   GET  ?action=progress          查看备份进度
#   POST ?action=restore&file=...&target=...&confirm=...   恢复（仅备用分区 + 二次确认）
#   POST ?action=delete&file=...   删除某个备份文件
#
# 安全底线（遵循项目 owner-maintenance 手册）：
#   1. 严禁写当前正在运行的根分区 —— 只允许恢复到“备用”分区
#   2. system1 有已知坏块，必须用 mtd -f write，不用 dd of=/dev/mtdblockN
#   3. 恢复必须带 confirm=<目标分区名> 二次确认
#   4. 备份只从 /dev/mtdN 读取，不改动任何分区
# ============================================================
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SELF_DIR/common.sh"

parse_params

ACTION=$(get_param action)
# download / download_part 走二进制流，不能输出 JSON header；其余 action 输出 JSON header
case "$ACTION" in
  download|download_part) ;;
  *) json_header ;;
esac
BACKUP_DIR="${BACKUP_DIR:-/data/backup}"
PROGRESS="/tmp/xiaoai_backup_progress"
RESULT="/tmp/xiaoai_backup_result"

# 分区名/mtd号 -> "num name size"
resolve_part(){
  local p="$1" dir num="" name size
  case "$p" in
    mtd[0-9]*) num=${p#mtd} ;;
    *)
      for dir in /sys/class/mtd/mtd[0-9]*; do
        [ -d "$dir" ] || continue
        case "$(basename "$dir")" in *ro) continue;; esac
        if [ "$(cat "$dir/name" 2>/dev/null)" = "$p" ]; then
          num=$(basename "$dir"); num=${num#mtd}; break
        fi
      done ;;
  esac
  case "$num" in ''|*[!0-9]*) return 1;; esac
  name=$(cat "/sys/class/mtd/mtd$num/name" 2>/dev/null)
  size=$(cat "/sys/class/mtd/mtd$num/size" 2>/dev/null)
  printf '%s %s %s\n' "$num" "$name" "$size"
}

# 有些分区的字符设备节点缺失（mtd0 就没有），必须按 sysfs 的 90:(2N) 现建
ensure_mtd_node(){
  local num="$1" dev kv
  dev="/dev/mtd$num"
  [ -c "$dev" ] && return 0
  kv=$(cat "/sys/class/mtd/mtd$num/dev" 2>/dev/null)
  [ -n "$kv" ] || return 1
  mknod "$dev" c "${kv%%:*}" "${kv##*:}" 2>/dev/null
  chmod 600 "$dev" 2>/dev/null
  [ -c "$dev" ]
}

# ---------- 工具函数 ----------
# 当前根分区 -> system0 / system1 / unknown
current_root(){
  local m
  m=$(mount 2>/dev/null | grep ' on / ' | head -1)
  case "$m" in
    *mtdblock4*|*squashfs*rootfs*system0*) echo system0 ;;
    *mtdblock5*) echo system1 ;;
    *)
      # 退化：读根设备
      local r
      r=$(cat /proc/cmdline 2>/dev/null | tr ' ' '\n' | grep '^root=' | head -1)
      case "$r" in *mtdblock4*) echo system0;; *mtdblock5*) echo system1;; *) echo unknown;; esac
      ;;
  esac
}

# 列出分区：name size(字节，十进制) bad(坏块数)，输出 JSON 数组片段
# 优先 sysfs（十进制字节，权威）；无 sysfs 时退化解析 /proc/mtd（十六进制）
list_mtd(){
  local dir num name size er bad out="" n=0 kv
  for dir in /sys/class/mtd/mtd[0-9]*; do
    [ -d "$dir" ] || continue
    num=$(basename "$dir"); num=${num#mtd}
    case "$num" in ''|*[!0-9]*) continue;; esac   # 跳过 mtdNro 这类只读镜像设备
    name=$(cat "$dir/name" 2>/dev/null)
    size=$(cat "$dir/size" 2>/dev/null)
    er=$(cat "$dir/erasesize" 2>/dev/null)
    bad=$(cat "$dir/bad_blocks" 2>/dev/null)
    case "$size" in ''|*[!0-9]*) size=0;; esac
    case "$er"   in ''|*[!0-9]*) er=0;;   esac
    case "$bad"  in ''|*[!0-9]*) bad=0;;  esac
    [ -n "$out" ] && out="$out,"
    out="$out{\"num\":\"mtd$num\",\"name\":\"$(json_escape "$name")\",\"size\":$size,\"erasesize\":$er,\"bad\":$bad}"
    n=$((n+1))
  done
  if [ "$n" -eq 0 ]; then
    # 退化：/proc/mtd 的 size 是十六进制字符串，转十进制
    while read -r dev hexsz hext name; do
      case "$dev" in mtd[0-9]*:) ;; *) continue;; esac
      num=${dev%:}; num=${num#mtd}
      size=$((0x$hexsz)); er=$((0x$hext))
      name=$(printf '%s' "$name" | tr -d '"')
      [ -n "$out" ] && out="$out,"
      out="$out{\"num\":\"mtd$num\",\"name\":\"$(json_escape "$name")\",\"size\":$size,\"erasesize\":$er,\"bad\":0}"
      n=$((n+1))
    done <<EOF
$(cat /proc/mtd 2>/dev/null | grep '^mtd')
EOF
  fi
  printf '%s' "$out"
}

# 列出已有备份文件 -> JSON 数组片段
# 注意：BusyBox 的 ls 不支持 --time-style，这里只用 wc/ls 基本字段，避免把报错文本当成文件
list_backups(){
  [ -d "$BACKUP_DIR" ] || return 0
  local first=1 f base size mt
  for f in "$BACKUP_DIR"/*; do
    [ -f "$f" ] || continue
    case "$f" in *.sha256) continue ;; esac
    base=$(basename "$f")
    size=$(wc -c < "$f" 2>/dev/null)
    case "$size" in ''|*[!0-9]*) size=0 ;; esac
    mt=$(ls -l "$f" 2>/dev/null | awk '{print $6" "$7" "$8}')
    [ $first -eq 1 ] || printf ','
    first=0
    printf '{"file":"%s","size":%s,"date":"%s"}' "$(json_escape "$base")" "$size" "$(json_escape "$mt")"
  done
}

# /data 剩余空间（MB）
free_mb(){
  df -m /data 2>/dev/null | awk 'NR==2{print $4}'
}
# /tmp 剩余空间（MB，tmpfs 走内存，容量通常比 /data 大得多）
tmp_free_mb(){
  df -m /tmp 2>/dev/null | awk 'NR==2{print $4}'
}

case "$ACTION" in
  list)
    ROOT=$(current_root)
    MTDS=$(list_mtd)
    BACKUPS=$(list_backups)
    FREE=$(free_mb)
    TMPFREE=$(tmp_free_mb)
    [ -n "$FREE" ] || FREE=0
    [ -n "$TMPFREE" ] || TMPFREE=0
    # 是否已安装备份工具
    TOOL=""
    command -v nanddump >/dev/null 2>&1 && TOOL="nanddump"
    command -v mtd >/dev/null 2>&1 && { [ -n "$TOOL" ] && TOOL="$TOOL mtd" || TOOL="mtd"; }
    [ -n "$TOOL" ] || TOOL="none"
    echo "{\"ok\":true,\"root\":\"$ROOT\",\"parts\":[$MTDS],\"backups\":[$BACKUPS],\"free_mb\":$FREE,\"tmp_free_mb\":$TMPFREE,\"tools\":\"$TOOL\",\"backup_dir\":\"$BACKUP_DIR\"}"
    ;;

  backup)
    PART=$(get_param part)
    [ -n "$PART" ] || { json_fail "缺少分区参数"; cgi_cleanup; exit 0; }
    mkdir -p "$BACKUP_DIR" 2>/dev/null
    # 空间预检：/data 只有 ~16MB 可用，直接往这里备份 32MB 分区必然写爆
    NEED=0
    if [ "$PART" = "all" ]; then
      for d in /sys/class/mtd/mtd[0-9]*; do
        [ -d "$d" ] || continue
        case "$(basename "$d")" in *ro) continue;; esac
        s=$(cat "$d/size" 2>/dev/null)
        case "$s" in ''|*[!0-9]*) continue;; esac
        NEED=$((NEED + s))
      done
    else
      for p in $(printf '%s' "$PART" | tr ',' ' '); do
        s=$(resolve_part "$p" | awk '{print $3}')
        case "$s" in ''|*[!0-9]*) continue;; esac
        NEED=$((NEED + s))
      done
    fi
    FREE_B=$(df -k "$BACKUP_DIR" 2>/dev/null | awk 'NR==2{print $4 * 1024}')
    case "$FREE_B" in ''|*[!0-9]*) FREE_B=0;; esac
    if [ "$FREE_B" -lt $((NEED + 1048576)) ]; then
      NEED_MB=$((NEED / 1048576)); FREE_MB2=$((FREE_B / 1048576))
      json_fail "空间不足：需要约 ${NEED_MB}MB，$BACKUP_DIR 只剩 ${FREE_MB2}MB。请改用「下载到电脑」（直传、不占设备空间），或只备份小分区。"
      cgi_cleanup; exit 0
    fi
    # 后台执行独立 worker，避免 CGI 超时与复杂子 shell 语法
    BACKUP_DIR="$BACKUP_DIR" PROGRESS="$PROGRESS" RESULT="$RESULT" \
      sh "$SELF_DIR/_backup_worker.sh" "$PART" >/dev/null 2>&1 &
    json_ok "备份任务已启动，请查看进度"
    ;;

  download_part)
    # 直接把分区数据流式发给浏览器：不落盘、不占 /data，32MB 分区也不怕空间不足
    PART=$(get_param part)
    set -- $(resolve_part "$PART")
    NUM="$1"; PNAME="$2"; PSIZE="$3"
    [ -n "$NUM" ] || { echo "Content-Type: text/plain"; echo; echo "Invalid part: $PART"; cgi_cleanup; exit 0; }
    ensure_mtd_node "$NUM" || { echo "Content-Type: text/plain"; echo; echo "Cannot create /dev/mtd$NUM"; cgi_cleanup; exit 0; }
    FN="mtd${NUM}_${PNAME}_$(date +%Y%m%d_%H%M%S).img"
    echo "Content-Type: application/octet-stream"
    echo "Content-Disposition: attachment; filename=\"$FN\""
    case "$PSIZE" in ''|*[!0-9]*) ;; *) echo "Content-Length: $PSIZE";; esac
    echo "Cache-Control: no-store"
    echo
    # noerror,sync：遇到 ECC 坏页也继续读、用零填充，保证文件长度与分区一致（不会静默截断）
    dd if="/dev/mtd$NUM" bs=65536 conv=noerror,sync 2>/dev/null
    ;;

  progress)
    P=""; R=""
    [ -f "$PROGRESS" ] && P=$(tail -n 20 "$PROGRESS" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | awk '{printf "%s\\n",$0}')
    [ -f "$RESULT" ] && R=$(tail -n 20 "$RESULT" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | awk '{printf "%s\\n",$0}')
    RUNNING="no"; grep -q 'ALLDONE' "$PROGRESS" 2>/dev/null || RUNNING="yes"
    echo "{\"ok\":true,\"running\":\"$RUNNING\",\"progress\":\"$P\",\"result\":\"$R\"}"
    ;;

  restore)
    FILE=$(get_param file)
    TARGET=$(get_param target)
    CONFIRM=$(get_param confirm)
    # 安全校验 1：二次确认
    [ "$CONFIRM" = "$TARGET" ] || { json_fail "确认文字不匹配，已取消"; cgi_cleanup; exit 0; }
    # 安全校验 2：目标必须是合法系统分区
    case "$TARGET" in
      system0|system1|boot0|boot1) ;;
      *) json_fail "只允许恢复 boot0/boot1/system0/system1"; cgi_cleanup; exit 0 ;;
    esac
    # 安全校验 3：严禁写当前运行的根分区
    ROOT=$(current_root)
    if [ "$TARGET" = "$ROOT" ]; then
      json_fail "拒绝恢复：[$TARGET] 是当前正在运行的系统分区！请切到另一套系统后再恢复。"
      cgi_cleanup; exit 0
    fi
    # 安全校验 4：备份文件必须存在于备份目录（防路径穿越）
    case "$FILE" in */*|*..*) json_fail "非法文件名"; cgi_cleanup; exit 0;; esac
    IMG="$BACKUP_DIR/$FILE"
    [ -f "$IMG" ] || { json_fail "备份文件不存在"; cgi_cleanup; exit 0; }
    # 校验哈希（若存在）
    if [ -f "$IMG.sha256" ]; then
      sha256sum -c "$IMG.sha256" >/dev/null 2>&1 || { json_fail "SHA256 校验失败，拒绝恢复"; cgi_cleanup; exit 0; }
    fi
    command -v mtd >/dev/null 2>&1 || { json_fail "未找到 mtd 工具，无法安全恢复"; cgi_cleanup; exit 0; }
    # 后台执行 mtd -f write（手册指定，应对坏块）
    LOG=/tmp/xiaoai_restore_$(date +%s).log
    ( mtd -f write "$IMG" "$TARGET" >"$LOG" 2>&1; echo "exit=$?" >>"$LOG" ) >/dev/null 2>&1 &
    json_ok "已启动恢复到备用分区 [$TARGET]，请切到该系统验证；日志: $LOG"
    ;;

  delete)
    FILE=$(get_param file)
    case "$FILE" in */*|*..*) json_fail "非法文件名"; cgi_cleanup; exit 0;; esac
    rm -f "$BACKUP_DIR/$FILE" "$BACKUP_DIR/$FILE.sha256" 2>/dev/null
    json_ok "已删除"
    ;;

  download)
    # 流式下载备份文件（备份目录不在 web 根下，需经 CGI 转发）
    FILE=$(get_param file)
    case "$FILE" in */*|*..*) echo "Invalid file"; cgi_cleanup; exit 0;; esac
    IMG="$BACKUP_DIR/$FILE"
    [ -f "$IMG" ] || { echo "File not found"; cgi_cleanup; exit 0; }
    # 注意：此处不能再用 json_header（由 common 的 parse 前的 header 决定），手动输出二进制
    echo "Content-Type: application/octet-stream"
    echo "Content-Disposition: attachment; filename=\"$FILE\""
    echo "Content-Length: $(wc -c < "$IMG")"
    echo
    cat "$IMG"
    ;;

  *)
    json_fail "未知操作: $ACTION"
    ;;
esac

cgi_cleanup
