import SwiftUI
import Combine

final class StreamSessionModel: ObservableObject {
    @Published var pcIP: String = UserDefaults.standard.string(forKey: "last_pc_ip") ?? "192.168.1.100"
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
                    self.statusText = "传输中 · \(currentFps) FPS"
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
            UserDefaults.standard.set(pcIP, forKey: "last_pc_ip")
            isConnected = true
            network.connect(pcIP: pcIP.trimmingCharacters(in: .whitespaces))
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
    
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MetalVideoView(renderer: session.renderer)
                .ignoresSafeArea()
            
            // 顶部极简控制条（连上后自动变半透明小条，不遮挡画面）
            VStack {
                HStack(spacing: 10) {
                    TextField("电脑IP", text: $session.pcIP)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)
                        .frame(maxWidth: 160)
                        .disabled(session.isConnected)
                    
                    Button(action: session.toggleConnection) {
                        Text(session.isConnected ? "断开" : "连接电脑")
                            .bold()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(session.isConnected ? Color.red : Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                    
                    Spacer()
                    Text(session.statusText)
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.6))
                        .cornerRadius(6)
                }
                .padding()
                Spacer()
            }
        }
    }
}