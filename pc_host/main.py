import asyncio
import ctypes
import importlib.util
import json
import os
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

# 核心优化 1：开局直接把 Python 进程提为 Windows 高优先级，防止 3A 游戏抢占
try:
    # 0x00000080 为 HIGH_PRIORITY_CLASS
    ctypes.windll.kernel32.SetPriorityClass(ctypes.windll.kernel32.GetCurrentProcess(), 0x00000080)
    print("[系统调度] 已成功将后台服务提升至高优先级！")
except Exception:
    pass

sys.path.insert(0, os.path.dirname(__file__))
from core.plugin_base import PCActionPlugin
from core.usbmux import connect_iphone_port

WIFI_CONTROL_PORT = 9001
USB_PORT = 9002

def get_lan_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        return "127.0.0.1"

def load_plugins() -> list[PCActionPlugin]:
    plugins = []
    plugin_dir = os.path.join(os.path.dirname(__file__), "plugins")
    if not os.path.exists(plugin_dir):
        return plugins
    for fname in os.listdir(plugin_dir):
        if fname.endswith(".py") and not fname.startswith("_"):
            path = os.path.join(plugin_dir, fname)
            spec = importlib.util.spec_from_file_location(fname[:-3], path)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            for attr in dir(mod):
                obj = getattr(mod, attr)
                if isinstance(obj, type) and issubclass(obj, PCActionPlugin) and obj is not PCActionPlugin:
                    plugins.append(obj())
                    print(f"[插件已加载] {obj.name}")
    return plugins

def parse_sdp_sps_pps(sdp_path: str):
    if not os.path.exists(sdp_path):
        return None, None
    try:
        text = open(sdp_path, "r", encoding="utf-8", errors="ignore").read()
        m = re.search(r"sprop-parameter-sets=([^;\r\n]+)", text)
        if m:
            parts = m.group(1).split(",")
            if len(parts) >= 2:
                return parts[0].strip(), parts[1].strip()
    except Exception:
        pass
    return None, None

def start_ffmpeg_rtp(target_ip: str, rtp_port: int, sdp_path: str):
    # 核心优化 2：专为 3A 游戏优化，增大流控水库，关闭自作聪明的 AQ 算法，永不因特效而顿挫
    cmd = [
        "ffmpeg", "-hide_banner", "-loglevel", "error",
        "-fflags", "nobuffer",
        "-flags", "low_delay",
        "-init_hw_device", "d3d11va",
        "-f", "lavfi", "-i", "ddagrab=framerate=60:draw_mouse=1",
        "-c:v", "h264_nvenc",
        "-preset", "p1",
        "-tune", "ull",
        "-zerolatency", "1",
        "-rc", "cbr",
        "-b:v", "8M",
        "-maxrate", "10M",
        "-bufsize", "4M",              # 从狭窄的 500k 扩容到 4M，彻底接纳 3A 游戏复杂场景
        "-spatial-aq", "0",            # 关闭空间自适应，杜绝草地特效突发暴涨
        "-temporal-aq", "0",           # 关闭时间自适应，杜绝动态卡死
        "-bf", "0",
        "-g", "30",                    # 每 0.5 秒一个关键帧，极速防丢包
        "-forced-idr", "1",
        "-flags", "+global_header",
        "-bsf:v", "dump_extra",
        "-flush_packets", "1",
        "-f", "rtp", "-sdp_file", sdp_path,
        f"rtp://{target_ip}:{rtp_port}?pkt_size=1316"
    ]
    # 给 FFmpeg 进程也拉满 Windows 优先权
    return subprocess.Popen(cmd, creationflags=subprocess.HIGH_PRIORITY_CLASS)

async def handle_wifi_phone(reader: asyncio.StreamReader, writer: asyncio.StreamWriter, plugins: list[PCActionPlugin]):
    peer = writer.get_extra_info("peername")
    phone_ip = peer[0]
    print(f"\n[Wi-Fi 已连接] {phone_ip}:{peer[1]}")
    ffmpeg_proc = None
    sdp_path = os.path.join(tempfile.gettempdir(), "screenai_wifi.sdp")
    if os.path.exists(sdp_path):
        try: os.remove(sdp_path)
        except Exception: pass

    try:
        while True:
            line = await reader.readline()
            if not line:
                break
            msg = json.loads(line.decode("utf-8"))
            cmd = msg.get("cmd")
            if cmd == "START":
                rtp_port = int(msg.get("rtp_port", 9000))
                if ffmpeg_proc:
                    ffmpeg_proc.terminate()
                ffmpeg_proc = start_ffmpeg_rtp(phone_ip, rtp_port, sdp_path)
                print(f"[Wi-Fi 推流启动] -> {phone_ip}:{rtp_port}")
                for _ in range(40):
                    sps, pps = parse_sdp_sps_pps(sdp_path)
                    if sps and pps:
                        cfg = json.dumps({"cmd": "CONFIG", "sps": sps, "pps": pps}) + "\n"
                        writer.write(cfg.encode("utf-8"))
                        await writer.drain()
                        break
                    await asyncio.sleep(0.05)
            elif cmd == "VISION_RESULT":
                payload = msg.get("payload", {})
                for p in plugins:
                    await p.on_vision_result(payload)
    except Exception as e:
        print(f"[Wi-Fi 断开] {e}")
    finally:
        if ffmpeg_proc:
            ffmpeg_proc.terminate()
            print("[Wi-Fi 推流已停止]")
        writer.close()

