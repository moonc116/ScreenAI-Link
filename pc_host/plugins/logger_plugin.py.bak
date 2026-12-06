import time
from core.plugin_base import PCActionPlugin

class LoggerPlugin(PCActionPlugin):
    name = "logger"

    def __init__(self):
        self.last_print = 0.0

    async def on_vision_result(self, payload: dict):
        detections = payload.get("detections") or []
        if not detections:
            return
        # detections[0] 已经是手机排好序、离屏幕中心最近的那个目标！
        target = detections[0]
        now = time.monotonic()
        if now - self.last_print >= 0.25:  # 终端每秒最多打 4 行，防止文字刷屏卡住
            self.last_print = now
            px = target.get("px", 0.0)
            py = target.get("py", 0.0)
            dist = target.get("dist", 0.0)
            print(
                f"\n[锁定最近目标(共{len(detections)}个)] "
                f"中心偏差 X={px:+.0f}px, Y={py:+.0f}px, 直线距离={dist:.0f}px"
            )