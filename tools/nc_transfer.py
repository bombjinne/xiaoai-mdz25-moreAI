#!/usr/bin/env python3
"""PC 端文件收发（与音箱 busybox nc 对接），带进度与 MD5 校验。

用法：
  python nc_transfer.py recv 9000 D:\\tmp\\system0.img     # 接收音箱发来的文件
  python nc_transfer.py send 9001 D:\\tmp\\system0_pad.img 192.168.31.49
"""
import hashlib
import os
import socket
import sys
import time


def human(n):
    for u in ("B", "KB", "MB", "GB"):
        if n < 1024:
            return "%.1f%s" % (n, u)
        n /= 1024.0
    return "%.1fTB" % n


def recv(port, out_path):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", port))
    srv.listen(1)
    print("监听 0.0.0.0:%d  等待音箱连接 ..." % port)
    print("（若长时间无响应，检查 Windows 防火墙是否放行 python）")
    srv.settimeout(300)
    conn, addr = srv.accept()
    print("已连接: %s:%d" % addr)
    conn.settimeout(120)

    h = hashlib.md5()
    total = 0
    t0 = time.time()
    last = 0
    with open(out_path, "wb") as f:
        while True:
            try:
                chunk = conn.recv(65536)
            except socket.timeout:
                print("\n[超时] 60 秒无数据，可能音箱端已结束但未关闭连接")
                break
            if not chunk:
                break
            f.write(chunk)
            h.update(chunk)
            total += len(chunk)
            if time.time() - last > 1:
                last = time.time()
                rate = total / max(time.time() - t0, 0.001)
                print("\r接收 %s  %s/s" % (human(total), human(rate)), end="", flush=True)
    conn.close()
    srv.close()
    dt = time.time() - t0
    print("\n完成: %s  用时 %.1fs  平均 %s/s" % (human(total), dt, human(total / max(dt, 0.001))))
    print("MD5: %s" % h.hexdigest())
    print("文件: %s" % os.path.abspath(out_path))
    if total % 65536 != 0 and total > 0:
        print("[提示] 大小不是 64KB 整数倍，先与音箱端 md5sum 对比再使用")


def send(port, path, host):
    size = os.path.getsize(path)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    print("连接 %s:%d ..." % (host, port))
    s.connect((host, port))
    h = hashlib.md5()
    sent = 0
    t0 = time.time()
    with open(path, "rb") as f:
        while True:
            buf = f.read(65536)
            if not buf:
                break
            s.sendall(buf)
            h.update(buf)
            sent += len(buf)
            rate = sent / max(time.time() - t0, 0.001)
            print("\r发送 %s  %s/s" % (human(sent), human(rate)), end="", flush=True)
    s.shutdown(socket.SHUT_WR)
    s.close()
    print("\n完成: %s  用时 %.1fs" % (human(size), time.time() - t0))
    print("MD5: %s" % h.hexdigest())


if __name__ == "__main__":
    if len(sys.argv) < 4:
        print(__doc__)
        sys.exit(1)
    mode = sys.argv[1]
    if mode == "recv":
        recv(int(sys.argv[2]), sys.argv[3])
    elif mode == "send":
        send(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    else:
        print(__doc__)
