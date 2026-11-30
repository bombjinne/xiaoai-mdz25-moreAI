#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""在 Linux 服务器上重建 system0 —— 完整保留权限、属主、软链、设备节点。

输入（默认 /root/s12a/）：
  system0.img      音箱备份出来的原始 mtd4（32MB）
  patch.tar.gz     system_patch 打包（etc/ usr/bin/ www/）

输出：
  system0_ssh.img  已补齐 32MB，可直接 dd 回 /dev/mtdblock4

校验：打包后重新解包，逐条比对 权限 + 类型 + 内容 md5 + 软链目标，
      有任何差异直接判定失败，不给"赌一把"的机会。
"""
import hashlib
import os
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

WORK = "/root/s12a"
IN_IMG = os.path.join(WORK, "system0.img")
PATCH = os.path.join(WORK, "patch.tar.gz")
ROOT = os.path.join(WORK, "system0_root")
OUT = os.path.join(WORK, "system0_ssh.img")
RAW = os.path.join(WORK, "system0_ssh_raw.img")
PART = 33554432

OK, BAD = "[√]", "[×]"


def log(msg):
    print("\n=== %s" % msg, flush=True)


def die(msg):
    print("\n%s %s" % (BAD, msg), file=sys.stderr, flush=True)
    sys.exit(1)


def run(cmd, **kw):
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       universal_newlines=True, **kw)
    if r.returncode != 0:
        print((r.stdout or "") + (r.stderr or ""))
        die("命令失败：%s" % " ".join(cmd))
    return r


def md5(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()


def listing(img):
    """解析 unsquashfs -ll 输出 → {relpath: (mode_str, kind, target_or_None)}"""
    out = run(["unsquashfs", "-ll", img]).stdout
    res = {}
    for line in out.splitlines():
        line = line.strip()
        if not line or line[0] not in "-dlcbps":
            continue
        parts = line.split()
        if len(parts) < 6:
            continue
        mode = parts[0]
        # 路径总是在 "squashfs-root/" 之后
        idx = line.find("squashfs-root/")
        if idx < 0:
            continue
        rest = line[idx + len("squashfs-root/"):]
        if " -> " in rest:
            path, target = rest.split(" -> ", 1)
            kind, tgt = "l", target
        elif mode[0] == "d":
            path, kind, tgt = rest, "d", None
        elif mode[0] == "c":
            path, kind, tgt = rest, "c", None
        elif mode[0] == "b":
            path, kind, tgt = rest, "b", None
        else:
            path, kind, tgt = rest, "f", None
        res[path] = (mode, kind, tgt)
    return res


def main():
    if os.geteuid() != 0:
        die("需要 root 运行（要建设备节点、保留属主）")
    for p in (IN_IMG, PATCH):
        if not os.path.isfile(p):
            die("缺少 %s" % p)
    for tool in ("unsquashfs", "mksquashfs"):
        if not shutil.which(tool):
            die("没装 squashfs-tools：apt install squashfs-tools / yum install squashfs-tools")

    log("1/8 输入检查")
    size = os.path.getsize(IN_IMG)
    print("  system0.img  %d 字节（%.2fMB）  MD5 %s"
          % (size, size / 1048576.0, md5(IN_IMG)))
    print("  patch.tar.gz %d 字节  MD5 %s" % (os.path.getsize(PATCH), md5(PATCH)))
    if size != PART:
        print("  [!] 大小不是 32MB，仍继续（补齐逻辑会处理）")

    log("2/8 解包原镜像")
    if os.path.isdir(ROOT):
        shutil.rmtree(ROOT)
    run(["unsquashfs", "-d", ROOT, IN_IMG])
    # unsquashfs 4.3 在目标目录已存在时会静默解出 0 个文件且返回 0，必须自己查
    if not os.path.isdir(os.path.join(ROOT, "bin")):
        die("解包失败：%s 为空" % ROOT)
    orig = listing(IN_IMG)
    print("  条目 %d 个；其中软链 %d、设备 %d、目录 %d"
          % (len(orig),
             sum(1 for v in orig.values() if v[1] == "l"),
             sum(1 for v in orig.values() if v[1] in "cb"),
             sum(1 for v in orig.values() if v[1] == "d")))

    log("3/8 注入补丁")
    tmp = tempfile.mkdtemp()
    with tarfile.open(PATCH) as tf:
        tf.extractall(tmp)
    for rel in ("usr/bin/busybox-web", "usr/bin/web_server.sh",
                "etc/init.d/sshen", "etc/init.d/webui"):
        src = os.path.join(tmp, rel)
        if not os.path.isfile(src):
            die("补丁缺 %s" % rel)
        dst = os.path.join(ROOT, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copyfile(src, dst)
        os.chmod(dst, 0o755)
        print("  + %-28s %d 字节" % (rel, os.path.getsize(dst)))
    if not os.path.isdir(os.path.join(tmp, "www")):
        die("补丁缺 www/")
    shutil.rmtree(os.path.join(ROOT, "www"), ignore_errors=True)
    shutil.copytree(os.path.join(tmp, "www"), os.path.join(ROOT, "www"))
    for fn in os.listdir(os.path.join(ROOT, "www", "cgi-bin")):
        os.chmod(os.path.join(ROOT, "www", "cgi-bin", fn), 0o755)
    print("  + www/  %d 个文件" % sum(len(f) for _, _, f in os.walk(os.path.join(ROOT, "www"))))

    log("4/8 建启动软链（Linux 原生 ln -s）")
    for name, target in (("S45sshen", "../init.d/sshen"), ("S97webui", "../init.d/webui")):
        p = os.path.join(ROOT, "etc", "rc.d", name)
        if os.path.lexists(p):
            os.remove(p)
        os.symlink(target, p)
        print("  %s -> %s  (%s)" % (p.replace(ROOT, ""), target, os.readlink(p)))

    log("5/8 关键文件与权限自检")
    checks = ["bin/busybox", "sbin/init", "etc/rc.common", "etc/init.d/dropbear",
              "usr/bin/busybox-web", "etc/init.d/sshen", "etc/init.d/webui",
              "www/index.html", "www/cgi-bin/api_config.sh", "dev/console"]
    miss = []
    for c in checks:
        p = os.path.join(ROOT, c)
        if not os.path.lexists(p):
            miss.append(c)
            continue
        st = os.lstat(p)
        print("  %-28s %s  %s" % (c, oct(stat.S_IMODE(st.st_mode)),
                                  "软链" if stat.S_ISLNK(st.st_mode) else
                                  "设备" if stat.S_ISCHR(st.st_mode) else
                                  "目录" if stat.S_ISDIR(st.st_mode) else "文件"))
    if miss:
        die("缺关键文件：%s" % ", ".join(miss))
    # 二进制必须可执行，且是 32 位 ARM
    with open(os.path.join(ROOT, "usr/bin/busybox-web"), "rb") as f:
        head = f.read(20)
    if head[:4] != b"\x7fELF" or head[4] != 1:
        die("busybox-web 不是 32 位 ELF（本机用户态是 armhf）")
    print("  busybox-web ELF 32bit ARM  %s" % OK)

    log("6/8 重打包")
    if os.path.exists(RAW):
        os.remove(RAW)
    run(["mksquashfs", ROOT, RAW, "-comp", "xz", "-b", "131072",
         "-no-xattrs", "-noappend", "-all-root", "-no-progress"])
    rsize = os.path.getsize(RAW)
    print("  原始 %d 字节（%.2fMB），上限 %d，余量 %d"
          % (rsize, rsize / 1048576.0, PART, PART - rsize))
    if rsize > PART:
        die("超出 32MB，不能写")

    log("7/8 补齐到 32MB")
    shutil.copyfile(RAW, OUT)
    with open(OUT, "r+b") as f:
        f.truncate(PART)
    print("  %s  %d 字节  MD5 %s" % (OUT, os.path.getsize(OUT), md5(OUT)))
    os.remove(RAW)

    log("8/8 反向校验（重新解包，逐条比对）")
    # 关键：目标目录必须不存在，否则 unsquashfs 4.3 静默解 0 个文件
    ver = os.path.join(tempfile.mkdtemp(), "root")
    run(["unsquashfs", "-d", ver, OUT])
    if not os.path.isfile(os.path.join(ver, "bin", "busybox")):
        die("校验解包失败：%s 为空" % ver)
    new = listing(OUT)

    problems = []
    # 8.1 原镜像每个条目都必须还在，且类型/权限/软链目标一致
    for path, (mode, kind, tgt) in orig.items():
        if path not in new:
            problems.append("丢失 %s" % path)
            continue
        nmode, nkind, ntgt = new[path]
        if kind != nkind:
            problems.append("类型变了 %s: %s->%s" % (path, kind, nkind))
        elif mode != nmode:
            problems.append("权限变了 %s: %s->%s" % (path, mode, nmode))
        elif kind == "l" and tgt != ntgt:
            problems.append("软链目标变了 %s: %s->%s" % (path, tgt, ntgt))
        elif kind == "f":
            a = os.path.join(ROOT, path)
            b = os.path.join(ver, path)
            if not os.path.isfile(b):
                problems.append("未解出 %s" % path)
            elif os.path.getsize(a) != os.path.getsize(b) or md5(a) != md5(b):
                problems.append("内容不同 %s" % path)
    # 8.2 新增文件也要在
    for path in ("etc/rc.d/S45sshen", "etc/rc.d/S97webui", "usr/bin/busybox-web",
                 "www/index.html", "etc/init.d/sshen"):
        if path not in new:
            problems.append("新增缺失 %s" % path)

    print("  原条目 %d，新条目 %d" % (len(orig), len(new)))
    if problems:
        for p in problems[:40]:
            print("  %s %s" % (BAD, p))
        die("共 %d 处差异，镜像不可用" % len(problems))
    print("  %s 全部一致：权限 / 类型 / 内容 / 软链目标 0 处差异" % OK)

    shutil.rmtree(ver, ignore_errors=True)
    shutil.rmtree(tmp, ignore_errors=True)

    log("完成")
    print("镜像：%s" % OUT)
    print("MD5 ：%s" % md5(OUT))
    print("下一步：拉回本地 → 传回音箱 /tmp → dd 写 /dev/mtdblock4")


if __name__ == "__main__":
    main()
