#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
S12A (MDZ-25-DA / 小米小爱音箱) 串口抢占 U-Boot，查看 / 切换启动槽位。

背景
----
U-Boot 里 `boot_part` 决定加载 boot0 还是 boot1 的内核。窗口极短
（日志里 "Hit Enter or space or Ctrl+C key to stop autoboot -- : 0"），
manual 上电后再敲回车基本抢不到。本脚本从上电前就在串口连续发 CR，
让 U-Boot 一进 tstc() 就立刻命中，从而停在 `s12#` 提示符。

用法
----
    python s12a_uboot.py --list
    python s12a_uboot.py --port COM3 --dump
    python s12a_uboot.py --port COM3 --set-boot0
    python s12a_uboot.py --port COM3 --set-boot0 --reboot

必须先关闭 PuTTY / MobaXterm / SSCOM 等占用该串口的程序。
"""

import argparse
import os
import re
import signal
import sys
import threading
import time

try:
    import serial
    from serial.tools import list_ports
except ImportError:
    sys.exit("缺少 pyserial，请先执行: python -m pip install pyserial")

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

PROMPT = "s12#"
BUF_LIMIT = 65536


class Console:
    """串口读写封装：后台线程持续收数据，前台按需发命令。"""

    def __init__(self, port, baud, log_path):
        self.ser = serial.Serial(port, baud, timeout=0.05)
        self._buf = ""
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self.log = open(log_path, "a", encoding="utf-8", buffering=1)
        self._thread = threading.Thread(target=self._reader, daemon=True)

    def _reader(self):
        while not self._stop.is_set():
            try:
                data = self.ser.read(4096)
            except Exception as exc:              # 串口被拔掉
                print(f"\n[串口读取结束] {exc}")
                return
            if not data:
                continue
            text = data.decode("utf-8", "replace")
            with self._lock:
                self._buf = (self._buf + text)[-BUF_LIMIT:]
                self.log.write(text)
            sys.stdout.write(text)
            sys.stdout.flush()

    def start(self):
        self._thread.start()

    def close(self):
        self._stop.set()
        try:
            self.ser.close()
        except Exception:
            pass
        try:
            self.log.close()
        except Exception:
            pass

    def snapshot(self):
        with self._lock:
            return self._buf

    def mark(self):
        with self._lock:
            return len(self._buf)

    def send(self, payload, chunk=64, delay=0.01):
        if isinstance(payload, str):
            payload = payload.encode("ascii", "replace")
        # CH340 之类的小 FIFO 适配器一次性灌长串会丢字节，必须分块
        for i in range(0, len(payload), chunk):
            self.ser.write(payload[i:i + chunk])
            self.ser.flush()
            if delay and i + chunk < len(payload):
                time.sleep(delay)

    def wait_new(self, mark, pattern, timeout):
        """等待 mark 位置之后出现 pattern。"""
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self._lock:
                buf = self._buf
                if mark > len(buf):        # 缓冲已被截断，从头算
                    mark = 0
                seg = buf[mark:]
            if pattern in seg:
                return True
            time.sleep(0.03)
        return False


def grab_uboot(con, timeout):
    """上电期间持续发 CR，抢 U-Boot 自动启动。"""
    print("=" * 62)
    print("现在给音箱断电 → 重新上电（脚本已经在敲回车，别先上电再敲）")
    print(f"最多等待 {timeout} 秒 …")
    print("=" * 62)
    deadline = time.time() + timeout
    shots = 0
    while time.time() < deadline:
        if PROMPT in con.snapshot():
            con.send("\r")                 # 干净地收回一行提示符
            time.sleep(0.25)
            print("\n\n>>> 已停在 U-Boot 提示符 s12#\n")
            return True
        con.send(b"\r")
        shots += 1
        time.sleep(0.08)
    print(f"\n>>> 超时：发了 {shots} 次回车仍未进入 U-Boot")
    return False


def run_cmd(con, cmd, timeout=6.0, echo=True):
    """发一条 U-Boot 命令并等提示符回来。"""
    mark = con.mark()
    if echo:
        print(f"\n--- s12# {cmd}")
    con.send(cmd + "\r")
    ok = con.wait_new(mark, PROMPT, timeout)
    time.sleep(0.15)
    if not ok:
        print(f"\n[警告] 命令 {cmd!r} 在 {timeout:g}s 内没有返回提示符")
    return ok


def do_dump(con):
    """只读：把完整环境变量抓下来。"""
    run_cmd(con, "printenv", timeout=8)
    print("\n" + "=" * 62)
    print("环境变量已打印，同时写入日志文件。")
    print("重点看三行：boot_part / boot_failcnt / boot_failed")
    print("  boot_part=boot1 + boot_failcnt=0  -> 官方 OTA 或出厂留下的，正常状态")
    print("  boot_failcnt 非 0                 -> 启动失败计数触发的槽位切换")
    print("=" * 62)


def do_set_boot0(con, reboot, bootdelay=None):
    """写入 boot_part=boot0 并保存。"""
    run_cmd(con, "printenv boot_part boot_failcnt boot_failed")

    print("\n>>> 即将执行：")
    print("    setenv boot_part boot0")
    print("    setenv boot_failcnt 0")
    if bootdelay is not None:
        print(f"    setenv bootdelay {bootdelay}")
    print("    saveenv")
    if reboot:
        print("    reset")
    answer = input("\n确认写入 U-Boot 环境？输入 yes 继续: ").strip().lower()
    if answer != "yes":
        print("已取消，未写入任何内容。")
        return False

    run_cmd(con, "setenv boot_part boot0")
    run_cmd(con, "setenv boot_failcnt 0")
    if bootdelay is not None:
        run_cmd(con, f"setenv bootdelay {bootdelay}")
    run_cmd(con, "saveenv", timeout=15)
    run_cmd(con, "printenv boot_part boot_failcnt boot_failed")

    print("\n" + "=" * 62)
    print("boot_part 已写入 boot0。核对上面 printenv 的输出应为 boot0。")
    if reboot:
        print(">>> 开始重启 …")
        con.send("reset\r")
        time.sleep(0.5)
        print("盯住接下来的日志，找这两行确认落到了 boot0：")
    else:
        print("手动重启后，盯住日志找这两行确认落到了 boot0：")
    print('    get key is 0x00 , curr_boot is boot0')
    print('    Booting from boot0')
    print("进系统后执行 mount | grep ' on / ' 应为 /dev/mtdblock4")
    print("=" * 62)
    return True


FAILSAFE_MARK = "Press the ["


def watch_failsafe(con, timeout):
    """盯内核 init 的按键提示，抢答 f 进 failsafe。

    小米 S12A 的内核 init 会打印
        Press the [1], [2], [3] or [4] key and hit [enter] to select the debug level
    论坛实测（1.74.15）在这里输入 f 回车可进 failsafe。脚本按同样的位置抢答。
    """
    print("=" * 62)
    print("现在给音箱断电 → 重新上电。脚本会盯 'Press the [' 提示并抢答 f")
    print(f"最多等待 {timeout:g} 秒 …")
    print("=" * 62)
    deadline = time.time() + timeout
    mark = 0
    hits = 0
    while time.time() < deadline:
        with con._lock:
            buf = con._buf
        idx = buf.find(FAILSAFE_MARK, mark)
        if idx >= 0:
            mark = idx + 1
            hits += 1
            print(f"\n\n>>> 捕获按键提示（第 {hits} 次），立刻发 f + 回车")
            for _ in range(3):
                con.send("f\r")
                time.sleep(0.25)
            return True
        time.sleep(0.02)
    print(f"\n>>> {timeout:g}s 内没看到按键提示，检查是否已上电 / 串口是否接对")
    return False


def passthrough(con):
    """键盘直通串口。Ctrl+] 退出，Ctrl+C 作为 0x03 发给设备。"""
    try:
        import msvcrt
    except ImportError:
        print("直通模式只在 Windows 控制台可用，请改用 PuTTY 手输")
        return

    # 让 Ctrl+C 变成普通字符（\x03）而不是杀掉本脚本，
    # 否则按 Ctrl+C 只会退出脚本，抢不到设备的前台进程。
    try:
        import ctypes
        k32 = ctypes.windll.kernel32
        h_in = k32.GetStdHandle(-10)          # STD_INPUT_HANDLE
        mode = ctypes.c_uint32()
        if k32.GetConsoleMode(h_in, ctypes.byref(mode)):
            k32.SetConsoleMode(h_in, mode.value & ~0x0001)  # 清 ENABLE_PROCESSED_INPUT
    except Exception:
        pass
    try:
        signal.signal(signal.SIGINT, signal.SIG_IGN)
    except Exception:
        pass

    print("\n" + "=" * 62)
    print("直通模式：键盘输入直接打到串口")
    print("  Ctrl+] 退出    Ctrl+C 发送 0x03（打断设备前台进程）")
    print("先敲一次回车看提示符。退格已映射为 0x7f。")
    print("=" * 62 + "\n")
    while True:
        if msvcrt.kbhit():
            ch = msvcrt.getwch()
            if ch == "\x1d":                       # Ctrl+]
                print("\n[退出直通]")
                return
            if ch in ("\x00", "\xe0"):             # 方向键等双字节键
                msvcrt.getwch()
                continue
            if ch == "\x03":                       # Ctrl+C → 设备中断
                con.send(b"\x03")
                print("\n[已发送 0x03 到串口]")
                continue
            if ch in ("\r", "\n"):
                con.send("\r")
            elif ch == "\x08":
                con.send("\x7f")
            else:
                try:
                    con.send(ch.encode("utf-8"))
                except Exception:
                    pass
        time.sleep(0.005)


def sh_cmd(con, cmd, timeout=12.0):
    """在 initramfs shell（/ #）里执行一条命令并等提示符回来。"""
    mark = con.mark()
    print(f"\n--- sh# {cmd}")
    con.send(cmd + "\r")
    deadline = time.time() + timeout
    while time.time() < deadline:
        time.sleep(0.2)
        seg = con.snapshot()[mark:]
        if re.search(r"(^|\n)\s*(/ )?#\s*$", seg) and seg.endswith(("#", "# ")):
            time.sleep(0.1)
            return True
    print(f"[警告] {timeout:g}s 内没等到 shell 提示符")
    return False


