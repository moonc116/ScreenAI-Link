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

# ==========================================================
# 【核心调优开关区】
# ==========================================================
AUTO_ADMIN = True        # True=启动时自动申请管理员权限
SHOW_FFMPEG_STATS = False # False=安静模式(更省性能); True=打印fps/dup/drop心电图

USE_GDIGRAB = True       # True=gdigrab; False=ddagrab(显卡零拷贝)

SCREEN_W = 1920          # 显示器真实宽度
SCREEN_H = 1080          # 显示器真实高度

# 只抓屏幕中心区域 (设为 0, 0 则恢复抓全屏)
CAPTURE_W = 640
CAPTURE_H = 640

AI_INFER_FPS = 60        # 手机 YOLO 推理帧率 (建议 30 或 60)
AI_SEND_FPS = 60         # 手机回传给电脑的频率 (建议 30 或 60)
# ==========================================================

NORMAL_PRIORITY = 0x00000020
ABOVE_NORMAL_PRIORITY = 0x00008000


def ensure_admin():
    if not AUTO_ADMIN:
        return
    try:
        if ctypes.windll.shell32.IsUserAnAdmin():
            return
    except Exception:
        return

    script = os.path.abspath(__file__)
    params = " ".join([f'"{script}"'] + [f'"{a}"' for a in sys.argv[1:]])
    # 弹出 UAC 请求以管理员身份重启本脚本
    ret = ctypes.windll.shell32.ShellExecuteW(
        None, "runas", sys.executable, params, os.path.dirname(script), 1
    )
    if ret > 32:
        sys.exit(0)
    else:
        print("[提示] 未授予管理员权限，将继续以普通权限运行。")


ensure_admin()

# Python 自身只做轻量网络转发(<1% CPU)，设略高于普通即可保稳又不抢游戏 CPU
try:
    ctypes.windll.kernel32.SetPriorityClass(
        ctypes.windll.kernel32.GetCurrentProcess(), ABOVE_NORMAL_PRIORITY
    )
except Exception:
    pass

sys.path.insert(0, os.path.dirname(__file__))
try:
    from core.plugin_base import PCActionPlugin
    from core.usbmux import connect_iphone_port
except ImportError as e:
    print(f"[严重错误] 找不到 core 模块文件: {e}")
    print("请确认 core/plugin_base.py 和 core/usbmux.py 都在对应文件夹里！")
    input("按回车键退出...")
    sys.exit(1)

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
    is_roi = CAPTURE_W > 0 and CAPTURE_H > 0
    ox = (SCREEN_W - CAPTURE_W) // 2
    oy = (SCREEN_H - CAPTURE_H) // 2

    if USE_GDIGRAB:
        roi_args = ["-offset_x", str(ox), "-offset_y", str(oy), "-video_size", f"{CAPTURE_W}x{CAPTURE_H}"] if is_roi else []
        input_args = [
            "-fflags", "nobuffer",
            "-f", "gdigrab",
            "-framerate", "60",
            "-draw_mouse", "1",
            *roi_args,
            "-i", "desktop",
            "-pix_fmt", "yuv420p",
        ]
    else:
        dda_opts = "framerate=60:draw_mouse=1"
        if is_roi:
            dda_opts += f":video_size={CAPTURE_W}x{CAPTURE_H}:offset_x={ox}:offset_y={oy}"
        input_args = [
            "-fflags", "nobuffer",
            "-init_hw_device", "d3d11va",
            "-f", "lavfi",
            "-i", f"ddagrab={dda_opts}",
        ]

    bitrate = "4M" if is_roi else "8M"
    maxrate = "6M" if is_roi else "10M"
    log_args = ["-stats", "-loglevel", "warning"] if SHOW_FFMPEG_STATS else ["-loglevel", "error"]

    cmd = [
        "ffmpeg", "-hide_banner", *log_args,
        "-filter_threads", "2",  # 限制最多用 2 个线程，绝不和前台游戏抢满核 CPU
        "-threads", "2",
        *input_args,
        "-c:v", "h264_nvenc",
        "-preset", "p1",
        "-tune", "ull",
        "-zerolatency", "1",
        "-rc", "cbr",
        "-b:v", bitrate,
        "-maxrate", maxrate,
        "-bufsize", "2M" if is_roi else "4M",
        "-spatial-aq", "0",
        "-temporal-aq", "0",
        "-bf", "0",
        "-g", "30",
        "-forced-idr", "1",
        "-flags", "+global_header",
        "-bsf:v", "dump_extra",
        "-flush_packets", "1",
        "-f", "rtp", "-sdp_file", sdp_path,
        f"rtp://{target_ip}:{rtp_port}?pkt_size=1316",
    ]
    # 关键：保持普通优先级，让前台游戏始终享受 Windows 最高调度优待
    return subprocess.Popen(cmd, creationflags=NORMAL_PRIORITY)


async def handle_wifi_phone(reader: asyncio.StreamReader, writer: asyncio.StreamWriter, plugins: list[PCActionPlugin]):
    peer = writer.get_extra_info("peername")
    phone_ip = peer[0]
    print(f"\n[Wi-Fi 已连接] {phone_ip}:{peer[1]}")
    ffmpeg_proc = None
    sdp_path = os.path.join(tempfile.gettempdir(), "screenai_wifi.sdp")
    if os.path.exists(sdp_path):
        try:
            os.remove(sdp_path)
        except Exception:
            pass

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
                        cfg = json.dumps({
                            "cmd": "CONFIG",
                            "sps": sps,
                            "pps": pps,
                            "infer_fps": AI_INFER_FPS,
                            "send_fps": AI_SEND_FPS,
                        }) + "\n"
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
            try:
                os.remove(sdp_path)
            except Exception:
                pass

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
                cfg = json.dumps({
                    "cmd": "CONFIG",
                    "sps": sps,
                    "pps": pps,
                    "infer_fps": AI_INFER_FPS,
                    "send_fps": AI_SEND_FPS,
                }).encode("utf-8")
                try:
                    send_frame(1, cfg)
                except Exception:
                    stop_event.set()
                break
            time.sleep(0.05)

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
        input("按回车键退出...")
        return

    is_admin = False
    try:
        is_admin = bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:
        pass

    admin_tag = "管理员权限" if is_admin else "普通权限"
    mode_name = "gdigrab" if USE_GDIGRAB else "ddagrab"
    roi_text = f"中心 {CAPTURE_W}x{CAPTURE_H}" if (CAPTURE_W > 0 and CAPTURE_H > 0) else "全屏 1920x1080"
    print("=" * 60)
    print(f"  ScreenAI PC 服务已启动 [{admin_tag} | {mode_name} | {roi_text}]")
    print(f"  [Wi-Fi 模式] 手机填 IP: {lan_ip} (或热点 192.168.137.1)")
    print("  [USB 模式]   插上数据线，手机点“开启USB”即可！")
    print("=" * 60)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("\n已退出。")
    except Exception as e:
        print(f"\n[运行异常] {e}")
        input("按回车键退出...")