def usb_watcher_thread(loop: asyncio.AbstractEventLoop, plugins: list[PCActionPlugin]):
    while True:
        usb_sock = connect_iphone_port(USB_PORT)
        if usb_sock is None:
            time.sleep(1.2)
            continue

        print("\n[USB 数据线已直连！] 开始有线极速推流...")
        udp_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            udp_sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16 * 1024 * 1024)
        except Exception:
            pass
        udp_sock.bind(("127.0.0.1", 0))
        udp_sock.setblocking(False)
        local_rtp_port = udp_sock.getsockname()[1]

        sdp_path = os.path.join(tempfile.gettempdir(), "screenai_usb.sdp")
        if os.path.exists(sdp_path):
            try: os.remove(sdp_path)
            except Exception: pass

        ffmpeg_proc = start_ffmpeg_rtp("127.0.0.1", local_rtp_port, sdp_path)
        stop_event = threading.Event()
        send_lock = threading.Lock()

        def send_frame(msg_type: int, data: bytes):
            pkt = bytes([msg_type]) + struct.pack(">I", len(data)) + data
            with send_lock:
                usb_sock.sendall(pkt)

        def usb_reader():
            try:
                while not stop_event.is_set():
                    hdr = bytearray()
                    while len(hdr) < 5:
                        chunk = usb_sock.recv(5 - len(hdr))
                        if not chunk:
                            return
                        hdr.extend(chunk)
                    mtype = hdr[0]
                    mlen = struct.unpack(">I", hdr[1:5])[0]
                    body = bytearray()
                    while len(body) < mlen:
                        chunk = usb_sock.recv(mlen - len(body))
                        if not chunk:
                            return
                        body.extend(chunk)
                    if mtype == 1:
                        msg = json.loads(body.decode("utf-8"))
                        if msg.get("cmd") == "VISION_RESULT":
                            payload = msg.get("payload", {})
                            for p in plugins:
                                asyncio.run_coroutine_threadsafe(p.on_vision_result(payload), loop)
            except Exception:
                pass
            finally:
                stop_event.set()

        t_reader = threading.Thread(target=usb_reader, daemon=True)
        t_reader.start()

        for _ in range(40):
            sps, pps = parse_sdp_sps_pps(sdp_path)
            if sps and pps:
                cfg = json.dumps({"cmd": "CONFIG", "sps": sps, "pps": pps}).encode("utf-8")
                try:
                    send_frame(1, cfg)
                except Exception:
                    stop_event.set()
                break
            time.sleep(0.05)

        # 核心优化 3：极速直通，不再让数据包在内存里多逗留半毫秒
        try:
            while not stop_event.is_set():
                readable, _, _ = select.select([udp_sock], [], [], 0.5)
                if not readable:
                    if ffmpeg_proc.poll() is not None:
                        break
                    continue
                batch = bytearray()
                for _ in range(128):
                    try:
                        rtp_data, _ = udp_sock.recvfrom(4096)
                        batch.extend(b"\x02")
                        batch.extend(struct.pack(">I", len(rtp_data)))
                        batch.extend(rtp_data)
                    except BlockingIOError:
                        break
                if batch:
                    with send_lock:
                        usb_sock.sendall(batch)
        except Exception:
            pass
        finally:
            stop_event.set()
            ffmpeg_proc.terminate()
            udp_sock.close()
            usb_sock.close()
            print("[USB 推流已停止] 等待下一次连接...")
            time.sleep(1.0)

async def main():
    plugins = load_plugins()
    loop = asyncio.get_running_loop()
    threading.Thread(target=usb_watcher_thread, args=(loop, plugins), daemon=True).start()

    lan_ip = get_lan_ip()
    try:
        server = await asyncio.start_server(lambda r, w: handle_wifi_phone(r, w, plugins), "0.0.0.0", WIFI_CONTROL_PORT)
    except OSError as e:
        print(f"\n[启动失败] 端口 {WIFI_CONTROL_PORT} 被占用了: {e}")
        print("请在终端运行：taskkill /F /IM python.exe 清理后台，然后再试！")
        return

    print("=" * 52)
    print("  ScreenAI PC 服务已启动（3A游戏专属抗卡顿版）！")
    print(f"  [Wi-Fi 模式] 手机填 IP: {lan_ip} (或热点 192.168.137.1)")
    print("  [USB 模式]   插上数据线，手机点“开启USB”即可！")
    print("=" * 52)
    async with server:
        await server.serve_forever()

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("\n已退出。")