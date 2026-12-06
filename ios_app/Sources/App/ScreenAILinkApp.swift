import SwiftUI
import Combine
import CoreVideo
import UIKit

enum LinkMode: String, CaseIterable {
    case wifi = "Wi-Fi"
    case usb = "USB直连"
}

final class StreamSessionModel: ObservableObject, OverlayRenderer {
    @Published var mode: LinkMode = .usb
    @Published var pcIP: String = UserDefaults.standard.string(forKey: "last_pc_ip") ?? "192.168.137.1"
    @Published var isConnected: Bool = false
    @Published var aiEnabled: Bool = true
    @Published var latestDetections: [DetectionItem] = []
    @Published var videoAspect: CGFloat = 16.0 / 9.0
    
    let renderer = MetalVideoRenderer()
    let hub = FramePipelineHub()
    private let yoloPlugin = YOLOPlugin()
    private let network = NetworkClient()
    private let decoder = HardwareDecoder()
    private var cancellables = Set<AnyCancellable>()
    
    private var lastRenderTime: CFAbsoluteTime = 0
    private let minRenderInterval: CFAbsoluteTime = 0.05 // 画框最多每秒 20 次
    private var lastSendTime: CFAbsoluteTime = 0
    private let minSendInterval: CFAbsoluteTime = 0.20   // 关键修复：回传给电脑最多每秒 5 次，绝不堵死数据线！
    
    init() {
        hub.register(plugin: yoloPlugin)
        hub.register(renderer: self)
        
        hub.onSendResultToPC = { [weak self] payload in
            guard let self = self, self.aiEnabled else { return }
            let now = CFAbsoluteTimeGetCurrent()
            guard now - self.lastSendTime >= self.minSendInterval else { return }
            if let dets = payload.detections, !dets.isEmpty {
                self.lastSendTime = now
                self.network.sendVisionResult(payload)
            }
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
            if abs(self.videoAspect - aspect) > 0.02 {
                DispatchQueue.main.async { self.videoAspect = aspect }
            }
            self.hub.onDecodedFrame(pixelBuffer: pb, frameIndex: idx) { buffer in
                self.renderer.updateFrame(buffer)
            }
        }
        
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.refreshStream() }
            .store(in: &cancellables)
    }
    
    func setAIState(_ enabled: Bool) {
        self.aiEnabled = enabled
        self.hub.isAIEnabled = enabled
        self.yoloPlugin.isEnabled = enabled
        if !enabled {
            self.latestDetections = []
        }
    }
    
    func render(payload: VisionPayload) {
        guard self.aiEnabled else {
            if !self.latestDetections.isEmpty { self.latestDetections = [] }
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastRenderTime >= minRenderInterval else { return }
        lastRenderTime = now
        self.latestDetections = payload.detections ?? []
    }
    
    func refreshStream() {
        guard isConnected else { return }
        latestDetections = []
        decoder.reset()
        network.resetBuffers()
        if mode == .wifi {
            network.connectWiFi(pcIP: pcIP.trimmingCharacters(in: .whitespaces))
        }
    }
    
    func toggleConnection() {
        if isConnected {
            network.disconnect()
            decoder.reset()
            isConnected = false
            latestDetections = []
        } else {
            isConnected = true
            latestDetections = []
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
                .preferredColorScheme(.dark)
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
            
            if !session.latestDetections.isEmpty {
                DetectionOverlayView(detections: session.latestDetections, videoAspect: session.videoAspect)
                    .ignoresSafeArea()
            }
            
            if !hideControls {
                VStack {
                    HStack(spacing: 8) {
                        Picker("模式", selection: $session.mode) {
                            ForEach(LinkMode.allCases, id: \.self) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 130)
                        .disabled(session.isConnected)
                        
                        if session.mode == .wifi {
                            TextField("电脑IP", text: $session.pcIP)
                                .textFieldStyle(.roundedBorder)
                                .keyboardType(.decimalPad)
                                .frame(maxWidth: 120)
                                .disabled(session.isConnected)
                        }
                        
                        Button(action: session.toggleConnection) {
                            Text(session.isConnected ? "断开" : (session.mode == .usb ? "开启USB" : "连接"))
                                .font(.subheadline.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(session.isConnected ? Color.red : Color.blue)
                                .foregroundColor(.white)
                                .cornerRadius(8)
                        }
                        
                        if session.isConnected {
                            Button(action: session.refreshStream) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(Color.gray.opacity(0.4))
                                    .foregroundColor(.white)
                                    .cornerRadius(8)
                            }
                        }
                        
                        Toggle("YOLO", isOn: Binding(
                            get: { session.aiEnabled },
                            set: { session.setAIState($0) }
                        ))
                        .toggleStyle(.button)
                        .tint(.green)
                        .font(.subheadline.bold())
                        
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.black.opacity(0.72))
                    .cornerRadius(12)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    
                    Spacer()
                }
            }
        }
    }
}