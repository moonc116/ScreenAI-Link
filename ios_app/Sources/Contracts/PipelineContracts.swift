import Foundation
import CoreVideo
import QuartzCore

struct VisionPayload: Codable {
    let pluginId: String
    let frameIndex: UInt64
    let timestampMs: Int64
    let detections: [DetectionItem]?
    let customData: [String: String]?
}

struct DetectionItem: Codable {
    let label: String
    let confidence: Float
    let rect: [Float] // [x, y, w, h] 归一化坐标 0~1
}

/// 【空位一】所有 AI 视觉插件（第5步的 YOLO、未来的 OCR/姿态等）实现此协议
protocol FrameAnalyzerPlugin: AnyObject {
    var pluginId: String { get }
    var isEnabled: Bool { get set }
    func process(pixelBuffer: CVPixelBuffer, frameIndex: UInt64) -> VisionPayload?
}

/// 【空位二】画面叠加层协议（未来画框、HUD、准星等实现此协议）
protocol OverlayRenderer: AnyObject {
    func render(payload: VisionPayload)
}