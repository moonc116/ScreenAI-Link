import os
import subprocess
import time

SAVE_DIR = r"D:\ScreenAI-Link\dataset_raw"
os.makedirs(SAVE_DIR, exist_ok=True)

print("=" * 55)
print("  ScreenAI 训练素材全自动采集器")
print("=" * 55)
print("请准备切回你的 3A 游戏窗口！")
print("倒计时 5 秒后将自动开始录制 35 秒游戏画面...")

for i in range(5, 0, -1):
    print(f"倒计时: {i} 秒...")
    time.sleep(1)

temp_video = os.path.join(SAVE_DIR, "temp_gameplay.mp4")
if os.path.exists(temp_video):
    os.remove(temp_video)

print("\n>>> 开始录制！请在游戏里正常移动、找怪、打斗 35 秒...")

# 利用 4060 录制 35 秒高画质素材
cmd_record = [
    "ffmpeg", "-hide_banner", "-loglevel", "error",
    "-init_hw_device", "d3d11va",
    "-f", "lavfi", "-i", "ddagrab=framerate=60",
    "-t", "35",
    "-c:v", "h264_nvenc", "-preset", "p1", "-b:v", "15M",
    "-y", temp_video
]
subprocess.run(cmd_record)

print(">>> 录制完成！正在自动切片为训练图片...")

# 自动每秒切 1.5 张图片，分辨率压缩为 1280x720 方便快速标注
cmd_extract = [
    "ffmpeg", "-hide_banner", "-loglevel", "error",
    "-i", temp_video,
    "-vf", "fps=1.5,scale=1280:720",
    "-q:v", "2",
    os.path.join(SAVE_DIR, "frame_%03d.jpg")
]
subprocess.run(cmd_extract)

if os.path.exists(temp_video):
    os.remove(temp_video)

count = len([f for f in os.listdir(SAVE_DIR) if f.endswith(".jpg")])
print("=" * 55)
print(f"🎉 大功告成！已成功提取出 {count} 张游戏训练截图！")
print(f"图片保存在：{SAVE_DIR}")
print("=" * 55)