#!/bin/bash
# 小爱 S12A 便捷 SSH
#  - 自动带上老 dropbear 需要的 ssh-rsa 兼容参数
#  - 自动把 system 分区的工具目录塞进远端 PATH（ifconfig/ip/iw/wpa_supplicant 都在 /mnt 下）
# 用法： bash xssh.sh "命令"
DEV_IP="${XIAOAI_IP:-192.168.31.49}"
KEY="${XIAOAI_KEY:-$HOME/.ssh/id_rsa}"

REMOTE='export PATH=/mnt/sbin:/mnt/usr/sbin:/mnt/bin:/mnt/usr/bin:/bin:/sbin:/usr/bin:/usr/sbin:$PATH; export LD_LIBRARY_PATH=/mnt/lib:/mnt/usr/lib; '

MSYS_NO_PATHCONV=1 ssh \
  -i "$KEY" \
  -o HostKeyAlgorithms=+ssh-rsa \
  -o PubkeyAcceptedAlgorithms=+ssh-rsa \
  -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile=/dev/null \
  -o LogLevel=ERROR \
  -o ConnectTimeout=10 \
  root@"$DEV_IP" "$REMOTE$*"
