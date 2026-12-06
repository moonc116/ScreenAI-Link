import Foundation
import CoreVideo
import CoreML
import Vision

final class YOLOPlugin: FrameAnalyzerPlugin {
    let pluginId = "yolo"
    var isEnabled: Bool = true
    var confidenceThreshold: Float = 0.40
    
    private var vnModel: VNCoreMLModel?
    
    init() {
        loadModel()
    }
    
    private func loadModel() {
        guard let modelURL = Bundle.main.url(forResource: "Detector", withExtension: "mlmodelc") else {
            print("[YOLOPlugin] 未找到 Detector.mlmodelc")
            return
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all // 自动调用 iPhone 神经网络引擎 (ANE) + GPU
        do {
            let mlModel = try MLModel(contentsOf: modelURL, configuration: config)
            self.vnModel = try VNCoreMLModel(for: mlModel)
            print("[YOLOPlugin] CoreML 模型加载成功")
        } catch {
            print("[YOLOPlugin] 模型加载失败: \(error)")
        }
    }
    
    func process(pixelBuffer: CVPixelBuffer, frameIndex: UInt64) -> VisionPayload? {
        guard isEnabled, let vnModel = vnModel else { return nil }
        let start = CFAbsoluteTimeGetCurrent()
        
        let request = VNCoreMLRequest(model: vnModel)
        request.imageCropAndScaleOption = .scaleFit
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        let observations = (request.results as? [VNRecognizedObjectObservation]) ?? []
        let items: [DetectionItem] = observations.compactMap { obs in
            guard let topLabel = obs.labels.first, topLabel.confidence >= confidenceThreshold else { return nil }
            let b = obs.boundingBox
            // Apple Vision 原点在左下角 -> 转为常规画面左上角坐标 [0~1]
            let x = Float(b.origin.x)
            let y = Float(1.0 - b.origin.y - b.size.height)
            let w = Float(b.size.width)
            let h = Float(b.size.height)
            return DetectionItem(
                label: topLabel.identifier,
                confidence: topLabel.confidence,
                rect: [x, y, w, h]
            )
        }
        
        return VisionPayload(
            pluginId: pluginId,
            frameIndex: frameIndex,
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
            detections: items,
            customData: ["inferMs": "\(elapsedMs)"]
        )
    }
}