def run_steps(con, steps_dir, timeout=25.0):
    """按文件名顺序执行目录下所有 .txt，每行一条命令。"""
    names = sorted(n for n in os.listdir(steps_dir) if n.endswith(".txt"))
    if not names:
        print(f"[steps] {steps_dir} 里没有 .txt")
        return False
    total = len(names)
    for i, n in enumerate(names, 1):
        p = os.path.join(steps_dir, n)
        with open(p, "r", encoding="utf-8") as f:
            c = f.read().strip().replace("\r", "").replace("\n", "")
        if not c:
            continue
        print(f"\n[{i}/{total}] {n}")
        sh_cmd(con, c, timeout=timeout)
    return True


BOOTSTRAP_CMDS = [
    ("mount -t proc proc /proc; mount -t sysfs sysfs /sys; echo MNT=$?", 8),
    ("for i in 0 1 2 3 4 5 6; do mknod /dev/mtdblock$i b 31 $i 2>/dev/null; done; "
     "ls /dev/mtdblock4; echo NODES=$?", 8),
    ("mkdir -p /mnt; mount -t squashfs /dev/mtdblock4 /mnt -o ro; echo SQ=$?", 14),
    ("export LD_LIBRARY_PATH=/mnt/lib:/mnt/usr/lib; "
     "export PATH=/mnt/sbin:/mnt/usr/sbin:/mnt/bin:/mnt/usr/bin:$PATH; echo ENV_OK", 6),
    ("ls -d /mnt/lib/modules/*; echo MOD=$?", 6),
    ("mkdir -p /lib/firmware/mrvl /var/run/wpa_supplicant; "
     "cp -L /mnt/lib/firmware/mrvl/sdsd8977_combo_v2.bin /lib/firmware/mrvl/; "
     "cp -L /mnt/lib/firmware/mrvl/WlanCalData_ext.conf /lib/firmware/mrvl/; "
     "ls /lib/firmware/mrvl/", 14),
    ("insmod /mnt/lib/modules/4.9.61/mlan.ko; echo MLAN=$?", 10),
    ('insmod /mnt/lib/modules/4.9.61/sd8xxx.ko "drv_mode=3 cfg80211_wext=0xf '
     'cal_data_cfg=mrvl/WlanCalData_ext.conf fw_name=mrvl/sdsd8977_combo_v2.bin '
     'sta_name=wlan mac_addr=YOUR_WIFI_MAC reg_alpha2=CN drvdbg=0x80007 '
     'ps_mode=2 auto_ds=2"; echo SD8=$?', 18),
    ("/mnt/sbin/ifconfig wlan0 up; echo UP=$?", 8),
    ("dmesg -n 1; echo QUIET=$?", 6),
    ("cat /proc/net/wireless", 8),
]


