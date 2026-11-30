#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""小爱音箱 S12A —— 一键恢复 initramfs Shell + WiFi + SSH（A 方案）

做的事：
  1. 自动找串口（优先 CH340/CP210/USB-SERIAL）
  2. 从当前毫秒开始狂发回车抢占 U-Boot 的 bootdelay
  3. 改 bootargs 为 rdinit=/bin/sh → imgread kernel → bootm
  4. 等 `/#` 出现后，按 boot_steps 顺序下发初始化命令
     （挂 proc/sys → 建设备节点 → 挂 squashfs → 装 WiFi 驱动 → 连 WiFi
       → 配静态 IP → 写公钥 → 起 dropbear）
  5. 从 PC 侧 SSH 自检，直到登录成功

用法：
  python restore_ssh.py                 # 用 wifi.conf 里的配置，串口自动选
  python restore_ssh.py --port COM3
  python restore_ssh.py --ssid MyWiFi --psk 12345678 --ip 192.168.31.49
  python restore_ssh.py --list          # 只列串口

配置优先级：命令行 > tools/wifi.conf > 内置默认值
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "s12a_uboot.py")
STEPS_SRC = os.path.join(HERE, "boot_steps")
STEPS_RUN = os.path.join(HERE, "_run_steps")
CONF_PATH = os.path.join(HERE, "wifi.conf")
UBOOT_LOG = os.path.join(HERE, "restore_%s.log" % time.strftime("%Y%m%d_%H%M%S"))

DEFAULTS = {
    "ssid": "YOUR_WIFI_SSID",
    "psk": "YOUR_WIFI_PASSWORD",
    "ip": "192.168.31.49",
    "mask": "255.255.255.0",
    "gw": "192.168.31.1",
    "key": os.path.join(os.path.expanduser("~"), ".ssh", "id_rsa"),
    "port": "",
}


