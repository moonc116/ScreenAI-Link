import Foundation
import CoreVideo
import CoreML
import Vision

final class YOLOPlugin: FrameAnalyzerPlugin {
    let pluginId = "yolo"
    var isEnabled: Bool = true
    var confidenceThreshold: Float = 0.65
    var maxDetections: Int = 5
    
    private let configLock = NSLock()
    private var lastInferTime: CFAbsoluteTime = 0
    private var minInferInterval: CFAbsoluteTime = 0.028 // 默认约 30 FPS
    
    private var vnModel: VNCoreMLModel?
    
    init() {
        loadModel()
    }
    
    func setTargetFPS(_ fps: Double) {
        configLock.lock()
        // 58fps 及以上直接 0 限制，满帧 60FPS 跑
        minInferInterval = fps >= 58 ? 0.0 : (fps > 0 ? (1.0 / fps) * 0.9 : 0.0)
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
        
        // 1. 过滤置信度 + 2. 建立以屏幕中心为 (0,0) 的坐标系
        let validItems = observations.compactMap { obs -> DetectionItem? in
            guard let topLabel = obs.labels.first, topLabel.confidence >= confidenceThreshold else { return nil }
            let b = obs.boundingBox
            let x = Float(b.origin.x)
            let y = Float(1.0 - b.origin.y - b.size.height)
            let w = Float(b.size.width)
            let h = Float(b.size.height)
            
            // 目标框中心点 (0~1)
            let cx = x + w * 0.5
            let cy = y + h * 0.5
            
            // 相对屏幕中心偏移（右正左负，上正下负）
            let dx = cx - 0.5
            let dy = 0.5 - cy
            let px = dx * imgW
            let py = dy * imgH
            let dist = sqrt(px * px + py * py)
            
            return DetectionItem(
                label: topLabel.identifier,
                confidence: topLabel.confidence,
                rect: [x, y, w, h],
                dx: dx, dy: dy, px: px, py: py, dist: dist
            )
        }
        // 3. 关键：多个目标时按离屏幕中心的距离由近到远排序，detections[0] 永远是最近的那个！
        .sorted { $0.dist < $1.dist }
        .prefix(maxDetections)
        
        return VisionPayload(
            pluginId: pluginId,
            frameIndex: frameIndex,
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
            detections: Array(validItems),
            customData: nil
        )
    }
}