def do_bootstrap(con, rdinit="/bin/sh", at_uboot=False, do_wifi=True,
                 skip_cmds=False):
    """全自动：U-Boot → rdinit shell → 挂载 → WiFi 驱动。"""
    if not at_uboot:
        print(">>> 抢占 U-Boot（脚本会从上电前就持续发回车，最多等 180 秒）")
        if not grab_uboot(con, 180):
            print(">>> 没抢到 U-Boot。请给音箱断电，脚本跑起来后再上电。")
            return False

    if rdinit == "/bin/sh":
        args = SHELL_BOOTARGS
    else:
        args = (f"rootfstype=ramfs rdinit={rdinit} console=ttyS0,115200 "
                f"no_console_suspend earlycon=aml_uart,0xff803000")

    run_cmd(con, f'setenv bootargs "{args}"', timeout=8)
    run_cmd(con, "imgread kernel ${boot_part} ${loadaddr}", timeout=30)

    print("\n>>> bootm，等待 initramfs 起来（最多 90 秒）")
    con.send("bootm ${loadaddr}\r")

    if not _wait_shell(con, timeout=90):
        print(">>> 没等到 shell。日志尾部：")
        print(con.snapshot()[-1200:])
        return False
    print(">>> shell 已就位，开始自动初始化")

    for cmd, tmo in ([] if skip_cmds else BOOTSTRAP_CMDS):
        if not do_wifi and ("insmod" in cmd or "ifconfig" in cmd or "wpa" in cmd):
            continue
        sh_cmd(con, cmd, timeout=tmo)

    print("\n" + "=" * 62)
    print("初始化命令已全部下发。之后用下面这种方式继续跑命令：")
    print("  python s12a_uboot.py --port COM3 --sh \"你的命令\"")
    print("=" * 62)
    return True


