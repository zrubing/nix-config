#!/usr/bin/env python3
"""neo-clip —— 把一段文本推进 browseros-neo 容器里那个 X display 的 CLIPBOARD。

为什么需要它
------------
容器里的浏览器跑在 Xvfb 上，宿主和它之间只有一条通路：noVNC（6080 → websockify
→ x11vnc → :1）。noVNC 自己的剪贴板面板能用，但要走五步：点左侧剪贴板图标 → 面板
打开（默认 visibility:hidden）→ 粘进 textarea → **让 textarea 失焦**才会触发
`change` 事件把内容发出去（noVNC 1.7 的 `UI.clipboardSend` 挂在 `change` 上，
不是 `input`）→ 点回画布按 Ctrl+V。任何一步漏掉都表现为"粘不进去"。

本命令跳过整个前端，直接用 noVNC 用的同一条 RFB 消息（`ClientCutText`）把文本
设成容器里 X 的 CLIPBOARD。之后在 noVNC 窗口里对着目标输入框按 Ctrl+V 即可 ——
粘贴由容器内的浏览器完成，读到的是它自己的 X selection。

编码
----
RFB 的 ClientCutText 名义上是 ISO-8859-1，但 noVNC 实际发送的是 UTF-8 字节流
（它把 UTF-8 字节按 latin-1 逐个塞进去），x11vnc 原样存进 selection，Chrome 再
按 UTF-8 解码。本命令与 noVNC 保持一致，所以中文能原样到达。

凭据边界
--------
不带位置参数时，文本只从 stdin 或宿主剪贴板读取，不进 argv（`ps` 里看不到）；
贴敏感内容就不要用位置参数。本命令不打印文本本身，只往 stderr 报字节数与
display 尺寸。
"""

from __future__ import annotations

import argparse
import os
import socket
import struct
import subprocess
import sys
import time

DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 6080          # 与 modules/nixos/browseros-neo-container 的 viewerPort 一致
WS_PATH = "/websockify"


def die(msg: str, code: int = 1) -> "None":
    print(f"neo-clip: {msg}", file=sys.stderr)
    raise SystemExit(code)


