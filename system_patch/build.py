#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 system_patch 的内容注入解包后的 system0，并重新打包成可写入 mtd4 的镜像。

做三件事：
  1) inject  —— 拷贝文件、建 rc.d 软链、设权限
  2) pack    —— mksquashfs（xz/128K，参数与原镜像一致）
  3) pad     —— 补齐到 32MB，算 MD5

用法：
  python build.py --root ../backup/system0_root --out ../backup/mtd4_system0_ssh.img
  python build.py --root ../backup/system0_root --out x.img --inject-only
"""
import argparse
import hashlib
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.dirname(HERE)
WEB_SRC = os.path.join(PROJ, "05_待部署", "www")  # 面板源文件已统一到待部署包
PART_SIZE = 33554432  # mtd4 system0 32MB
SYMLINK_MAGIC = b"!<symlink>"


def make_symlink(path, target):
    """Windows 上建不了真软链，写 MSYS 的 !<symlink> 格式（已验证 mksquashfs 可还原）"""
    if os.path.lexists(path):
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.remove(path)
    with open(path, "wb") as f:
        f.write(SYMLINK_MAGIC + b"\xff\xfe" + target.encode("utf-16-le") + b"\x00\x00")


def copy_tree(src, dst):
    n = 0
    for root, _dirs, files in os.walk(src):
        rel = os.path.relpath(root, src)
        tgt_dir = dst if rel == "." else os.path.join(dst, rel)
        os.makedirs(tgt_dir, exist_ok=True)
        for fn in files:
            shutil.copy2(os.path.join(root, fn), os.path.join(tgt_dir, fn))
            n += 1
    return n


def inject(root):
    print("=" * 62)
    print("  注入到 %s" % root)
    print("=" * 62)

    added = []

    # 1) 单文件：busybox-web / web_server.sh
    for rel in ("usr/bin/busybox-web", "usr/bin/web_server.sh"):
        src = os.path.join(HERE, rel)
        dst = os.path.join(root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)
        added.append(rel)
        print("  + %-30s %8d 字节" % (rel, os.path.getsize(dst)))

    # 2) init.d 脚本
    for rel in ("etc/init.d/sshen", "etc/init.d/webui"):
        src = os.path.join(HERE, rel)
        dst = os.path.join(root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)
        added.append(rel)
        print("  + %-30s %8d 字节" % (rel, os.path.getsize(dst)))

    # 3) rc.d 软链（START=45 早于 dropbear 的 50；97 在所有网络服务之后）
    for name, target in (("S45sshen", "../init.d/sshen"), ("S97webui", "../init.d/webui")):
        p = os.path.join(root, "etc", "rc.d", name)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        make_symlink(p, target)
        added.append("etc/rc.d/" + name)
        print("  + %-30s -> %s" % ("etc/rc.d/" + name, target))

    # 4) Web 面板 → /www
    www = os.path.join(root, "www")
    if os.path.isdir(www):
        shutil.rmtree(www)
    os.makedirs(www)
    n = copy_tree(WEB_SRC, www)
    added.append("www/ (%d 个文件)" % n)
    print("  + %-30s %d 个文件" % ("www/", n))

    # 5) 权限：sh 与二进制必须可执行
    for rel in ("usr/bin/busybox-web", "usr/bin/web_server.sh",
                "etc/init.d/sshen", "etc/init.d/webui"):
        p = os.path.join(root, rel)
        if os.path.exists(p):
            os.chmod(p, 0o755)
    cgi = os.path.join(www, "cgi-bin")
    if os.path.isdir(cgi):
        for fn in os.listdir(cgi):
            os.chmod(os.path.join(cgi, fn), 0o755)

    # 6) 自检：关键文件都在
    must = ["usr/bin/busybox-web", "usr/bin/web_server.sh",
            "etc/init.d/sshen", "etc/init.d/webui",
            "etc/rc.d/S45sshen", "etc/rc.d/S97webui",
            "www/index.html", "www/assets/app.js", "www/assets/style.css",
            "www/cgi-bin/api_config.sh", "www/cgi-bin/api_system.sh",
            "www/cgi-bin/common.sh"]
    bad = [m for m in must if not os.path.lexists(os.path.join(root, m))]
    if bad:
        print("\n[×] 缺少：%s" % ", ".join(bad))
        return False
    print("\n  [√] 关键文件齐全，共注入 %d 项" % len(added))
    return True


def pack(root, out):
    raw = out.replace(".img", "_raw.img")
    if os.path.exists(raw):
        os.remove(raw)
    cmd = ["mksquashfs", root, raw,
           "-comp", "xz", "-b", "131072", "-no-xattrs", "-noappend",
           "-all-root", "-no-progress"]
    print("\n>>> " + " ".join(cmd))
    r = subprocess.run(cmd, capture_output=True, text=True)
    tail = (r.stdout or "") + (r.stderr or "")
    for line in tail.strip().splitlines()[-8:]:
        print("    " + line)
    if r.returncode != 0:
        print("[×] mksquashfs 失败 rc=%d" % r.returncode)
        return False

    size = os.path.getsize(raw)
    print("\n  原始镜像 %d 字节（%.2fMB），分区上限 %d（32MB），余量 %d"
          % (size, size / 1048576.0, PART_SIZE, PART_SIZE - size))
    if size > PART_SIZE:
        print("[×] 超出分区大小，不能写！需要精简内容。")
        return False

    with open(raw, "rb") as f, open(out, "wb") as g:
        left = PART_SIZE
        while True:
            buf = f.read(1024 * 1024)
            if not buf:
                break
            g.write(buf)
            left -= len(buf)
        if left > 0:
            g.write(b"\x00" * left)

    h = hashlib.md5()
    with open(out, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    print("  补齐后 %d 字节，MD5 %s" % (os.path.getsize(out), h.hexdigest()))
    print("  输出：%s" % os.path.abspath(out))
    os.remove(raw)
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True, help="解包出来的 system0 目录")
    ap.add_argument("--out", required=True, help="输出镜像路径")
    ap.add_argument("--inject-only", action="store_true")
    ap.add_argument("--pack-only", action="store_true")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    if not os.path.isdir(root):
        print("找不到 %s" % root)
        return 2

    if not args.pack_only:
        if not inject(root):
            return 3
    if not args.inject_only:
        if not pack(root, os.path.abspath(args.out)):
            return 4
    return 0


if __name__ == "__main__":
    sys.exit(main())