def send_hex(con, hexstr, wait=2.0):
    """发送原始字节，用于发 0x03 打断设备前台进程等。"""
    clean = hexstr.replace("0x", "").replace(" ", "")
    data = bytes.fromhex(clean)
    print(f">>> 发送原始字节 {data!r}")
    con.send(data)
    time.sleep(wait)
    tail = con.snapshot()[-2000:]
    print(tail)


def do_cmds(con, cmds, timeout=10.0):
    """设备已在 shell 时，自动逐条执行命令并打印输出。"""
    con.send("\r")
    time.sleep(0.6)
    for c in cmds:
        run_cmd(con, c, timeout=timeout)


PROBE_CMDS = [
    ("version", 5),
    ("help", 15),
    ("printenv", 15),
    ("bdinfo", 6),
    ("store", 6),
    ("amlnf", 6),
]


def do_probe(con):
    """只读探测：把 U-Boot 的能力摸清楚，不动任何数据。"""
    print("=" * 62)
    print("只读探测：依次执行 version / help / printenv / bdinfo / store / amlnf")
    print("全过程不写 NAND、不改 env。")
    print("=" * 62)
    for cmd, t in PROBE_CMDS:
        run_cmd(con, cmd, timeout=t)
        time.sleep(0.25)
    print("\n" + "=" * 62)
    print("探测完成。日志文件里有完整文本，把它发出来即可。")
    print("重点看 help 里有没有：tftpput / tftp / store / nand / mmc / usb")
    print("=" * 62)


# 只改内存里的 bootargs，不动 initargs。
# 理由：preboot=run storeargs 每次开机都会用 initargs 重新拼 bootargs，
# 所以哪怕 panic 后 storeboot 把 bootargs 存进了 NAND，下一次开机也会被覆盖回来。
# 这比改 initargs 安全得多 —— 改 initargs 一旦落盘就会开机即 panic，形成死循环。
SHELL_BOOTARGS = ("rootfstype=ramfs rdinit=/bin/sh console=ttyS0,115200 "
                  "no_console_suspend earlycon=aml_uart,0xff803000")

# initramfs 里没有独立 /bin/sh 时的退路
FALLBACK_RDINIT = ["/bin/busybox", "/bin/busybox sh", "/init"]

SHELL_PROMPT = re.compile(r"(^|\n)\s*(/ )?#\s*$")


def _wait_shell(con, timeout=60.0):
    """等 initramfs shell 提示符；返回 True/False。"""
    mark = con.mark()
    deadline = time.time() + timeout
    while time.time() < deadline:
        time.sleep(1.0)
        text = con.snapshot()[mark:]
        if "Kernel panic" in text:
            return False
        if "Failed to execute" in text:
            return False
        if re.search(r"(^|\n)[^\n]*#\s*$", text):
            return True
    return False


