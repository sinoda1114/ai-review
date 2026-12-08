#!/usr/bin/env python3
"""Devin の外への通信を絞る、手元の CONNECT プロキシ（標準ライブラリのみ）。

使い方:
  egress-proxy.py --port-file <file> --allow <ホスト名> [--allow …] [--log <file>] [--parent-pid <pid>]

127.0.0.1 の空いたポートで待ち受け、そのポート番号を --port-file に書く（書き終えてから名前を付け替える）。
受け付けるのは `CONNECT <host>:443` だけで、<host> が --allow のどれかと
一致する（サブドメインは含めない）ときだけ、名前を引いて 443 番へつなぐ。それ以外（ほかのホスト・ほかのポート・IP アドレスの直書き・
CONNECT 以外の要求）は 403 を返して切る。--log には、通した・断った宛先を 1 行ずつ書く（中身は書かない）。
--parent-pid のプロセスが終わったら、自分も終わる（呼び出し側の後片づけが漏れても残らない）。

Devin は sandbox-exec で 127.0.0.1 のこのポートへの通信だけを許され、HTTPS_PROXY でここを通る。
許したシェルの組み込み（/dev/tcp）でほかのホストへ直接つなぐことはできず、ここを通しても許したホストにしか届かない。
"""
import argparse
import ipaddress
import os
import re
import select
import socket
import sys
import threading
import time

_MAX_HEADER = 8192
_HOST = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,62}[A-Za-z0-9])?)+$")


def allowed(host, allow):
    """host が allow のどれかと一致すれば真（サブドメインは含めない）。IP アドレスの直書きは断る"""
    h = host.lower().rstrip(".")
    if not _HOST.match(h):
        return False
    try:
        ipaddress.ip_address(h)
        return False
    except ValueError:
        pass
    return h in allow


def parse_connect(head):
    """要求の先頭の行から CONNECT の宛先 (host, port) を取る。取れなければ None"""
    line = head.split(b"\r\n", 1)[0].decode("latin-1")
    m = re.match(r"^CONNECT ([^\s:]+):(\d{1,5}) HTTP/1\.[01]$", line)
    if not m:
        return None
    return m.group(1), int(m.group(2))


class Proxy:
    def __init__(self, allow, log):
        self.allow = [a.lower().strip(".") for a in allow if a.strip(".")]
        self.lock = threading.Lock()
        # 記録のファイルは起動時に 1 度だけ開き、その記述子に書き続ける（Devin の書けるフォルダにあるので、後から
        # リンクに替えられても辿らない。開くときもリンクを辿らない）
        self.fd = None
        if log:
            self.fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0), 0o600)

    def note(self, msg):
        if self.fd is None:
            return
        with self.lock:
            try:
                os.write(self.fd, (msg + "\n").encode("utf-8"))
            except OSError:
                pass

    def handle(self, c):
        u = None
        try:
            c.settimeout(30)
            head = b""
            while b"\r\n\r\n" not in head:
                b = c.recv(4096)
                if not b:
                    return
                head += b
                if len(head) > _MAX_HEADER:
                    return
            dst = parse_connect(head)
            if not dst or dst[1] != 443 or not allowed(dst[0], self.allow):
                self.note("deny %s" % (("%s:%d" % dst) if dst else "non-connect"))
                c.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            u = socket.create_connection(dst, timeout=30)
            self.note("allow %s:%d" % dst)
            c.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            rest = head.split(b"\r\n\r\n", 1)[1]
            if rest:
                u.sendall(rest)
            c.settimeout(None)
            u.settimeout(None)
            self.pipe(c, u)
        except OSError:
            pass
        finally:
            for s in (c, u):
                if s is not None:
                    try:
                        s.close()
                    except OSError:
                        pass

    @staticmethod
    def pipe(a, b):
        socks = [a, b]
        while True:
            r, _, x = select.select(socks, [], socks, 600)
            if x or not r:
                return
            for s in r:
                d = s.recv(65536)
                if not d:
                    return
                (b if s is a else a).sendall(d)


def watch_parent(pid):
    """親のプロセスが終わったら、プロキシごと終わる"""
    while True:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            os._exit(0)
        except OSError:
            pass
        time.sleep(1)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port-file", required=True)
    p.add_argument("--allow", action="append", required=True)
    p.add_argument("--log", default="")
    p.add_argument("--parent-pid", type=int, default=0)
    a = p.parse_args()
    if a.parent_pid > 0:
        threading.Thread(target=watch_parent, args=(a.parent_pid,), daemon=True).start()
    proxy = Proxy(a.allow, a.log)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(64)
    tmp = a.port_file + ".part"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("%d\n" % srv.getsockname()[1])
    os.replace(tmp, a.port_file)
    while True:
        try:
            c, _ = srv.accept()
        except OSError:
            time.sleep(0.1)   # ファイル記述子が尽きたときなどに空回りしない
            continue
        threading.Thread(target=proxy.handle, args=(c,), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
