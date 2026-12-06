import Foundation
import Network
import Darwin

final class NetworkClient {
    // Wi-Fi 模式通道
    private var tcpConn: NWConnection?
    private var udpFD: Int32 = -1
    
    // USB 模式通道
    private var usbListener: NWListener?
    private var usbConn: NWConnection?
    private var usbRecvBuffer = Data()
    
    private var isRunning = false
    private let tcpQueue = DispatchQueue(label: "com.screenai.tcprecv", qos: .userInitiated)
    private let udpQueue = DispatchQueue(label: "com.screenai.udprecv", qos: .userInteractive)
    
    private var currentFrameNALs: [Data] = []
    private var fuBuffer = Data()
    private var inFU = false
    
    var onConfigReceived: ((Data, Data) -> Void)?
    var onFrameNALsReceived: (([Data]) -> Void)?
    var onStatusChanged: ((String) -> Void)?
    
    // MARK: - 模式 1：Wi-Fi 连接
    func connectWiFi(pcIP: String, controlPort: UInt16 = 9001, rtpPort: UInt16 = 9000) {
        disconnect()
        isRunning = true
        onStatusChanged?("Wi-Fi 连接中...")
        startUDPReceiver(port: rtpPort)
        
        guard let port = NWEndpoint.Port(rawValue: controlPort) else { return }
        let conn = NWConnection(to: .hostPort(host: NWEndpoint.Host(pcIP), port: port), using: .tcp)
        tcpConn = conn
        
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .preparing:
                self?.onStatusChanged?("正在握手...")
            case .waiting(let err):
                self?.onStatusChanged?("等待网络: \(err.localizedDescription)")
            case .ready:
                self?.onStatusChanged?("Wi-Fi 已连，等待画面...")
                self?.sendWiFiJSON(["cmd": "START", "rtp_port": Int(rtpPort)])
                self?.receiveTCPLine(conn)
            case .failed(let err):
                self?.onStatusChanged?("失败: \(err.localizedDescription)")
            case .cancelled:
                self?.onStatusChanged?("已断开")
            default: break
            }
        }
        conn.start(queue: tcpQueue)
    }
    
    // MARK: - 模式 2：USB 数据线直连（本机监听，等电脑 main.py 连进来）
    func startUSBListening(port: UInt16 = 9002) {
        disconnect()
        isRunning = true
        
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else {
            onStatusChanged?("USB 监听启动失败")
            return
        }
        usbListener = listener
        
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.onStatusChanged?("USB 就绪，插线并运行电脑端即可")
            }
        }
        
        listener.newConnectionHandler = { [weak self] newConn in
            guard let self = self, self.isRunning else {
                newConn.cancel()
                return
            }
            self.usbConn?.cancel()
            self.usbConn = newConn
            self.usbRecvBuffer.removeAll(keepingCapacity: true)
            self.currentFrameNALs.removeAll(keepingCapacity: true)
            self.inFU = false
            
            newConn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.onStatusChanged?("USB 已直连！等待画面...")
                    self?.receiveUSBStream(newConn)
                case .failed, .cancelled:
                    self?.onStatusChanged?("USB 已断开，等待重连...")
                default: break
                }
            }
            newConn.start(queue: self.tcpQueue)
        }
        listener.start(queue: tcpQueue)
    }
    
    func disconnect() {
        isRunning = false
        tcpConn?.cancel(); tcpConn = nil
        usbConn?.cancel(); usbConn = nil
        usbListener?.cancel(); usbListener = nil
        usbRecvBuffer.removeAll(keepingCapacity: false)
        currentFrameNALs.removeAll(keepingCapacity: false)
        inFU = false
        if udpFD >= 0 {
            Darwin.shutdown(udpFD, SHUT_RDWR)
            Darwin.close(udpFD)
            udpFD = -1
        }
        onStatusChanged?("未连接")
    }
    
    // MARK: - 回传 AI 结果（自动兼容 Wi-Fi 与 USB）
    func sendVisionResult(_ payload: VisionPayload) {
        guard let data = try? JSONEncoder().encode(payload),
              let jsonObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let wrapper: [String: Any] = ["cmd": "VISION_RESULT", "payload": jsonObj]
        
        if let usb = usbConn, let jsonData = try? JSONSerialization.data(withJSONObject: wrapper) {
            var pkt = Data([0x01])
            var lenBE = UInt32(jsonData.count).bigEndian
            withUnsafeBytes(of: &lenBE) { pkt.append(contentsOf: $0) }
            pkt.append(jsonData)
            usb.send(content: pkt, completion: .contentProcessed { _ in })
        } else {
            sendWiFiJSON(wrapper)
        }
    }
    
    // MARK: - USB 帧协议解析: [1B type][4B big-endian len][payload]
    private func receiveUSBStream(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self = self, self.isRunning, self.usbConn === conn else { return }
            if let d = data { self.usbRecvBuffer.append(d) }
            
            while self.usbRecvBuffer.count >= 5 {
                let s = self.usbRecvBuffer.startIndex
                let msgType = self.usbRecvBuffer[s]
                let len = (Int(self.usbRecvBuffer[s + 1]) << 24)
                        | (Int(self.usbRecvBuffer[s + 2]) << 16)
                        | (Int(self.usbRecvBuffer[s + 3]) << 8)
                        | Int(self.usbRecvBuffer[s + 4])
                guard self.usbRecvBuffer.count >= 5 + len else { break }
                
                let payload = self.usbRecvBuffer.subdata(in: (s + 5)..<(s + 5 + len))
                self.usbRecvBuffer.removeSubrange(s..<(s + 5 + len))
                
                if msgType == 1 {
                    self.handleControlJSON(payload)
                } else if msgType == 2 {
                    self.parseRTPPacket(payload)
                }
            }
            if !isComplete { self.receiveUSBStream(conn) }
        }
    }
    
    private func handleControlJSON(_ data: Data) {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           obj["cmd"] as? String == "CONFIG",
           let spsB64 = obj["sps"] as? String, let ppsB64 = obj["pps"] as? String,
           let sps = Data(base64Encoded: spsB64), let pps = Data(base64Encoded: ppsB64) {
            onConfigReceived?(sps, pps)
        }
    }
    
    // MARK: - Wi-Fi TCP & UDP 收包
    private func sendWiFiJSON(_ dict: [String: Any]) {
        guard let conn = tcpConn,
              var data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        data.append(0x0A)
        conn.send(content: data, completion: .contentProcessed { _ in })
    }
    
    private func receiveTCPLine(_ conn: NWConnection, buffer: Data = Data()) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self = self, self.isRunning else { return }
            var acc = buffer
            if let d = data { acc.append(d) }
            while let nlRange = acc.firstRange(of: Data([0x0A])) {
                let lineData = acc.subdata(in: 0..<nlRange.lowerBound)
                acc.removeSubrange(0..<nlRange.upperBound)
                self.handleControlJSON(lineData)
            }
            if !isComplete { self.receiveTCPLine(conn, buffer: acc) }
        }
    }
    
    private func startUDPReceiver(port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var rcvBuf: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian
        
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { Darwin.close(fd); return }
        udpFD = fd
        
        udpQueue.async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 4096)
            while let self = self, self.isRunning, self.udpFD >= 0 {
                let n = Darwin.recv(self.udpFD, &buf, buf.count, 0)
                if n > 12 {
                    self.parseRTPPacket(Data(bytes: buf, count: n))
                } else if n < 0 {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK || err == EINTR { continue }
                    break
                }
            }
        }
    }
    
    private func parseRTPPacket(_ data: Data) {
        guard data.count > 12, (data[0] >> 6) == 2 else { return }
        let hasPadding = (data[0] & 0x20) != 0
        let hasExt = (data[0] & 0x10) != 0
        let cc = Int(data[0] & 0x0F)
        let marker = (data[1] & 0x80) != 0
        
        var offset = 12 + cc * 4
        if hasExt, offset + 4 <= data.count {
            let extWords = Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            offset += 4 + extWords * 4
        }
        var end = data.count
        if hasPadding, end > offset { end -= Int(data[end - 1]) }
        guard offset < end else { return }
        let payload = data[offset..<end]
        let p0 = payload[payload.startIndex]
        let nalType = p0 & 0x1F
        
        if nalType >= 1 && nalType <= 23 {
            currentFrameNALs.append(Data(payload))
        } else if nalType == 24 {
            var idx = payload.startIndex + 1
            while idx + 2 <= payload.endIndex {
                let size = Int(payload[idx]) << 8 | Int(payload[idx + 1])
                idx += 2
                guard idx + size <= payload.endIndex else { break }
                currentFrameNALs.append(Data(payload[idx..<(idx + size)]))
                idx += size
            }
        } else if nalType == 28, payload.count >= 2 {
            let p1 = payload[payload.startIndex + 1]
            let isStart = (p1 & 0x80) != 0
            let isEnd = (p1 & 0x40) != 0
            let header = (p0 & 0xE0) | (p1 & 0x1F)
            let frag = payload.dropFirst(2)
            if isStart {
                fuBuffer = Data([header]); fuBuffer.append(frag); inFU = true
            } else if inFU {
                fuBuffer.append(frag)
            }
            if isEnd && inFU {
                currentFrameNALs.append(fuBuffer)
                fuBuffer.removeAll(keepingCapacity: true)
                inFU = false
            }
        }
        
        if marker && !currentFrameNALs.isEmpty {
            let frame = currentFrameNALs
            currentFrameNALs.removeAll(keepingCapacity: true)
            onFrameNALsReceived?(frame)
        }
    }
}