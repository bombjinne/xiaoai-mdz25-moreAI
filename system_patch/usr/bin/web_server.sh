#!/bin/sh
# ============================================================
# Web 配置面板守护启动器
# 用静态 busybox（Debian 1.37，自带 httpd + CGI）服务 /www
#   - 静态文件：/www/index.html、/www/assets/
#   - CGI：/www/cgi-bin/*.sh（原生支持 POST，环境变量标准）
# 用法： web_server.sh [端口]      默认 8080
# 停止： kill $(cat /tmp/webui.pid)
# ============================================================
PORT="${1:-${WEBUI_PORT:-8080}}"
ROOT="${WEBUI_ROOT:-/www}"
BB=/usr/bin/busybox-web

[ -x "$BB" ] || { echo "缺少 $BB"; exit 1; }
[ -f "$ROOT/index.html" ] || { echo "缺少 $ROOT/index.html"; exit 1; }

# CGI 子进程会继承这里的 PATH，务必含真实系统的工具目录
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

exec "$BB" httpd -f -p "$PORT" -h "$ROOT"
