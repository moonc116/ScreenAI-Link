import Foundation
import CoreVideo
import CoreML
import Vision

final class YOLOPlugin: FrameAnalyzerPlugin {
    let pluginId = "yolo"
    var isEnabled: Bool = true
    var confidenceThreshold: Float = 0.65 // 新锁定目标的高门槛
    var trackThreshold: Float = 0.45      // 已锁定目标的防闪烁保持门槛
    var maxDetections: Int = 5
    
    private let configLock = NSLock()
    private var lastInferTime: CFAbsoluteTime = 0
    private var minInferInterval: CFAbsoluteTime = 0.028
    
    // 目标连续锁死状态记忆
    private var lockedCenter: (cx: Float, cy: Float)?
    private var missedFrames: Int = 0
    private let maxMissedFrames: Int = 6  // 连续丢失超过 6 帧才正式解锁换人
    private let matchRadius: Float = 0.22 // 帧间允许目标移动的最大归一化半径
    
    private var vnModel: VNCoreMLModel?
    
    init() {
        loadModel()
    }
    
    func setTargetFPS(_ fps: Double) {
        configLock.lock()
        minInferInterval = fps >= 58 ? 0.0 : (fps > 0 ? (1.0 / fps) * 0.9 : 0.0)
        configLock.unlock()
    }
    
    func resetLock() {
        configLock.lock()
        lockedCenter = nil
        missedFrames = 0
        configLock.unlock()
    }
    
    private func loadModel() {
        guard let modelURL = Bundle.main.url(forResource: "Detector", withExtension: "mlmodelc") else { return }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        do {
            let mlModel = try MLModel(contentsOf: modelURL, configuration: config)
            self.vnModel = try VNCoreMLModel(for: mlModel)
        } catch {}
    }
    
    func process(pixelBuffer: CVPixelBuffer, frameIndex: UInt64) -> VisionPayload? {
        guard isEnabled, let vnModel = vnModel else { return nil }
        
        configLock.lock()
        let interval = minInferInterval
        configLock.unlock()
        
        let now = CFAbsoluteTimeGetCurrent()
        // 如果暂停/重连超过 0.5 秒，自动清空旧的锁定记忆
        if now - lastInferTime > 0.5 {
            lockedCenter = nil
            missedFrames = 0
        }
        if interval > 0 && (now - lastInferTime) < interval { return nil }
        lastInferTime = now
        
        let request = VNCoreMLRequest(model: vnModel)
        request.imageCropAndScaleOption = .scaleFit
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        
        let imgW = Float(CVPixelBufferGetWidth(pixelBuffer))
        let imgH = Float(CVPixelBufferGetHeight(pixelBuffer))
        let observations = (request.results as? [VNRecognizedObjectObservation]) ?? []
        
        // 先收集所有 >= trackThreshold(0.45) 的候选框
        struct Candidate {
            let item: DetectionItem
            let cx: Float
            let cy: Float
        }
        
        let candidates: [Candidate] = observations.compactMap { obs in
            guard let topLabel = obs.labels.first, topLabel.confidence >= trackThreshold else { return nil }
            let b = obs.boundingBox
            let x = Float(b.origin.x)
            let y = Float(1.0 - b.origin.y - b.size.height)
            let w = Float(b.size.width)
            let h = Float(b.size.height)
            let cx = x + w * 0.5
            let cy = y + h * 0.5
            let dx = cx - 0.5
            let dy = 0.5 - cy
            let px = dx * imgW
            let py = dy * imgH
            let dist = sqrt(px * px + py * py)
            let item = DetectionItem(
                label: topLabel.identifier, confidence: topLabel.confidence,
                rect: [x, y, w, h], dx: dx, dy: dy, px: px, py: py, dist: dist
            )
            return Candidate(item: item, cx: cx, cy: cy)
        }
        
        var finalItems: [DetectionItem] = []
        var isLocked = false
        
        // 情况 A：当前已经锁定了某一个目标，优先在它上一帧位置附近找回它！
        if let prev = lockedCenter {
            var bestIdx: Int?
            var bestMoveDist: Float = matchRadius
            for (i, c) in candidates.enumerated() {
                let ddx = c.cx - prev.cx
                let ddy = c.cy - prev.cy
                let moveDist = sqrt(ddx * ddx + ddy * ddy)
                if moveDist <= bestMoveDist {
                    bestMoveDist = moveDist
                    bestIdx = i
                }
            }
            
            if let matchIdx = bestIdx {
                // 成功咬住同一个目标！更新记忆坐标，把它放在第 0 位
                let matched = candidates[matchIdx]
                lockedCenter = (matched.cx, matched.cy)
                missedFrames = 0
                isLocked = true
                
                var others: [DetectionItem] = []
                for (i, c) in candidates.enumerated() where i != matchIdx {
                    if c.item.confidence >= confidenceThreshold {
                        others.append(c.item)
                    }
                }
                others.sort { $0.dist < $1.dist }
                finalItems = [matched.item] + Array(others.prefix(maxDetections - 1))
            } else {
                // 这一帧没找到它（可能被挡住或模糊了）
                missedFrames += 1
                if missedFrames <= maxMissedFrames {
                    // 还在宽容记忆期内：绝不让旁边的绿框抢走黄色锁定！
                    isLocked = false
                    finalItems = candidates
                        .filter { $0.item.confidence >= confidenceThreshold }
                        .map { $0.item }
                        .sorted { $0.dist < $1.dist }
                        .prefix(maxDetections)
                        .map { $0 }
                } else {
                    // 超过 6 帧彻底消失，正式解除锁定！
                    lockedCenter = nil
                    missedFrames = 0
                }
            }
        }
        
        // 情况 B：当前处于未锁定状态，从高分框里选离屏幕中心最近的那个锁定！
        if lockedCenter == nil && !isLocked {
            let highConf = candidates
                .filter { $0.item.confidence >= confidenceThreshold }
                .sorted { $0.item.dist < $1.item.dist }
            if let first = highConf.first {
                lockedCenter = (first.cx, first.cy)
                missedFrames = 0
                isLocked = true
                finalItems = Array(highConf.prefix(maxDetections).map { $0.item })
            }
        }
        
        return VisionPayload(
            pluginId: pluginId,
            frameIndex: frameIndex,
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
            detections: finalItems,
            customData: ["locked": isLocked ? "1" : "0"]
        )
    }
}