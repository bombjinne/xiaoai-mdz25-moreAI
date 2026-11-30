#!/bin/bash
# ============================================================
# 小爱 S12A 一键部署（从 PC 上传 03_音箱端文件/ 里的当前版本）
# 用法：在项目根目录执行   bash 03_音箱端文件/部署.sh
# 可选：XIAOAI_IP=192.168.31.49 bash 03_音箱端文件/部署.sh
# 说明：设备离线会直接退出，不会做半截上传。
# ============================================================
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/03_音箱端文件"
IP="${XIAOAI_IP:-192.168.31.49}"
KEY="${XIAOAI_KEY:-$HOME/.ssh/id_rsa}"
SSH_OPT="-i $KEY -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10"

echo "[1/5] 检查设备 $IP ..."
if ! ping -n 1 "$IP" >/dev/null 2>&1; then
  echo "  ✗ 设备离线，终止。等音箱上线后重试。"; exit 1
fi
# shellcheck disable=SC2086
if ! MSYS_NO_PATHCONV=1 ssh $SSH_OPT root@"$IP" 'echo ok' >/dev/null 2>&1; then
  echo "  ✗ SSH 连不上（密钥 $KEY），终止。"; exit 1
fi
echo "  ✓ 在线且 SSH 可用"

rpush(){ MSYS_NO_PATHCONV=1 ssh $SSH_OPT root@"$IP" "cat > '$2'" < "$1"; }
rsh(){ MSYS_NO_PATHCONV=1 ssh $SSH_OPT root@"$IP" "$1"; }

echo "[2/5] 上传 Web 面板到 /data/www ..."
rsh 'mkdir -p /data/www/assets /data/www/cgi-bin /data/backup /tmp/xiaoai_upload'
for f in index.html deploy.sh; do rpush "$SRC/www/$f" "/data/www/$f"; done
for f in app.js style.css; do
  rpush "$SRC/www/assets/$f" "/data/www/assets/$f"
  # 设备历史上有根目录副本，同步上传保持一致（httpd -h /data/www）
  rpush "$SRC/www/assets/$f" "/data/www/$f"
done
for f in "$SRC"/www/cgi-bin/*.sh; do
  b=$(basename "$f")
  rpush "$f" "/data/www/cgi-bin/$b"
done
# api_chat.sh 历史上有根目录副本
rpush "$SRC/www/cgi-bin/api_chat.sh" "/data/www/api_chat.sh"
echo "  ✓ 面板文件已上传"

echo "[3/5] 上传音箱端脚本与 ettsc 到 /data ..."
for f in music.sh music.env init.sh log_guard.sh interrupt_guard.sh boot_fix.sh memory.sh ettsc; do
  rpush "$SRC/data/$f" "/data/$f"
done
# 大模型客户端（已在设备上运行，随本脚本一并更新）
[ -f "$SRC/大模型客户端/native_first_client.sh" ] && \
  rpush "$SRC/大模型客户端/native_first_client.sh" "/data/native_first_client.sh" && \
  echo "  ✓ 大模型客户端已上传"
echo "  ✓ 音箱端文件已上传"

echo "[4/5] 设权限 + 语法自检 ..."
rsh 'chmod +x /data/www/cgi-bin/*.sh /data/www/*.sh /data/music.sh /data/init.sh /data/log_guard.sh /data/interrupt_guard.sh /data/boot_fix.sh /data/memory.sh /data/native_first_client.sh /data/ettsc /data/www/deploy.sh 2>/dev/null || true
for f in /data/music.sh /data/init.sh /data/memory.sh /data/native_first_client.sh /data/www/cgi-bin/*.sh; do sh -n "$f" 2>/dev/null || echo "语法错误: $f"; done
echo "  ✓ 权限与语法检查完成"'

echo "[5/5] 重启面板 httpd 并自检 ..."
rsh 'sh /data/www/deploy.sh 2>/dev/null | tail -6'

echo ""
echo "=== 部署完成 ==="
echo "面板地址： http://$IP:8080/"
echo ""
echo "说明："
echo "  · /etc/rc.local 钩子已固化，重启后 bind 挂载与客户端均自动恢复，无需手动 init.sh"
echo "  · 若更新了客户端脚本，需重启客户端生效：ssh 后执行"
echo "      kill \$(ps|grep -v grep|grep native_first_client|awk '{print \$1}') 2>/dev/null"
echo "      sh /data/native_first_client.sh >/tmp/native_first_client.log 2>&1 &"
echo "  · 改 /etc/rc.local 等 rootfs 内容才需要重新打包 + CH340 刷机"
echo "  · 大模型配置在设备 /data/native_first.env（不要把 Windows CRLF 带上去）"
