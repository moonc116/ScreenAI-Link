import SwiftUI
import Combine
import CoreVideo

enum LinkMode: String, CaseIterable {
    case wifi = "Wi-Fi"
    case usb = "USB直连"
}

final class StreamSessionModel: ObservableObject, OverlayRenderer {
    @Published var mode: LinkMode = .usb
    @Published var pcIP: String = UserDefaults.standard.string(forKey: "last_pc_ip") ?? "192.168.137.1"
    @Published var isConnected: Bool = false
    @Published var aiEnabled: Bool = true {
        didSet { yoloPlugin.isEnabled = aiEnabled; if !aiEnabled { latestDetections = [] } }
    }
    @Published var statusText: String = "未连接"
    @Published var inferMsText: String = "--"
    @Published var latestDetections: [DetectionItem] = []
    @Published var videoAspect: CGFloat = 16.0 / 9.0
    
    let renderer = MetalVideoRenderer()
    let hub = FramePipelineHub()
    private let yoloPlugin = YOLOPlugin()
    private let network = NetworkClient()
    private let decoder = HardwareDecoder()
    private var frameCount = 0
    private var lastFpsTime = CACurrentMediaTime()
    
    init() {
        hub.register(plugin: yoloPlugin)
        hub.register(renderer: self)
        
        hub.onSendResultToPC = { [weak self] payload in
            // 只在真正识别到目标时回传给电脑，避免空消息刷屏
            if let dets = payload.detections, !dets.isEmpty {
                self?.network.sendVisionResult(payload)
            }
        }
        network.onStatusChanged = { [weak self] txt in
            DispatchQueue.main.async { self?.statusText = txt }
        }
        network.onConfigReceived = { [weak self] sps, pps in
            self?.decoder.updateParameterSets(sps: sps, pps: pps)
        }
        network.onFrameNALsReceived = { [weak self] nals in
            self?.decoder.decodeFrame(nals: nals)
        }
        decoder.onFrameDecoded = { [weak self] pb, idx in
            guard let self = self else { return }
            let w = CGFloat(CVPixelBufferGetWidth(pb))
            let h = CGFloat(max(1, CVPixelBufferGetHeight(pb)))
            let aspect = w / h
            if abs(self.videoAspect - aspect) > 0.01 {
                DispatchQueue.main.async { self.videoAspect = aspect }
            }
            
            self.hub.onDecodedFrame(pixelBuffer: pb, frameIndex: idx) { buffer in
                self.renderer.updateFrame(buffer)
            }
            self.frameCount += 1
            let now = CACurrentMediaTime()
            if now - self.lastFpsTime >= 1.0 {
                let currentFps = self.frameCount
                self.frameCount = 0
                self.lastFpsTime = now
                DispatchQueue.main.async {
                    let tag = self.mode == .usb ? "USB" : "Wi-Fi"
                    self.statusText = "\(tag) · \(currentFps) FPS"
                }
            }
        }
    }
    
    // OverlayRenderer 协议实现：接收 AI 识别结果并刷新界面画框
    func render(payload: VisionPayload) {
        self.latestDetections = payload.detections ?? []
        if let ms = payload.customData?["inferMs"] {
            self.inferMsText = "\(ms)ms"
        }
    }
    
    func toggleConnection() {
        if isConnected {
            network.disconnect()
            isConnected = false
            latestDetections = []
        } else {
            isConnected = true
            if mode == .usb {
                network.startUSBListening()
            } else {
                UserDefaults.standard.set(pcIP, forKey: "last_pc_ip")
                network.connectWiFi(pcIP: pcIP.trimmingCharacters(in: .whitespaces))
            }
        }
    }
}

struct DetectionOverlayView: View {
    let detections: [DetectionItem]
    let videoAspect: CGFloat
    
    var body: some View {
        GeometryReader { geo in
            let viewW = geo.size.width
            let viewH = geo.size.height
            let viewAspect = viewW / max(1, viewH)
            
            // 计算 Metal 画面在屏幕中的真实区域，保证画框像素级对齐
            let drawW = videoAspect > viewAspect ? viewW : viewH * videoAspect
            let drawH = videoAspect > viewAspect ? viewW / videoAspect : viewH
            let originX = (viewW - drawW) / 2.0
            let originY = (viewH - drawH) / 2.0
            
            ZStack(alignment: .topLeading) {
                ForEach(Array(detections.enumerated()), id: \.offset) { _, det in
                    let rx = originX + CGFloat(det.rect[0]) * drawW
                    let ry = originY + CGFloat(det.rect[1]) * drawH
                    let rw = CGFloat(det.rect[2]) * drawW
                    let rh = CGFloat(det.rect[3]) * drawH
                    
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .stroke(Color.green, lineWidth: 2)
                            .frame(width: max(4, rw), height: max(4, rh))
                        
                        Text("\(det.label) \(Int(det.confidence * 100))%")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.green)
                            .offset(y: -16)
                    }
                    .offset(x: rx, y: ry)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

@main
struct ScreenAILinkApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark) // 强制深色模式，彻底解决 Wi-Fi 按钮黑字隐身问题
        }
    }
}

struct ContentView: View {
    @StateObject private var session = StreamSessionModel()
    @State private var hideControls = false
    
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MetalVideoView(renderer: session.renderer)
                .ignoresSafeArea()
                .onTapGesture {
                    if session.isConnected {
                        withAnimation { hideControls.toggle() }
                    }
                }
            
            // AI 绿色识别框叠加层
            DetectionOverlayView(detections: session.latestDetections, videoAspect: session.videoAspect)
                .ignoresSafeArea()
            
            if !hideControls {
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Picker("模式", selection: $session.mode) {
                                ForEach(LinkMode.allCases, id: \.self) { m in
                                    Text(m.rawValue).tag(m)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 150)
                            .disabled(session.isConnected)
                            
                            Spacer()
                            
                            Text("\(session.statusText) | AI:\(session.inferMsText)")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.15))
                                .cornerRadius(6)
                        }
                        
                        HStack(spacing: 8) {
                            if session.mode == .wifi {
                                TextField("电脑IP", text: $session.pcIP)
                                    .textFieldStyle(.roundedBorder)
                                    .keyboardType(.decimalPad)
                                    .disabled(session.isConnected)
                            }
                            
                            Button(action: session.toggleConnection) {
                                Text(session.isConnected ? "断开" : (session.mode == .usb ? "开启USB" : "连接"))
                                    .font(.subheadline.bold())
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(session.isConnected ? Color.red : Color.blue)
                                    .foregroundColor(.white)
                                    .cornerRadius(8)
                            }
                            
                            Toggle("YOLO", isOn: $session.aiEnabled)
                                .toggleStyle(.button)
                                .tint(.green)
                                .font(.subheadline.bold())
                            
                            Spacer()
                        }
                    }
                    .padding(10)
                    .background(Color.black.opacity(0.72))
                    .cornerRadius(12)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    
                    Spacer()
                }
            }
        }
    }
}