import plistlib
import socket
import struct

USBMUXD_ADDR = ("127.0.0.1", 27015)

def _send_plist(sock: socket.socket, payload: dict, tag: int = 1):
    body = plistlib.dumps(payload)
    header = struct.pack("<IIII", 16 + len(body), 1, 8, tag)
    sock.sendall(header + body)

def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("usbmuxd 连接已断开")
        buf.extend(chunk)
    return bytes(buf)

def _recv_plist(sock: socket.socket) -> dict:
    hdr = _recv_exact(sock, 16)
    total_len, _, _, _ = struct.unpack("<IIII", hdr)
    body = _recv_exact(sock, total_len - 16)
    return plistlib.loads(body)

def find_usb_device_id() -> int | None:
    try:
        with socket.create_connection(USBMUXD_ADDR, timeout=2) as s:
            _send_plist(s, {
                "MessageType": "ListDevices",
                "ClientVersionString": "ScreenAI-1.0",
                "ProgName": "ScreenAI"
            })
            resp = _recv_plist(s)
            for dev in resp.get("DeviceList", []):
                props = dev.get("Properties", {})
                if props.get("ConnectionType") == "USB":
                    return int(dev["DeviceID"])
    except Exception:
        return None
    return None

def connect_iphone_port(port: int) -> socket.socket | None:
    dev_id = find_usb_device_id()
    if dev_id is None:
        return None
    s = socket.create_connection(USBMUXD_ADDR, timeout=3)
    try:
        _send_plist(s, {
            "MessageType": "Connect",
            "DeviceID": dev_id,
            "PortNumber": socket.htons(port),
            "ClientVersionString": "ScreenAI-1.0",
            "ProgName": "ScreenAI"
        })
        resp = _recv_plist(s)
        if resp.get("Number", -1) != 0:
            s.close()
            return None
        s.settimeout(None)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s
    except Exception:
        s.close()
        return None