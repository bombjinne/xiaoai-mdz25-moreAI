#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""小爱 S12A —— 全分区备份到项目 backup/ 目录

走 SSH 管道（ssh "dd if=/dev/mtdblockN" > 本地文件），
不需要 nc、不需要开 Windows 入站端口，二进制安全。

用法：
  python backup_mtd.py              # 备份全部 7 个分区
  python backup_mtd.py --only 4     # 只备份 system0
  python backup_mtd.py --verify     # 只校验已有备份（重新比对 md5）
"""
import argparse
import hashlib
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.dirname(HERE)
BACKUP = os.path.join(PROJ, "backup")

DEV = os.environ.get("XIAOAI_IP", "192.168.31.49")
KEY = os.environ.get("XIAOAI_KEY", os.path.join(os.path.expanduser("~"), ".ssh", "id_rsa"))

SSH = [
    "ssh", "-i", KEY,
    "-o", "HostKeyAlgorithms=+ssh-rsa",
    "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-o", "LogLevel=ERROR",
    "-o", "ConnectTimeout=10",
    "-o", "ServerAliveInterval=10",
    "-o", "BatchMode=yes",
    "root@" + DEV,
]

# /proc/mtd 实测值（字节）
PARTS = [
    (0, "bootloader", 0x00200000),
    (1, "tpl",        0x00800000),
    (2, "boot0",      0x00840000),
    (3, "boot1",      0x00800000),
    (4, "system0",    0x02000000),
    (5, "system1",    0x02020000),
    (6, "data",       0x01fa0000),
]


def sh(cmd, timeout=180):
    r = subprocess.run(SSH + [cmd], capture_output=True, text=True, timeout=timeout)
    return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()


def md5_file(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def human(n):
    return "%.1fMB" % (n / 1024.0 / 1024.0)


def pull(idx, name, size):
    out = os.path.join(BACKUP, "mtd%d_%s.img" % (idx, name))
    print("\n=== mtd%d %s  期望 %s" % (idx, name, human(size)))
    t0 = time.time()
    # bs=2048（NAND 页大小）+ noerror + sync：坏页补零，长度严格等于分区大小
    cnt = size // 2048
    with open(out, "wb") as f:
        r = subprocess.run(
            SSH + ["dd if=/dev/mtdblock%d bs=2048 count=%d conv=noerror,sync" % (idx, cnt)],
            stdout=f, stderr=subprocess.PIPE)
    errs = (r.stderr or b"").decode("utf-8", "replace").count("Input/output error")
    dt = time.time() - t0
    got = os.path.getsize(out)
    rate = got / max(dt, 0.001) / 1024.0 / 1024.0
    print("  落地 %s  用时 %.1fs  %.2fMB/s  坏页 %d" % (human(got), dt, rate, errs))
    if got != size:
        print("  [×] 大小不符：期望 %d，实际 %d（差 %d）" % (size, got, size - got))
    local = md5_file(out)
    # 设备侧用同样的 dd 参数流式算 md5，坏页补零方式一致，可直接比对
    rc, dev_md5, err = sh(
        "dd if=/dev/mtdblock%d bs=2048 count=%d conv=noerror,sync 2>/dev/null | md5sum"
        % (idx, cnt), timeout=300)
    dev_md5 = dev_md5.split()[0] if dev_md5 else ""
    ok = (got == size) and bool(dev_md5) and local == dev_md5
    print("  PC  : %s" % local)
    print("  设备: %s" % (dev_md5 or "(读取失败 %s)" % err))
    print("  %s" % ("[√] 一致" if ok else "[×] 不一致，需重传"))
    return ok, {"idx": idx, "name": name, "size": size, "md5": local,
                "dev_md5": dev_md5, "ok": ok, "file": os.path.basename(out),
                "bad": errs}


def save_meta(rows):
    rc, mtd, _ = sh("cat /proc/mtd")
    rc2, uname, _ = sh("uname -a")
    rc3, cmdline, _ = sh("cat /proc/cmdline")
    p = os.path.join(BACKUP, "MANIFEST.txt")
    with open(p, "w", encoding="utf-8") as f:
        f.write("小爱 S12A 分区备份清单\n")
        f.write("备份时间：%s\n" % time.strftime("%Y-%m-%d %H:%M:%S"))
        f.write("设备：%s\n\n%s\n\n%s\n\n/proc/cmdline:\n%s\n\n"
                % (DEV, uname, mtd, cmdline))
        f.write("%-22s %12s %8s  %-32s %-4s %s\n"
                % ("文件", "字节", "大小", "MD5", "坏页", "校验"))
        for r in rows:
            f.write("%-22s %12d %8s  %-32s %-4s %s\n"
                    % (r["file"], r["size"], human(r["size"]), r["md5"],
                       r.get("bad", 0), "OK" if r["ok"] else "FAIL"))
    print("\n清单已写入 %s" % p)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", type=int, action="append", help="只备份指定 mtd 编号")
    ap.add_argument("--verify", action="store_true", help="只校验已有文件")
    args = ap.parse_args()

    os.makedirs(BACKUP, exist_ok=True)
    rc, out, err = sh("id")
    if rc != 0:
        print("SSH 连不上设备：%s\n%s" % (err, out))
        print("先用 A 方案恢复：python tools/restore_ssh.py")
        return 2

    targets = [p for p in PARTS if not args.only or p[0] in args.only]
    if args.verify:
        rows = []
        for idx, name, size in targets:
            p = os.path.join(BACKUP, "mtd%d_%s.img" % (idx, name))
            if not os.path.isfile(p):
                rows.append({"idx": idx, "name": name, "size": size, "md5": "-",
                             "dev_md5": "-", "ok": False, "file": os.path.basename(p)})
                continue
            local = md5_file(p)
            cnt = size // 2048
            rc, dm, _ = sh("dd if=/dev/mtdblock%d bs=2048 count=%d conv=noerror,sync "
                           "2>/dev/null | md5sum" % (idx, cnt), timeout=300)
            dm = dm.split()[0] if dm else ""
            ok = bool(dm) and local == dm
            rows.append({"idx": idx, "name": name, "size": size, "md5": local,
                         "dev_md5": dm, "ok": ok,
                         "file": os.path.basename(p), "bad": "-"})
            print("mtd%d %-10s %s  %s" % (idx, name, local[:16], "OK" if ok else "MISMATCH"))
        save_meta(rows)
        return 0

    print("=" * 66)
    print("  备份 %d 个分区到 %s" % (len(targets), BACKUP))
    print("  合计 %s（每块写完都会做设备/本地双端 MD5 比对）"
          % human(sum(p[2] for p in targets)))
    print("=" * 66)

    rows = []
    fail = 0
    for idx, name, size in targets:
        ok, row = pull(idx, name, size)
        rows.append(row)
        if not ok:
            fail += 1

    save_meta(rows)
    print("\n" + "=" * 66)
    print("  成功 %d / %d" % (len(rows) - fail, len(rows)))
    if fail:
        print("  [×] 有 %d 个分区未通过校验，重跑：python backup_mtd.py --only <编号>" % fail)
    else:
        print("  [√] 全部分区备份完成并校验一致")
    print("=" * 66)
    return 3 if fail else 0


if __name__ == "__main__":
    sys.exit(main())
