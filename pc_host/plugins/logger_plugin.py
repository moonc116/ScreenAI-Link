from core.plugin_base import PCActionPlugin

class LoggerPlugin(PCActionPlugin):
    name = "logger"

    async def on_vision_result(self, payload: dict):
        detections = payload.get("detections") or []
        if detections:
            names = [f"{d['label']}({d['confidence']:.2f})" for d in detections]
            print(f"[手机AI回传] 帧#{payload.get('frameIndex')}: {', '.join(names)}")