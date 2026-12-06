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
    let rect: [Float] // [x, y, w, h] 左上角归一化坐标 0~1
    let dx: Float     // 相对屏幕中心的水平比例 (-0.5 ~ +0.5，右正左负)
    let dy: Float     // 相对屏幕中心的垂直比例 (-0.5 ~ +0.5，上正下负)
    let px: Float     // 相对屏幕中心的水平像素差 (右正左负)
    let py: Float     // 相对屏幕中心的垂直像素差 (上正下负)
    let dist: Float   // 到屏幕中心的真实像素距离 (越小离中心越近)
}

protocol FrameAnalyzerPlugin: AnyObject {
    var pluginId: String { get }
    var isEnabled: Bool { get set }
    func process(pixelBuffer: CVPixelBuffer, frameIndex: UInt64) -> VisionPayload?
}

protocol OverlayRenderer: AnyObject {
    func render(payload: VisionPayload)
}