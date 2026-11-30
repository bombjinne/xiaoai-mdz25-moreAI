#!/bin/sh
# ============================================================
# /data/init.sh —— 小爱音箱 MDZ-25-DA 改造开机自启脚本
#
# 设计来源：open-xiaoai / xiaomi_ai_llm 的 "rc.local 一行钩子 +
#           /data/init.sh 承载全部逻辑" 方案。
#           rootfs 里只留一行：
#             [ -f /data/init.sh ] && sh /data/init.sh >/dev/null 2>&1 &
#           以后改任何东西都只改 /data/init.sh，不再重刷固件。
#
# 幂等：重复执行安全，已挂载的会自动跳过。
# 日志：/data/init.log（持久，重启不清）
# 手动执行：sh /data/init.sh
# ============================================================

LOG=/data/init.log
[ -f "$LOG" ] && [ "$(wc -c <"$LOG" 2>/dev/null)" -gt 262144 ] && mv -f "$LOG" "$LOG.1"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >>"$LOG"; }

# root 密码的 SHA-512 crypt 哈希（可选）
#   留空 = 不改密码，只靠 SSH 公钥登录（推荐）
#   要设置时自行生成：openssl passwd -6 '你的密码'
ROOT_HASH="${ROOT_HASH:-}"

# 等系统把 /data 挂好、网络起来（开机早期 rc.local 可能比 wireless 早）
i=0
while [ $i -lt 30 ]; do
    [ -d /data ] && [ -x /sbin/procd ] && break
    sleep 1
    i=$((i + 1))
done

already() {                       # already <target> <source>
    awk -v t="$1" -v s="$2" '$2==t && $1==s {f=1} END{exit !f}' /proc/mounts 2>/dev/null
}
bind1() {                         # bind1 <source> <target> <说明>
    src="$1"; dst="$2"; desc="$3"
    [ -e "$src" ] || { log "跳过 $desc：$src 不存在"; return 1; }
    [ -e "$dst" ] || { log "跳过 $desc：$dst 不存在"; return 1; }
    already "$dst" "$src" && { log "$desc 已是目标状态"; return 0; }
    mkdir -p "$dst" 2>/dev/null
    if mount --bind "$src" "$dst" 2>>"$LOG"; then
        log "$desc 已挂载（$src -> $dst）"
        return 0
    fi
    log "失败 $desc（$src -> $dst），见上行 errno"
    return 1
}

log "===== init.sh 开始 ====="

# ---------- 1. Web 面板：用 /data/www 覆盖只读的 /www ----------
bind1 /data/www /www "Web面板"

# ---------- 2. root 密码：/data/console/shadow 覆盖 /etc/shadow ----------
mkdir -p /data/console
if [ ! -s /data/console/shadow ]; then
    cp -f /etc/shadow /data/console/shadow 2>/dev/null && log "已从原厂 shadow 初始化"
fi
if [ -s /data/console/shadow ]; then
    if [ -n "$ROOT_HASH" ] && ! grep -qF "root:${ROOT_HASH}:" /data/console/shadow; then
        { printf 'root:%s:18128:0:99999:7:::\n' "$ROOT_HASH"
          grep -v '^root:' /data/console/shadow
        } >/tmp/.shadow.new 2>/dev/null &&
        cat /tmp/.shadow.new >/data/console/shadow &&
        log "已写入 root 密码哈希"
        rm -f /tmp/.shadow.new
    fi
    chmod 600 /data/console/shadow 2>/dev/null
    bind1 /data/console/shadow /etc/shadow "root密码"
fi

# ---------- 3. PAM：用 pam_unix 顶掉小米私有 libmico-pam ----------
# 原厂 common-auth 首条是 libmico-pam.so + 魔法文件 /tmp/mico_pam_magic.data，
# 导致 /etc/shadow 从头到尾不被读取。只换 pam.d 配置无效，必须换 .so 本体。
if [ -f /lib/security/pam_unix.so ]; then
    bind1 /lib/security/pam_unix.so /lib/security/libmico-pam.so "PAM认证链"
else
    log "跳过 PAM：/lib/security/pam_unix.so 不存在"
fi

# ---------- 4. SSH 公钥（原厂 S45sshen 已做，这里兜底） ----------
mkdir -p /data/dropbear
[ -s /data/dropbear/authorized_keys ] || \
    cp -f /etc/dropbear/authorized_keys /data/dropbear/authorized_keys 2>/dev/null
bind1 /data/dropbear/authorized_keys /etc/dropbear/authorized_keys "SSH公钥"

# ---------- 5. 权限修正（/data 上的可执行位可能被 scp 抹掉） ----------
chmod +x /data/*.sh /data/cgi-bin/*.sh 2>/dev/null
chmod +x /data/www/cgi-bin/*.sh 2>/dev/null
chmod +x /data/ettsc /data/bin/ettsc /data/music/*.sh 2>/dev/null

# ---------- 6. 重启 8080 httpd，让它用上新面板 ----------
if [ -f /data/www/index.html ]; then
    pkill -f 'busybox-web httpd' 2>/dev/null
    sleep 1
    if [ -x /etc/init.d/webui ]; then
        /etc/init.d/webui restart >>"$LOG" 2>&1
    else
        /usr/bin/busybox-web httpd -f -p 8080 -h /www >>"$LOG" 2>&1 &
    fi
    sleep 1
    if ps 2>/dev/null | grep -v grep | grep -q 'httpd'; then
        log "httpd 已启动"
    else
        log "警告：httpd 未起来"
    fi
fi

# ---------- 8. 对话客户端（存在才启动，参考 open-xiaoai 的 START_DELAY） ----------
if [ -f /data/native_first_client.sh ]; then
    if ps 2>/dev/null | grep -v grep | grep -q 'native_first_client'; then
        log "对话客户端已在运行"
    else
        log "对话客户端存在，延迟 20s 启动"
        ( sleep 20
          [ -f /data/native_first.env ] && . /data/native_first.env >/dev/null 2>&1
          sh /data/native_first_client.sh >/tmp/native_first_client.log 2>&1
        ) &
    fi
fi

# ---------- 9. 后台看护：日志裁剪 + 关键进程守护 ----------
# /tmp 是 tmpfs（121MB 内存），/data 只有 24MB；日志不清迟早写满
OLD_PID=$(cat /tmp/log_guard.pid 2>/dev/null)
if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
    log "日志/进程看护已在运行（pid $OLD_PID）"
else
    (
      while true; do
        sh /data/log_guard.sh >/dev/null 2>&1
        if ! ps 2>/dev/null | grep -v grep | grep -q 'httpd'; then
          /etc/init.d/webui restart >/dev/null 2>&1
        fi
        # 点歌已并入对话客户端，原先这里拉起的 music_voice.sh 已下线；
        # 改为看护客户端本体，它挂了（内存紧张被 OOM）能自己回来。
        if [ -f /data/native_first_client.sh ] && ! ps 2>/dev/null | grep -v grep | grep -q 'native_first_client.sh'; then
          start-stop-daemon -S -b -q -x /bin/sh -p /tmp/nf_client.pid -m -- /data/native_first_client.sh >/dev/null 2>&1
          log "看护：对话客户端已重新拉起"
        fi
        sleep 600
      done
    ) >/dev/null 2>&1 &
    echo $! > /tmp/log_guard.pid
    log "日志/进程看护已启动（10 分钟一轮）"
fi

log "===== init.sh 结束 ====="
exit 0
