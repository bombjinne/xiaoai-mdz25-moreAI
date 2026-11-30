#!/bin/sh
# ============================================================
# 部署 Web 配置面板到小爱音箱 MDZ-25-DA
# 用法（在电脑上）：scp -r web/* root@音箱IP:/data/www/   然后音箱上执行本脚本
# 或本脚本直接从 /data/www 目录复制文件到位并启动 httpd
# ============================================================
set -e
WWW=/data/www

echo "[部署] 检查目录 $WWW"
[ -d "$WWW" ] || { echo "未找到 $WWW，请先把 web/ 目录整个上传到音箱的 /data/www"; exit 1; }

echo "[部署] 设置 CGI 可执行权限"
chmod +x "$WWW"/cgi-bin/*.sh 2>/dev/null || true
chmod +x /data/music.sh 2>/dev/null || true

echo "[部署] 确认配置文件存在"
[ -f /data/native_first.env ] || : > /data/native_first.env
[ -f /data/music.env ] || : > /data/music.env

echo "[部署] 停止旧的 httpd"
kill $(cat /tmp/web_httpd.pid 2>/dev/null) 2>/dev/null || true
pkill -f 'httpd.*-p 8080' 2>/dev/null || true

echo "[部署] 启动 httpd（端口 8080）"
httpd -f -h "$WWW" -p 8080 >/tmp/web_httpd.log 2>&1 &
echo $! > /tmp/web_httpd.pid
sleep 1

echo "[部署] 自检"
if wget -q -O - http://127.0.0.1:8080/cgi-bin/api_config.sh?action=ping 2>/dev/null | grep -q '"ok":true'; then
  echo "  ✓ CGI 正常"
else
  echo "  ✗ CGI 未响应，查看日志: cat /tmp/web_httpd.log"
fi
echo "完成。浏览器访问 http://音箱IP:8080/"