def try_ramfs_shell(con, rdinit="/bin/sh", autosetup=False):
    """用 rdinit 抢 initramfs 的 shell（对应仓库 REMOTE_SHELL.md 方式 B）。

    与 init=/init 的区别：init= 管的是最终根文件系统的 init，会被 Amlogic 的
    /init 脚本 switch_root 覆盖；rdinit= 直接接管 initramfs，内核不会执行 /init。
    """
    print("=" * 62)
    print("目标：用 rdinit 抢 initramfs 的 root shell（仓库 REMOTE_SHELL 方式 B）")
    print(f"rdinit = {rdinit}")
    print("只改内存里的 bootargs，不改 initargs、不执行 saveenv。")
    print("断电重启即自动复原，不会留下开机死循环。")
    print("=" * 62)
    answer = input("继续？输入 yes: ").strip().lower()
    if answer != "yes":
        print("已取消。")
        return

    run_cmd(con, "printenv bootargs")
    run_cmd(con, f'setenv bootargs "{SHELL_BOOTARGS}"')
    run_cmd(con, "printenv bootargs")
    run_cmd(con, "imgread kernel ${boot_part} ${loadaddr}", timeout=25)
    if rdinit != "/bin/sh":
        run_cmd(con, f'setenv bootargs "rootfstype=ramfs rdinit={rdinit} '
                      f'console=ttyS0,115200 no_console_suspend '
                      f'earlycon=aml_uart,0xff803000"')

    print("\n>>> 发送 bootm，等待内核起来并检测 shell 提示符")
    con.send("bootm ${loadaddr}\r")

    ok = _wait_shell(con, timeout=70)
    print("")
    if ok:
        print(">>> 已看到 shell 提示符，进入直通模式，由你接手。")
        print(">>> 先用 Ctrl+] 前，把 REMOTE_SHELL 的初始化那一段粘进去。")
        passthrough(con)
        return

    text = con.snapshot()
    tail = text[-1500:]
    print(">>> 70 秒内没等到 shell。日志尾部：")
    print(tail)
    print("")
    if "Kernel panic" in tail or "Failed to execute" in tail:
        print(">>> initramfs 里没有这个 rdinit。换一个再试：")
        for cand in FALLBACK_RDINIT:
            print(f"      python s12a_uboot.py --port COM3 --rdinit \"{cand}\"")
    else:
        print(">>> 可能只是还没起完，重跑一次并把 --log 日志发我。")


