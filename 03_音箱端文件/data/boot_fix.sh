#!/bin/sh
# ============================================================
# /data/boot_fix.sh —— 重启后一键恢复改造状态
#
# 背景：rootfs 是只读 squashfs，下面这些改动都靠 bind mount 生效，
#       重启即失效。/data 是 ubifs 持久的，所以文件都留在这里。
#
# 用法（重启后、能 SSH 进来时）：
#   sh /data/boot_fix.sh
#
# 做四件事：
#   1. /data/www 覆盖 /www          —— 用我们上传的新面板
#   2. /data/console/shadow 覆盖 /etc/shadow —— 密码可改、可登录
#   3. pam_unix.so 覆盖 libmico-pam.so       —— 绕开小米 mico 私有认证
#   4. 重启 8080 httpd
# ============================================================
set -u

log(){ echo "[boot_fix] $*"; }

# 1) 面板
if [ -f /data/www/index.html ]; then
  mount --bind /data/www /www 2>/dev/null && log "面板已切换到 /data/www"
else
  log "跳过面板：/data/www/index.html 不存在"
fi

# 2) 密码文件
if [ -f /data/console/shadow ]; then
  mount --bind /data/console/shadow /etc/shadow 2>/dev/null && log "shadow 已挂载（密码可用）"
else
  log "跳过 shadow：/data/console/shadow 不存在"
fi

# 3) PAM 认证链：把小米私有模块顶成 pam_unix
if [ -f /lib/security/pam_unix.so ]; then
  mount --bind /lib/security/pam_unix.so /lib/security/libmico-pam.so 2>/dev/null \
    && log "PAM 已修正（密码认证可用）"
fi

# 4) 重启 web
if [ -x /etc/init.d/webui ]; then
  /etc/init.d/webui restart >/dev/null 2>&1
  sleep 1
  log "httpd 已重启"
fi

log "完成。访问 http://$(hostname -i 2>/dev/null || echo 192.168.31.49):8080/"
