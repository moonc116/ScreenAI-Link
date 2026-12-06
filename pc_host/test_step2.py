import subprocess
import time

UDP_URL = "udp://127.0.0.1:9000"

# 1. 接收端（用 ffplay 模拟未来的手机，开一个 960x540 的小窗口，关闭所有缓冲）
ffplay_cmd = [
    "ffplay",
    "-hide_banner", "-loglevel", "error",
    "-fflags", "nobuffer",
    "-flags", "low_delay",
    "-framedrop",
    "-probesize", "32",
    "-analyzeduration", "0",
    "-an",
    "-x", "960", "-y", "540",
    "-window_title", "LowLatency_Preview (Press Q or close to stop)",
    "-f", "h264",
    UDP_URL
]

# 2. 发送端（DXGI 显卡零拷贝抓屏 + RTX 4060 极低延迟硬编码）
ffmpeg_cmd = [
    "ffmpeg",
    "-hide_banner", "-loglevel", "error",
    "-fflags", "nobuffer",
    "-init_hw_device", "d3d11va",
    "-f", "lavfi", "-i", "ddagrab=framerate=60:draw_mouse=1",
    "-c:v", "h264_nvenc",
    "-preset", "p1",          # 最快编码速度
    "-tune", "ull",           # 超低延迟模式 (Ultra Low Latency)
    "-zerolatency", "1",      # 禁用重排序延迟
    "-bf", "0",               # 禁用 B 帧
    "-g", "60",               # 每 1 秒一个关键帧
    "-forced-idr", "1",
    "-b:v", "8M",             # 码率 8Mbps（清晰且流畅）
    "-maxrate", "10M",
    "-bufsize", "2M",
    "-flush_packets", "1",    # 编完一帧立刻吐出，不攒包
    "-f", "h264",
    f"{UDP_URL}?pkt_size=1316"
]

print("正在启动本地极低延迟测试...")
player = subprocess.Popen(ffplay_cmd)
time.sleep(0.6)  # 等接收窗口准备好再开始推流
sender = subprocess.Popen(ffmpeg_cmd)

print("运行中！请把弹出的预览窗口拖到一边，不要遮挡本窗口。")
print("观察下面跳动的毫秒数字，按 Ctrl+C 结束测试：")

try:
    while player.poll() is None and sender.poll() is None:
        # 实时打印当前毫秒数，用来肉眼测延迟
        ms = int(time.time() * 1000) % 10000
        print(f"\r当前时间(毫秒): {ms:04d}   ", end="", flush=True)
        time.sleep(0.005)
finally:
    print("\n正在关闭进程...")
    sender.terminate()
    player.terminate()