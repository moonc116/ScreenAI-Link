import asyncio
import ctypes
import math
import time
from ctypes import wintypes
from core.plugin_base import PCActionPlugin

# ================= 1. Windows 底层鼠标控制 API =================
INPUT_MOUSE = 0
MOUSEEVENTF_MOVE = 0x0001
VK_LBUTTON = 0x01  # 鼠标左键
VK_RBUTTON = 0x02  # 鼠标右键

user32 = ctypes.windll.user32

class MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]

class INPUT(ctypes.Structure):
    class _INPUT(ctypes.Union):
        _fields_ = [("mi", MOUSEINPUT)]
    _fields_ = [
        ("type", wintypes.DWORD),
        ("_input", _INPUT),
    ]

def send_mouse_relative(dx: int, dy: int):
    ii = INPUT(
        type=INPUT_MOUSE,
        _input=INPUT._INPUT(
            mi=MOUSEINPUT(
                dx=dx,
                dy=dy,
                mouseData=0,
                dwFlags=MOUSEEVENTF_MOVE,
                time=0,
                dwExtraInfo=0
            )
        )
    )
    user32.SendInput(1, ctypes.byref(ii), ctypes.sizeof(INPUT))


# ================= 2. 鼠标跟随插件（平滑优化版） =================
class MouseFollowPlugin(PCActionPlugin):
    name = "mouse_follow"

    def __init__(self):
        # -------- 1600 DPI 推荐初始参数区 --------
        self.sensitivity = 1.0    # 基础跟随倍率（觉得慢就调大如 0.8~1.2，晃过头就调小如 0.3~0.4）
        self.deadzone = 4.0        # 死区(像素)：小于此距离不动，消除微小抖动
        self.slow_zone = 28.0      # 减速区(像素)：进入此范围内自动柔和降速
        self.smooth_rate = 38.0    # 平滑响应速度（越大越跟手，越小越顺滑柔缓，建议 25~50）
        self.max_pending = 150.0   # 单帧最大目标偏差上限
        self.max_step = 35.0       # 每 10ms 单次最大步长，防止猛甩
        self.target_timeout = 0.10 # 超过 0.1 秒没收到新目标就自动停下

        self.invert_x = False      # 左右反向开关
        self.invert_y = True      # 上下反向开关
        # ----------------------------------------

        self._pending_x = 0.0
        self._pending_y = 0.0
        self._rem_x = 0.0
        self._rem_y = 0.0
        self._last_target_time = 0.0
        self._worker_task = None
        self._was_triggered = False

        print("[MouseFollowPlugin] 已加载！(触发方式：同时按住【鼠标左键 + 右键】)")

    def _is_triggered(self) -> bool:
        """只有鼠标左键和右键同时按下时才返回 True"""
        l_down = bool(user32.GetAsyncKeyState(VK_LBUTTON) & 0x8000)
        r_down = bool(user32.GetAsyncKeyState(VK_RBUTTON) & 0x8000)
        return l_down and r_down

    def _reset_state(self):
        self._pending_x = 0.0
        self._pending_y = 0.0
        self._rem_x = 0.0
        self._rem_y = 0.0

    async def _control_loop(self):
        """约 100Hz 的异步平滑移动循环，消除低帧率顿挫感"""
        last_tick = time.monotonic()
        try:
            while True:
                await asyncio.sleep(0.01)
                now = time.monotonic()
                dt = min(0.05, max(0.001, now - last_tick))
                last_tick = now

                triggered = self._is_triggered()
                if not triggered:
                    if self._was_triggered:
                        self._reset_state()
                    self._was_triggered = False
                    continue
                self._was_triggered = True

                # 超时保护：防止手机断帧时继续漂移
                if now - self._last_target_time > self.target_timeout:
                    self._reset_state()
                    continue

                if abs(self._pending_x) < 0.01 and abs(self._pending_y) < 0.01:
                    continue

                # 指数衰减平滑拆分，与系统休眠波动无关
                alpha = 1.0 - math.exp(-self.smooth_rate * dt)
                step_x = max(-self.max_step, min(self.max_step, self._pending_x * alpha))
                step_y = max(-self.max_step, min(self.max_step, self._pending_y * alpha))

                self._pending_x -= step_x
                self._pending_y -= step_y

                # 累加小数余数，保证极小移动不丢失
                total_x = step_x + self._rem_x
                total_y = step_y + self._rem_y

                move_x = int(total_x)
                move_y = int(total_y)

                self._rem_x = total_x - move_x
                self._rem_y = total_y - move_y

                if move_x != 0 or move_y != 0:
                    send_mouse_relative(move_x, move_y)

        except asyncio.CancelledError:
            pass
        except Exception as e:
            print(f"[MouseFollowPlugin] 控制循环异常: {e}")

    async def on_vision_result(self, payload: dict):
        # 懒启动后台 100Hz 平滑协程
        if self._worker_task is None or self._worker_task.done():
            self._worker_task = asyncio.create_task(self._control_loop())

        # 平常没同时按左右键时，直接忽略所有数据
        if not self._is_triggered():
            self._reset_state()
            return

        detections = payload.get("detections") or []
        if not detections:
            return

        target = detections[0]
        px = float(target.get("px", 0.0))
        py = float(target.get("py", 0.0))
        dist = float(target.get("dist", math.hypot(px, py)))

        # 处于死区内，清空残留待移动量，保持稳定
        if dist <= self.deadzone:
            self._reset_state()
            return

        if self.invert_x:
            px = -px
        if self.invert_y:
            py = -py

        # 近距离阻尼：在 slow_zone 内平缓降速，减少在中心点来回微晃
        gain = self.sensitivity
        if self.slow_zone > self.deadzone and dist < self.slow_zone:
            ratio = (dist - self.deadzone) / (self.slow_zone - self.deadzone)
            gain *= (0.45 + 0.55 * ratio)

        self._pending_x = max(-self.max_pending, min(self.max_pending, px * gain))
        self._pending_y = max(-self.max_pending, min(self.max_pending, py * gain))
        self._last_target_time = time.monotonic()