def main():
    ap = argparse.ArgumentParser(
        description="S12A 串口抢占 U-Boot / 切换 boot0",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    ap.add_argument("--list", action="store_true", help="列出本机串口")
    ap.add_argument("--port", help="串口名，如 COM3")
    ap.add_argument("--baud", type=int, default=115200, help="默认 115200")
    ap.add_argument("--timeout", type=float, default=90, help="抢 U-Boot 的等待秒数，默认 90")
    ap.add_argument("--dump", action="store_true", help="只读：打印全部环境变量")
    ap.add_argument("--probe", action="store_true",
                    help="只读探测：version/help/printenv/bdinfo/store/amlnf")
    ap.add_argument("--try-shell", action="store_true",
                    help="临时把 rdinit 换成 /bin/sh，抢 initramfs shell")
    ap.add_argument("--rdinit", default="/bin/sh", metavar="PATH",
                    help="配合 --try-shell 指定 rdinit 路径，默认 /bin/sh；"
                         "失败可试 /bin/busybox 或 /init")
    ap.add_argument("--set-boot0", action="store_true", help="写入 boot_part=boot0 并保存")
    ap.add_argument("--bootdelay", type=int, default=None,
                    help="顺带把 bootdelay 改成 N（方便以后手动进 U-Boot）")
    ap.add_argument("--reboot", action="store_true", help="写入后立即 reset")
    ap.add_argument("--now", action="store_true",
                    help="跳过抢按阶段：设备已经停在 s12# 时直接用")
    ap.add_argument("--failsafe", action="store_true",
                    help="抢内核 init 的按键提示，自动输入 f 进 failsafe")
    ap.add_argument("--term", action="store_true",
                    help="键盘直通串口（手打命令用），Ctrl+] 退出，Ctrl+C 发 0x03")
    ap.add_argument("--hex", metavar="HEX",
                    help="发送原始字节后退出，如 --hex 03 发送 Ctrl+C")
    ap.add_argument("--cmd", action="append", metavar="CMD",
                    help="设备已在 shell 时自动执行命令，可重复多次")
    ap.add_argument("--cmd-timeout", type=float, default=10.0,
                    help="--cmd 每条命令的等待秒数，默认 10")
    ap.add_argument("--bootstrap", action="store_true",
                    help="全自动：抢 U-Boot → rdinit shell → 挂载 → 加载 WiFi 驱动")
    ap.add_argument("--no-wifi", action="store_true",
                    help="bootstrap 时跳过 insmod / ifconfig")
    ap.add_argument("--sh", action="append", metavar="CMD",
                    help="设备已在 initramfs shell 时执行命令，可重复多次")
    ap.add_argument("--sh-file", action="append", metavar="PATH",
                    help="从文件读取一条命令发送（规避 Git Bash 对 $ \\ / 的转换）")
    ap.add_argument("--steps", metavar="DIR",
                    help="按文件名顺序执行该目录下所有 .txt（每行一条命令）")
    ap.add_argument("--log", default=None, help="日志文件路径")
    args = ap.parse_args()

    if args.list:
        ports = list(list_ports.comports())
        if not ports:
            print("没有检测到串口设备")
        for p in ports:
            print(f"{p.device:10s} {p.description}  [{p.hwid}]")
        return 0

    if not args.port:
        ap.error("需要 --port，或用 --list 查看可用串口")

    log_path = args.log or os.path.join(
        os.path.dirname(os.path.abspath(__file__)),
        time.strftime("uboot_%Y%m%d_%H%M%S.log"),
    )
    print(f"打开 {args.port} @ {args.baud}，日志 -> {log_path}")

    try:
        con = Console(args.port, args.baud, log_path)
    except serial.SerialException as exc:
        print(f"\n打不开串口：{exc}")
        print("确认串口软件（PuTTY/MobaXterm/SSCOM）已经关闭，口名没写错。")
        return 2

    con.start()
    try:
        if args.sh:
            for c in args.sh:
                sh_cmd(con, c, timeout=args.cmd_timeout)
            return 0

        if args.sh_file:
            for p in args.sh_file:
                with open(p, "r", encoding="utf-8") as f:
                    c = f.read().strip().replace("\r", "").replace("\n", "")
                sh_cmd(con, c, timeout=args.cmd_timeout)
            return 0

        if args.bootstrap:
            ok = do_bootstrap(con, rdinit=args.rdinit, at_uboot=args.now,
                              do_wifi=not args.no_wifi,
                              skip_cmds=bool(args.steps))
            if ok and args.steps:
                run_steps(con, args.steps, args.cmd_timeout)
            return 0 if ok else 4

        if args.steps:
            run_steps(con, args.steps, args.cmd_timeout)
            return 0

        if args.hex or args.cmd:
            if args.hex:
                send_hex(con, args.hex)
            if args.cmd:
                do_cmds(con, args.cmd, args.cmd_timeout)
            return 0

        if args.term:
            passthrough(con)
            return 0

        if args.failsafe:
            if not watch_failsafe(con, args.timeout):
                return 3
            time.sleep(1.2)
            print("\n>>> 抢答已发出。看上面的输出判断是否进了 failsafe，")
            print(">>> 然后进入直通模式由你接管。")
            passthrough(con)
            return 0

        if args.now:
            print(">>> 假定设备已停在 s12#，直接进入命令阶段")
            con.send("\r")
            time.sleep(0.4)
            if PROMPT not in con.snapshot():
                print(">>> 没看到提示符，改为正常抢按流程")
                if not grab_uboot(con, args.timeout):
                    return 3
        else:
            if not grab_uboot(con, args.timeout):
                print("\n补救建议：")
                print("  1. 确认是给音箱彻底断电再上电，不是按复位键")
                print("  2. 脚本跑起来之后再插电源")
                print("  3. 串口线 GND 必须和音箱共地，TX/RX 不能接反")
                return 3
            if PROMPT not in con.snapshot():
                print(">>> 提示符不见了，重试抢按")
                if not grab_uboot(con, 20):
                    return 3

        if args.set_boot0:
            do_set_boot0(con, args.reboot, args.bootdelay)
        elif args.try_shell:
            try_ramfs_shell(con, rdinit=args.rdinit)
        elif args.probe:
            do_probe(con)
        else:
            do_dump(con)
        return 0
    finally:
        con.close()
        print(f"\n日志已保存：{log_path}")


if __name__ == "__main__":
    sys.exit(main())
