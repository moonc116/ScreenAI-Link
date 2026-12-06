import SwiftUI
import Combine

enum LinkMode: String, CaseIterable {
    case wifi = "Wi-Fi"
    case usb = "USB直连"
}

final class StreamSessionModel: ObservableObject {
    @Published var mode: LinkMode = .usb
    @Published var pcIP: String = UserDefaults.standard.string(forKey: "last_pc_ip") ?? "192.168.137.1"
    @Published var isConnected: Bool = false
    @Published var statusText: String = "未连接"
    @Published var fps: Int = 0
    
    let renderer = MetalVideoRenderer()
    let hub = FramePipelineHub()
    private let network = NetworkClient()
    private let decoder = HardwareDecoder()
    private var frameCount = 0
    private var lastFpsTime = CACurrentMediaTime()
    
    init() {
        hub.onSendResultToPC = { [weak self] payload in
            self?.network.sendVisionResult(payload)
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
                    self.fps = currentFps
                    let tag = self.mode == .usb ? "USB" : "Wi-Fi"
                    self.statusText = "\(tag) · \(currentFps) FPS"
                }
            }
        }
    }
    
    func toggleConnection() {
        if isConnected {
            network.disconnect()
            isConnected = false
            fps = 0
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

@main
struct ScreenAILinkApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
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
            
            if !hideControls {
                VStack {
                    HStack(spacing: 8) {
                        Picker("模式", selection: $session.mode) {
                            ForEach(LinkMode.allCases, id: \.self) { m in
                                Text(m.rawValue).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 135)
                        .disabled(session.isConnected)
                        
                        if session.mode == .wifi {
                            TextField("电脑IP", text: $session.pcIP)
                                .textFieldStyle(.roundedBorder)
                                .keyboardType(.decimalPad)
                                .frame(maxWidth: 135)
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
                        
                        Spacer()
                        Text(session.statusText)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.65))
                            .cornerRadius(6)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    Spacer()
                }
            }
        }
    }
}