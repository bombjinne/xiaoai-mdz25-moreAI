"""用 paramiko 测试 SSH 连接小爱音箱（兼容 dropbear 2017.75 的 ssh-rsa）"""
import sys
import paramiko


def try_connect(host, user, password=None, keyfile=None):
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    t = None
    try:
        t = paramiko.Transport((host, 22))
        # 老 dropbear 只支持 ssh-rsa，把 rsa-sha2 优先级降到 ssh-rsa 之后
        try:
            t._preferred_keys = ("ssh-rsa",) + tuple(
                k for k in t._preferred_keys if k != "ssh-rsa"
            )
        except Exception:
            pass
        t.connect(username=user, password=password, pkey=keyfile)
        chan = t.open_session()
        chan.exec_command("id; uname -a; cat /proc/version; echo REMOTE_OK")
        out = b""
        while True:
            d = chan.recv(4096)
            if not d:
                break
            out += d
        print(out.decode("utf-8", "replace"))
        t.close()
        return True
    except Exception as e:
        print(f"FAIL: {type(e).__name__}: {e}")
        if t:
            try:
                t.close()
            except Exception:
                pass
        return False


if __name__ == "__main__":
    host = sys.argv[1] if len(sys.argv) > 1 else "192.168.31.49"
    print(f"== 密码认证 {host} ==")
    ok = try_connect(host, "root", password="xiaoai123")
    if not ok:
        print("== 公钥认证 ==")
        import os
        kf = os.path.expanduser("~/.ssh/id_rsa")
        pkey = paramiko.RSAKey.from_private_key_file(kf)
        try_connect(host, "root", keyfile=pkey)
