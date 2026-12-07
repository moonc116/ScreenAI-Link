import Foundation
import CoreVideo
import CoreML
import Vision

final class YOLOPlugin: FrameAnalyzerPlugin {
    let pluginId = "yolo"
    var isEnabled: Bool = true
    
    // 【关键过滤网】只保留 "person"（人形），彻底屏蔽另外 79 种无关杂物！
    // 以后如果换回自己的单类别 custom.pt，把它改成 [] 空数组即可
    var allowedLabels: Set<String> = ["person"]
    
    var confidenceThreshold: Float = 0.50 // 过滤杂物后，0.50 更容易认出有掩体遮挡的角色
    var trackThreshold: Float = 0.35      // 已锁目标的防闪烁保持门槛
    var maxDetections: Int = 5
    
    private let configLock = NSLock()
    private var lastInferTime: CFAbsoluteTime = 0
    private var minInferInterval: CFAbsoluteTime = 0.028
    
    private var lockedCenter: (cx: Float, cy: Float)?
    private var missedFrames: Int = 0
    private let maxMissedFrames: Int = 3
    private let matchRadius: Float = 0.22
    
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
        
        struct Candidate {
            let item: DetectionItem
            let cx: Float
            let cy: Float
        }
        
        let candidates: [Candidate] = observations.compactMap { obs in
            guard let topLabel = obs.labels.first else { return nil }
            // 只放行 allowedLabels 里的类别（当前只放行 "person"）
            if !allowedLabels.isEmpty && !allowedLabels.contains(topLabel.identifier) {
                return nil
            }
            guard topLabel.confidence >= trackThreshold else { return nil }
            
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
        
        let highConfSorted = candidates
            .filter { $0.item.confidence >= confidenceThreshold }
            .sorted { $0.item.dist < $1.item.dist }
        
        var finalItems: [DetectionItem] = []
        var isLocked = false
        let switchMarginPx = max(16.0, imgW * 0.025)
        
        if let prev = lockedCenter {
            var matchedIdx: Int?
            var bestMove: Float = matchRadius
            for (i, c) in candidates.enumerated() {
                let ddx = c.cx - prev.cx
                let ddy = c.cy - prev.cy
                let move = sqrt(ddx * ddx + ddy * ddy)
                if move <= bestMove {
                    bestMove = move
                    matchedIdx = i
                }
            }
            
            if let idx = matchedIdx {
                let matched = candidates[idx]
                if let challenger = highConfSorted.first,
                   (challenger.item.dist + switchMarginPx) < (matched.item.dist * 0.75) {
                    lockedCenter = (challenger.cx, challenger.cy)
                    missedFrames = 0
                    isLocked = true
                    finalItems = Array(highConfSorted.prefix(maxDetections).map { $0.item })
                } else {
                    lockedCenter = (matched.cx, matched.cy)
                    missedFrames = 0
                    isLocked = true
                    var others: [DetectionItem] = []
                    for (i, c) in candidates.enumerated() where i != idx {
                        if c.item.confidence >= confidenceThreshold { others.append(c.item) }
                    }
                    others.sort { $0.dist < $1.dist }
                    finalItems = [matched.item] + Array(others.prefix(maxDetections - 1))
                }
            } else {
                missedFrames += 1
                let nearCenterChallenger = highConfSorted.first.map { $0.item.dist < imgW * 0.08 } ?? false
                if missedFrames > maxMissedFrames || nearCenterChallenger {
                    lockedCenter = nil
                    missedFrames = 0
                } else {
                    isLocked = false
                    finalItems = Array(highConfSorted.prefix(maxDetections).map { $0.item })
                }
            }
        }
        
        if lockedCenter == nil && !isLocked {
            if let first = highConfSorted.first {
                lockedCenter = (first.cx, first.cy)
                missedFrames = 0
                isLocked = true
                finalItems = Array(highConfSorted.prefix(maxDetections).map { $0.item })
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