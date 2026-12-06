import asyncio
import base64
import importlib.util
import json
import os
import re
import socket
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(__file__))
from core.plugin_base import PCActionPlugin

CONTROL_PORT = 9001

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
    text = open(sdp_path, "r", encoding="utf-8", errors="ignore").read()
    m = re.search(r"sprop-parameter-sets=([^;\r\n]+)", text)
    if not m:
        return None, None
    parts = m.group(1).split(",")
    if len(parts) >= 2:
        return parts[0].strip(), parts[1].strip()
    return None, None

def start_ffmpeg_rtp(phone_ip: str, rtp_port: int, sdp_path: str):
    cmd = [
        "ffmpeg", "-hide_banner", "-loglevel", "error",
        "-fflags", "nobuffer",
        "-init_hw_device", "d3d11va",
        "-f", "lavfi", "-i", "ddagrab=framerate=60:draw_mouse=1",
        "-c:v", "h264_nvenc",
        "-preset", "p1",
        "-tune", "ull",
        "-zerolatency", "1",
        "-bf", "0",
        "-g", "60",
        "-forced-idr", "1",
        "-b:v", "8M", "-maxrate", "10M", "-bufsize", "2M",
        "-flags", "+global_header",
        "-bsf:v", "dump_extra",
        "-flush_packets", "1",
        "-f", "rtp", "-sdp_file", sdp_path,
        f"rtp://{phone_ip}:{rtp_port}?pkt_size=1316"
    ]
    return subprocess.Popen(cmd)

async def handle_phone(reader: asyncio.StreamReader, writer: asyncio.StreamWriter, plugins: list[PCActionPlugin]):
    peer = writer.get_extra_info("peername")
    phone_ip = peer[0]
    print(f"\n[手机已连接] {phone_ip}:{peer[1]}")
    ffmpeg_proc = None
    sdp_path = os.path.join(tempfile.gettempdir(), "screenai_stream.sdp")
    if os.path.exists(sdp_path):
        os.remove(sdp_path)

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
                print(f"[推流启动] -> {phone_ip}:{rtp_port} (60fps NVENC ULL)")

                # 等待最多 2 秒让 FFmpeg 生成 SDP，并把 SPS/PPS 通过可靠 TCP 发给手机兜底
                for _ in range(40):
                    sps, pps = parse_sdp_sps_pps(sdp_path)
                    if sps and pps:
                        cfg = json.dumps({"cmd": "CONFIG", "sps": sps, "pps": pps}) + "\n"
                        writer.write(cfg.encode("utf-8"))
                        await writer.drain()
                        print("[解码参数已同步] SPS/PPS 已发送给手机")
                        break
                    await asyncio.sleep(0.05)

            elif cmd == "VISION_RESULT":
                payload = msg.get("payload", {})
                for p in plugins:
                    await p.on_vision_result(payload)
    except Exception as e:
        print(f"[连接异常] {e}")
    finally:
        if ffmpeg_proc:
            ffmpeg_proc.terminate()
            print("[推流已停止]")
        writer.close()

async def main():
    plugins = load_plugins()
    lan_ip = get_lan_ip()
    server = await asyncio.start_server(lambda r, w: handle_phone(r, w, plugins), "0.0.0.0", CONTROL_PORT)
    print("=" * 45)
    print(f"  ScreenAI PC 服务已启动！")
    print(f"  请在 iPhone App 中输入此 IP: {lan_ip}")
    print("=" * 45)
    async with server:
        await server.serve_forever()

if __name__ == "__main__":
    asyncio.run(main())