class WebSocket:
    """RFC 6455 的最小子集：只发/收 binary 帧，不做扩展协商。"""

    def __init__(self, host: str, port: int, path: str):
        import base64
        import os as _os

        self.sock = socket.create_connection((host, port), timeout=10)
        key = base64.b64encode(_os.urandom(16)).decode()
        self.sock.sendall(
            (
                f"GET {path} HTTP/1.1\r\n"
                f"Host: {host}:{port}\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\n"
                "Sec-WebSocket-Version: 13\r\n"
                "Sec-WebSocket-Protocol: binary\r\n"
                "\r\n"
            ).encode()
        )
        raw = b""
        while b"\r\n\r\n" not in raw:
            chunk = self.sock.recv(4096)
            if not chunk:
                die("websockify 握手中连接被关闭（noVNC 没在监听？）")
            raw += chunk
        head, _, rest = raw.partition(b"\r\n\r\n")
        status = head.split(b"\r\n")[0]
        if b" 101 " not in status + b" ":
            die(f"websockify 握手失败: {status.decode(errors='replace')}")
        self.frame_buf = rest      # 还没解析的 WS 帧字节
        self.stream = b""          # 已拼好的 RFB 字节流（帧边界与消息边界无关）

    def _send_bin(self, data: bytes) -> None:
        mask = os.urandom(4)
        n = len(data)
        if n < 126:
            hdr = struct.pack("!BB", 0x82, 0x80 | n)
        elif n < 65536:
            hdr = struct.pack("!BBH", 0x82, 0x80 | 126, n)
        else:
            hdr = struct.pack("!BBQ", 0x82, 0x80 | 127, n)
        self.sock.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def send(self, data: bytes) -> None:
        self._send_bin(data)

    def _fill_frame_buf(self, n: int) -> None:
        while len(self.frame_buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                die("RFB 会话中连接被关闭")
            self.frame_buf += chunk

    def _pump(self) -> None:
        """至少解析一个完整 WS 帧，负载追加到 stream。"""
        self._fill_frame_buf(2)
        b0, b1 = self.frame_buf[0], self.frame_buf[1]
        opcode, length, off = b0 & 0x0F, b1 & 0x7F, 2
        if length == 126:
            self._fill_frame_buf(4)
            length, off = struct.unpack("!H", self.frame_buf[2:4])[0], 4
        elif length == 127:
            self._fill_frame_buf(10)
            length, off = struct.unpack("!Q", self.frame_buf[2:10])[0], 10
        self._fill_frame_buf(off + length)
        payload = self.frame_buf[off : off + length]
        self.frame_buf = self.frame_buf[off + length :]
        if opcode == 0x8:
            die("x11vnc 关闭了 websocket")
        if opcode in (0x9, 0xA):    # ping/pong：不参与 RFB 字节流
            return
        self.stream += payload

    def recv_exact(self, n: int) -> bytes:
        while len(self.stream) < n:
            self._pump()
        out, self.stream = self.stream[:n], self.stream[n:]
        return out


def rfb_login(ws: WebSocket) -> tuple[int, int]:
    """走完 RFB 3.8 的握手（None 安全类型），返回屏幕几何。"""
    version = ws.recv_exact(12)
    if not version.startswith(b"RFB "):
        die(f"对端不是 RFB 服务: {version!r}")
    ws.send(b"RFB 003.008\n")

    n = ws.recv_exact(1)[0]
    if n == 0:
        rl = struct.unpack("!I", ws.recv_exact(4))[0]
        die(f"x11vnc 拒绝连接: {ws.recv_exact(rl).decode(errors='replace')}")
    types = ws.recv_exact(n)
    if 1 not in types:
        die(f"x11vnc 要求认证（安全类型 {list(types)}），本命令只支持 None")
    ws.send(b"\x01")

    result = ws.recv_exact(4)
    if result != b"\x00\x00\x00\x00":
        die(f"RFB SecurityResult 失败: {result!r}")

    ws.send(b"\x01")                              # ClientInit, shared=1
    hdr = ws.recv_exact(24)                       # ServerInit 定长部分
    width, height = struct.unpack("!HH", hdr[0:4])
    name_len = struct.unpack("!I", hdr[20:24])[0]
    if name_len:
        ws.recv_exact(name_len)
    return width, height


def host_clipboard() -> str:
    """读宿主剪贴板：Wayland 优先，退回 X11。都没有就报错让人改用管道。"""
    attempts = (
        ["wl-paste", "--no-newline"],
        ["xclip", "-selection", "clipboard", "-o"],
        ["xsel", "--clipboard", "--output"],
    )
    for cmd in attempts:
        try:
            out = subprocess.run(cmd, capture_output=True, timeout=5, check=False)
        except FileNotFoundError:
            continue
        if out.returncode == 0:
            return out.stdout.decode("utf-8", "replace")
    die("读不到宿主剪贴板（没有 wl-paste/xclip），请改用管道：wl-paste -n | neo-clip")


def main() -> int:
    ap = argparse.ArgumentParser(
        prog="neo-clip",
        description="把文本推进 browseros-neo 容器里 X 的 CLIPBOARD，之后在 noVNC 里 Ctrl+V。",
    )
    ap.add_argument("text", nargs="?", help="要推送的文本；省略时取 stdin 或宿主剪贴板")
    ap.add_argument("--host", default=DEFAULT_HOST, help=f"noVNC 地址（默认 {DEFAULT_HOST}）")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"noVNC 端口（默认 {DEFAULT_PORT}）")
    args = ap.parse_args()

    if args.text is not None:
        text = args.text
    elif not sys.stdin.isatty():
        text = sys.stdin.read()
        # `echo foo | neo-clip` 与 `printf` 的差别只在末尾这一个换行。
        if text.endswith("\n"):
            text = text[:-1]
    else:
        text = host_clipboard()

    if not text:
        die("文本为空，什么都没推送")

    try:
        ws = WebSocket(args.host, args.port, WS_PATH)
    except (ConnectionRefusedError, socket.timeout, OSError) as e:
        die(
            f"连不上 {args.host}:{args.port}（{e.__class__.__name__}）—— "
            "容器起来了没？systemctl status browseros-neo"
        )

    width, height = rfb_login(ws)
    payload = text.encode("utf-8")
    ws.send(b"\x06\x00\x00\x00" + struct.pack("!I", len(payload)) + payload)
    time.sleep(0.2)     # 让 x11vnc 处理完再断开；断开后 selection 由它持有
    ws.sock.close()

    print(f"neo-clip: {len(payload)} 字节 → {args.host}:{args.port}（display {width}x{height}）", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
