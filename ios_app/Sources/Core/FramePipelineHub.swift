import Foundation
import CoreVideo

final class FramePipelineHub {
    private var plugins: [FrameAnalyzerPlugin] = []
    private var renderers: [OverlayRenderer] = []
    
    private let inferQueue = DispatchQueue(label: "com.screenai.infer", qos: .userInteractive)
    private let lock = NSLock()
    private var latestSlot: (buffer: CVPixelBuffer, index: UInt64)?
    private var isInferring = false
    
    // 关键物理断路器：默认开启，关掉时连任务都不准派发！
    var isAIEnabled: Bool = true {
        didSet {
            if !isAIEnabled {
                lock.lock()
                latestSlot = nil // 瞬间抽干排队池
                lock.unlock()
            }
        }
    }
    
    var onSendResultToPC: ((VisionPayload) -> Void)?
    
    func register(plugin: FrameAnalyzerPlugin) { plugins.append(plugin) }
    func register(renderer: OverlayRenderer) { renderers.append(renderer) }
    
    func onDecodedFrame(pixelBuffer: CVPixelBuffer, frameIndex: UInt64, displayNow: (CVPixelBuffer) -> Void) {
        // 轨 1：零阻塞直接送去显卡显示
        displayNow(pixelBuffer)
        
        // 关键死穴修复：如果开关已关，在此处立刻掉头返回！绝不占用任何 AI 算力！
        guard isAIEnabled else { return }
        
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
            guard isAIEnabled, let item = latestSlot else {
                isInferring = false
                latestSlot = nil
                lock.unlock()
                return
            }
            latestSlot = nil
            lock.unlock()
            
            for plugin in plugins where plugin.isEnabled {
                guard isAIEnabled else { break }
                if let payload = plugin.process(pixelBuffer: item.buffer, frameIndex: item.index) {
                    guard isAIEnabled else { break }
                    onSendResultToPC?(payload)
                    DispatchQueue.main.async {
                        self.renderers.forEach { $0.render(payload: payload) }
                    }
                }
            }
        }
    }
}