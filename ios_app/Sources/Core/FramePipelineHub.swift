import Foundation
import CoreVideo

final class FramePipelineHub {
    private var plugins: [FrameAnalyzerPlugin] = []
    private var renderers: [OverlayRenderer] = []
    
    private let inferQueue = DispatchQueue(label: "com.screenai.infer", qos: .userInteractive)
    private let lock = NSLock()
    private var latestSlot: (buffer: CVPixelBuffer, index: UInt64)?
    private var isInferring = false
    
    var onSendResultToPC: ((VisionPayload) -> Void)?
    
    func register(plugin: FrameAnalyzerPlugin) { plugins.append(plugin) }
    func register(renderer: OverlayRenderer) { renderers.append(renderer) }
    
    func onDecodedFrame(pixelBuffer: CVPixelBuffer, frameIndex: UInt64, displayNow: (CVPixelBuffer) -> Void) {
        // 轨 1：零阻塞立刻交给 Metal 上屏
        displayNow(pixelBuffer)
        
        // 轨 2：如果没有激活的 AI 插件，直接跳过不占用算力
        let hasActivePlugin = plugins.contains { $0.isEnabled }
        guard hasActivePlugin else { return }
        
        lock.lock()
        latestSlot = (pixelBuffer, frameIndex)
        let shouldStart = !isInferring
        if shouldStart { isInferring = true }
        lock.unlock()
        
        if shouldStart {
            inferQueue.async { [weak self] in self?.runLoop() }
        }
    }
    
    private func runLoop() {
        while true {
            lock.lock()
            guard let item = latestSlot else {
                isInferring = false
                lock.unlock()
                return
            }
            latestSlot = nil
            lock.unlock()
            
            for plugin in plugins where plugin.isEnabled {
                if let payload = plugin.process(pixelBuffer: item.buffer, frameIndex: item.index) {
                    onSendResultToPC?(payload)
                    DispatchQueue.main.async {
                        self.renderers.forEach { $0.render(payload: payload) }
                    }
                }
            }
        }
    }
}