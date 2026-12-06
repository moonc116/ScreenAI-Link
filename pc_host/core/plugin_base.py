class PCActionPlugin:
    name = "base"

    async def on_vision_result(self, payload: dict):
        """【预留空位】当收到手机端 YOLO 或其他 AI 插件发回的实时数据时触发"""
        pass