def load_conf():
    cfg = dict(DEFAULTS)
    if os.path.isfile(CONF_PATH):
        with open(CONF_PATH, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                cfg[k.strip()] = v.strip()
    return cfg


def save_conf(cfg):
    with open(CONF_PATH, "w", encoding="utf-8") as f:
        f.write("# 小爱 S12A 一键恢复配置（改这里，不用改脚本）\n")
        for k in ("ssid", "psk", "ip", "mask", "gw", "port", "key"):
            f.write("%s=%s\n" % (k, cfg.get(k, "")))


# ---------------------------------------------------------------- 串口
def pick_port(explicit=""):
    try:
        from serial.tools import list_ports
    except ImportError:
        print("[!] 没有 pyserial：pip install pyserial")
        return ""
    ports = list(list_ports.comports())
    if not ports:
        return ""
    if explicit:
        for p in ports:
            if p.device.upper() == explicit.upper():
                return p.device
        print("[!] 指定的 %s 不在本机串口列表里，可用：%s"
              % (explicit, ", ".join(p.device for p in ports)))
    for kw in ("CH340", "CH341", "CP210", "USB-SERIAL", "USB SERIAL", "FT232"):
        for p in ports:
            if kw in (p.description or "").upper():
                return p.device
    return ports[0].device


def list_ports_cli():
    from serial.tools import list_ports
    rows = list(list_ports.comports())
    if not rows:
        print("没有检测到任何串口")
        return 1
    for p in rows:
        print("%-8s %s  [%s]" % (p.device, p.description, p.hwid))
    return 0


# ---------------------------------------------------------------- 密钥
def ensure_key(path):
    pub = path + ".pub"
    if not os.path.isfile(path) or not os.path.isfile(pub):
        print(">>> 生成新的 SSH 密钥：%s" % path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        subprocess.run(["ssh-keygen", "-t", "rsa", "-b", "2048",
                        "-f", path, "-N", "", "-C", "xiaoai-s12a"],
                       check=False, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if not os.path.isfile(pub):
        raise SystemExit("密钥生成失败：%s 不存在" % pub)
    with open(pub, "r", encoding="utf-8") as f:
        return f.read().strip()


def key_chunks(pub, width=120):
    return [pub[i:i + width] for i in range(0, len(pub), width)]


# ---------------------------------------------------------------- 步骤
def sq(s):
    """单引号包裹，供设备端 ash 使用。"""
    return "'" + s.replace("'", "'\\''") + "'"


def build_steps(cfg, pub):
    if not os.path.isdir(STEPS_SRC):
        raise SystemExit("找不到步骤目录：%s" % STEPS_SRC)
    if os.path.isdir(STEPS_RUN):
        shutil.rmtree(STEPS_RUN)
    os.makedirs(STEPS_RUN)

    dynamic = {"10_wpaconf.txt", "12_ip.txt", "17_dropbear.txt"}
    dynamic |= {"%02d_key.txt" % i for i in range(13, 17)}

    for name in sorted(os.listdir(STEPS_SRC)):
        if not name.endswith(".txt") or name in dynamic:
            continue
        shutil.copy2(os.path.join(STEPS_SRC, name), os.path.join(STEPS_RUN, name))

    def put(name, cmd):
        with open(os.path.join(STEPS_RUN, name), "w", encoding="utf-8") as f:
            f.write(cmd + "\n")

    put("10_wpaconf.txt",
        "{ echo 'ctrl_interface=/var/run/wpa_supplicant'; echo 'update_config=1'; "
        "/mnt/usr/sbin/wpa_passphrase %s %s; } > /tmp/wpa.conf; "
        "echo CONF=$?; wc -c /tmp/wpa.conf"
        % (sq(cfg["ssid"]), sq(cfg["psk"])))

    put("11_wpaconn.txt",
        "/mnt/usr/sbin/wpa_supplicant -B -Dnl80211 -i wlan0 -c /tmp/wpa.conf; "
        "sleep 6; /mnt/usr/sbin/iw dev wlan0 link | head -4")

    put("12_ip.txt",
        "/mnt/sbin/ifconfig wlan0 %s netmask %s up; "
        "/mnt/sbin/route add default gw %s; echo IP=$?; "
        "/mnt/sbin/ifconfig wlan0 | grep inet"
        % (cfg["ip"], cfg["mask"], cfg["gw"]))

    parts = key_chunks(pub)
    for i, part in enumerate(parts):
        name = "%02d_key.txt" % (13 + i)
        if i == 0:
            put(name, "mkdir -p /etc/dropbear; echo -n %s > /etc/dropbear/authorized_keys"
                % sq(part))
        else:
            put(name, "echo -n %s >> /etc/dropbear/authorized_keys" % sq(part))

    put("17_dropbear.txt",
        "mkdir -p /root/.ssh; cp /etc/dropbear/authorized_keys /root/.ssh/authorized_keys; "
        "chmod 700 /etc/dropbear /root/.ssh; chmod 600 /root/.ssh/authorized_keys; "
        "wc -c /etc/dropbear/authorized_keys; "
        "killall dropbear 2>/dev/null; sleep 1; "
        "/mnt/usr/sbin/dropbear -F -E -R -p 22 > /tmp/db.log 2>&1 & "
        "sleep 3; ps | grep dropbear | grep -v grep; echo DROPBEAR_UP")

    return STEPS_RUN, len(parts)


# ---------------------------------------------------------------- 主流程
def grab_and_boot(port, steps, timeout):
    cmd = [sys.executable, TOOL, "--port", port, "--bootstrap",
           "--steps", steps, "--cmd-timeout", str(timeout),
           "--log", UBOOT_LOG]
    print("\n>>> " + " ".join(cmd) + "\n")
    print("=" * 64)
    print("  现在请：1) 给音箱断电   2) 停 3 秒   3) 插上电")
    print("  （脚本已在持续发回车抢占 U-Boot，180 秒内有效，之后别动键盘）")
    print("=" * 64 + "\n")
    rc = subprocess.run(cmd).returncode
    return rc == 0


def ssh_check(cfg, tries=15, gap=4):
    key = cfg["key"]
    base = ["ssh", "-i", key,
            "-o", "HostKeyAlgorithms=+ssh-rsa",
            "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=6",
            "-o", "BatchMode=yes"]
    for i in range(1, tries + 1):
        r = subprocess.run(base + ["root@" + cfg["ip"], "id; uname -m"],
                           capture_output=True, text=True)
        if r.returncode == 0:
            print("  [%d/%d] SSH OK" % (i, tries))
            print((r.stdout or "").strip())
            return True
        print("  [%d/%d] 还没通（%s）" % (i, tries, (r.stderr or "").strip()[:60]))
        time.sleep(gap)
    return False


def main():
    ap = argparse.ArgumentParser(description="小爱 S12A 一键恢复 shell+WiFi+SSH")
    ap.add_argument("--port", help="串口名，默认自动识别")
    ap.add_argument("--ssid")
    ap.add_argument("--psk")
    ap.add_argument("--ip")
    ap.add_argument("--gw")
    ap.add_argument("--key", help="SSH 私钥路径")
    ap.add_argument("--cmd-timeout", type=float, default=25.0)
    ap.add_argument("--skip-verify", action="store_true", help="不下发完就跳过 SSH 自检")
    ap.add_argument("--dry-run", action="store_true", help="只生成步骤文件，不碰串口")
    ap.add_argument("--list", action="store_true", help="列串口")
    args = ap.parse_args()

    if args.list:
        return list_ports_cli()

    cfg = load_conf()
    for k in ("ssid", "psk", "ip", "gw", "key"):
        v = getattr(args, k, None)
        if v:
            cfg[k] = v
    if args.port:
        cfg["port"] = args.port

    port = pick_port(cfg.get("port", ""))
    if not port and not args.dry_run:
        print("[!] 找不到串口。插好 USB-TTL 后运行：python restore_ssh.py --list")
        return 2
    cfg["port"] = port

    print("=" * 64)
    print("  小爱音箱 S12A 一键恢复")
    print("  串口 : %s" % (port or "(dry-run 未选)"))
    print("  WiFi : %s" % cfg["ssid"])
    print("  设备IP: %s   网关: %s" % (cfg["ip"], cfg["gw"]))
    print("  密钥 : %s" % cfg["key"])
    print("=" * 64)

    pub = ensure_key(cfg["key"])
    print(">>> 公钥指纹长度 %d 字节，分 %d 段写入"
          % (len(pub), len(key_chunks(pub))))

    steps, nseg = build_steps(cfg, pub)
    if os.path.isdir(STEPS_SRC):
        pass
    save_conf(cfg)
    print(">>> 步骤文件已生成：%s（%d 个）"
          % (steps, len([x for x in os.listdir(steps) if x.endswith(".txt")])))

    if args.dry_run:
        for n in sorted(os.listdir(steps)):
            print("\n--- %s" % n)
            with open(os.path.join(steps, n), "r", encoding="utf-8") as f:
                print(f.read().strip()[:220])
        return 0

    if not grab_and_boot(port, steps, args.cmd_timeout):
        print("\n[×] U-Boot 没抢到或启动失败。看日志：%s" % UBOOT_LOG)
        print("    常见原因：上电太早（脚本还没开始发回车）/ 串口被别的软件占用。")
        return 4

    print("\n>>> 串口阶段完成，开始 SSH 自检（最多 60 秒）")
    ok = True if args.skip_verify else ssh_check(cfg)

    print("\n" + "=" * 64)
    if ok:
        print("  [√] 全部就绪")
        print("  SSH : ssh -i %s root@%s" % (cfg["key"], cfg["ip"]))
        print("  快捷: bash tools/xssh.sh \"命令\"")
    else:
        print("  [!] WiFi 连上了但 SSH 没通，通常是 IP 冲突或 dropbear 没起。")
        print("      看 dropbear 日志：ssh 不通就只能回串口：")
        print("      python tools/s12a_uboot.py --port %s --sh \"cat /tmp/db.log\"" % port)
    print("  串口日志：%s" % UBOOT_LOG)
    print("=" * 64)
    return 0 if ok else 5


if __name__ == "__main__":
    sys.exit(main())
