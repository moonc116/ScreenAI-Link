import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

final class HardwareDecoder {
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var frameCounter: UInt64 = 0
    private var consecutiveErrors: Int = 0
    
    var onFrameDecoded: ((CVPixelBuffer, UInt64) -> Void)?
    
    deinit {
        reset()
    }
    
    func reset() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        frameCounter = 0
        consecutiveErrors = 0
    }
    
    func updateParameterSets(sps newSPS: Data, pps newPPS: Data) {
        if sps == newSPS && pps == newPPS && session != nil { return }
        sps = newSPS
        pps = newPPS
        recreateSession()
    }
    
    func decodeFrame(nals: [Data]) {
        var sliceNALs: [Data] = []
        var newSPS: Data?
        var newPPS: Data?
        
        for nal in nals where !nal.isEmpty {
            let nalType = nal[nal.startIndex] & 0x1F
            if nalType == 7 { newSPS = nal }
            else if nalType == 8 { newPPS = nal }
            else if nalType == 1 || nalType == 5 { sliceNALs.append(nal) }
        }
        
        if let s = newSPS ?? sps, let p = newPPS ?? pps {
            if newSPS != nil || newPPS != nil || session == nil {
                updateParameterSets(sps: s, pps: p)
            }
        }
        
        guard let session = session, let formatDesc = formatDesc, !sliceNALs.isEmpty else { return }
        
        var avccData = Data()
        for nal in sliceNALs {
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }
        
        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: avccData.count, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status1 == noErr, let block = blockBuffer else { return }
        
        let status2 = avccData.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avccData.count)
        }
        guard status2 == noErr else { return }
        
        frameCounter &+= 1
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(frameCounter), timescale: 60), decodeTimeStamp: .invalid)
        var sampleSize = avccData.count
        
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDesc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else { return }
        
        let decodeStatus = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], frameRefcon: nil, infoFlagsOut: nil)
        if decodeStatus != noErr {
            consecutiveErrors += 1
            if decodeStatus == kVTInvalidSessionErr || consecutiveErrors >= 15 {
                consecutiveErrors = 0
                recreateSession()
            }
        } else {
            consecutiveErrors = 0
        }
    }
    
    private func recreateSession() {
        guard let sps = sps, let pps = pps else { return }
        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let ptrs = [spsPtr, ppsPtr]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &newDesc
                )
            }
        }
        guard status == noErr, let desc = newDesc else { return }
        formatDesc = desc
        
        if let old = session { VTDecompressionSessionInvalidate(old); session = nil }
        
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, pts, _ in
                guard status == noErr, let pb = imageBuffer, let ref = refCon else { return }
                let decoder = Unmanaged<HardwareDecoder>.fromOpaque(ref).takeUnretainedValue()
                decoder.onFrameDecoded?(pb, UInt64(pts.value))
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        if VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: desc,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &callbackRecord, decompressionSessionOut: &newSession
        ) == noErr, let s = newSession {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
    }
}import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

final class HardwareDecoder {
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var frameCounter: UInt64 = 0
    private var consecutiveErrors: Int = 0
    
    var onFrameDecoded: ((CVPixelBuffer, UInt64) -> Void)?
    
    deinit {
        reset()
    }
    
    func reset() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        frameCounter = 0
        consecutiveErrors = 0
    }
    
    func updateParameterSets(sps newSPS: Data, pps newPPS: Data) {
        if sps == newSPS && pps == newPPS && session != nil { return }
        sps = newSPS
        pps = newPPS
        recreateSession()
    }
    
    func decodeFrame(nals: [Data]) {
        var sliceNALs: [Data] = []
        var newSPS: Data?
        var newPPS: Data?
        
        for nal in nals where !nal.isEmpty {
            let nalType = nal[nal.startIndex] & 0x1F
            if nalType == 7 { newSPS = nal }
            else if nalType == 8 { newPPS = nal }
            else if nalType == 1 || nalType == 5 { sliceNALs.append(nal) }
        }
        
        if let s = newSPS ?? sps, let p = newPPS ?? pps {
            if newSPS != nil || newPPS != nil || session == nil {
                updateParameterSets(sps: s, pps: p)
            }
        }
        
        guard let session = session, let formatDesc = formatDesc, !sliceNALs.isEmpty else { return }
        
        var avccData = Data()
        for nal in sliceNALs {
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }
        
        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: avccData.count, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status1 == noErr, let block = blockBuffer else { return }
        
        let status2 = avccData.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avccData.count)
        }
        guard status2 == noErr else { return }
        
        frameCounter &+= 1
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(frameCounter), timescale: 60), decodeTimeStamp: .invalid)
        var sampleSize = avccData.count
        
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDesc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else { return }
        
        let decodeStatus = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], frameRefcon: nil, infoFlagsOut: nil)
        if decodeStatus != noErr {
            consecutiveErrors += 1
            if decodeStatus == kVTInvalidSessionErr || consecutiveErrors >= 15 {
                consecutiveErrors = 0
                recreateSession()
            }
        } else {
            consecutiveErrors = 0
        }
    }
    
    private func recreateSession() {
        guard let sps = sps, let pps = pps else { return }
        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let ptrs = [spsPtr, ppsPtr]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &newDesc
                )
            }
        }
        guard status == noErr, let desc = newDesc else { return }
        formatDesc = desc
        
        if let old = session { VTDecompressionSessionInvalidate(old); session = nil }
        
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, pts, _ in
                guard status == noErr, let pb = imageBuffer, let ref = refCon else { return }
                let decoder = Unmanaged<HardwareDecoder>.fromOpaque(ref).takeUnretainedValue()
                decoder.onFrameDecoded?(pb, UInt64(pts.value))
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        if VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: desc,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &callbackRecord, decompressionSessionOut: &newSession
        ) == noErr, let s = newSession {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
    }
}import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

final class HardwareDecoder {
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var frameCounter: UInt64 = 0
    private var consecutiveErrors: Int = 0
    
    var onFrameDecoded: ((CVPixelBuffer, UInt64) -> Void)?
    
    deinit {
        reset()
    }
    
    func reset() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        frameCounter = 0
        consecutiveErrors = 0
    }
    
    func updateParameterSets(sps newSPS: Data, pps newPPS: Data) {
        if sps == newSPS && pps == newPPS && session != nil { return }
        sps = newSPS
        pps = newPPS
        recreateSession()
    }
    
    func decodeFrame(nals: [Data]) {
        var sliceNALs: [Data] = []
        var newSPS: Data?
        var newPPS: Data?
        
        for nal in nals where !nal.isEmpty {
            let nalType = nal[nal.startIndex] & 0x1F
            if nalType == 7 { newSPS = nal }
            else if nalType == 8 { newPPS = nal }
            else if nalType == 1 || nalType == 5 { sliceNALs.append(nal) }
        }
        
        if let s = newSPS ?? sps, let p = newPPS ?? pps {
            if newSPS != nil || newPPS != nil || session == nil {
                updateParameterSets(sps: s, pps: p)
            }
        }
        
        guard let session = session, let formatDesc = formatDesc, !sliceNALs.isEmpty else { return }
        
        var avccData = Data()
        for nal in sliceNALs {
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }
        
        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: avccData.count, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status1 == noErr, let block = blockBuffer else { return }
        
        let status2 = avccData.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avccData.count)
        }
        guard status2 == noErr else { return }
        
        frameCounter &+= 1
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(frameCounter), timescale: 60), decodeTimeStamp: .invalid)
        var sampleSize = avccData.count
        
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDesc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else { return }
        
        let decodeStatus = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], frameRefcon: nil, infoFlagsOut: nil)
        if decodeStatus != noErr {
            consecutiveErrors += 1
            if decodeStatus == kVTInvalidSessionErr || consecutiveErrors >= 15 {
                consecutiveErrors = 0
                recreateSession()
            }
        } else {
            consecutiveErrors = 0
        }
    }
    
    private func recreateSession() {
        guard let sps = sps, let pps = pps else { return }
        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let ptrs = [spsPtr, ppsPtr]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &newDesc
                )
            }
        }
        guard status == noErr, let desc = newDesc else { return }
        formatDesc = desc
        
        if let old = session { VTDecompressionSessionInvalidate(old); session = nil }
        
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, pts, _ in
                guard status == noErr, let pb = imageBuffer, let ref = refCon else { return }
                let decoder = Unmanaged<HardwareDecoder>.fromOpaque(ref).takeUnretainedValue()
                decoder.onFrameDecoded?(pb, UInt64(pts.value))
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        if VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: desc,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &callbackRecord, decompressionSessionOut: &newSession
        ) == noErr, let s = newSession {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
    }
}import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

final class HardwareDecoder {
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var frameCounter: UInt64 = 0
    private var consecutiveErrors: Int = 0
    
    var onFrameDecoded: ((CVPixelBuffer, UInt64) -> Void)?
    
    deinit {
        reset()
    }
    
    func reset() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        frameCounter = 0
        consecutiveErrors = 0
    }
    
    func updateParameterSets(sps newSPS: Data, pps newPPS: Data) {
        if sps == newSPS && pps == newPPS && session != nil { return }
        sps = newSPS
        pps = newPPS
        recreateSession()
    }
    
    func decodeFrame(nals: [Data]) {
        var sliceNALs: [Data] = []
        var newSPS: Data?
        var newPPS: Data?
        
        for nal in nals where !nal.isEmpty {
            let nalType = nal[nal.startIndex] & 0x1F
            if nalType == 7 { newSPS = nal }
            else if nalType == 8 { newPPS = nal }
            else if nalType == 1 || nalType == 5 { sliceNALs.append(nal) }
        }
        
        if let s = newSPS ?? sps, let p = newPPS ?? pps {
            if newSPS != nil || newPPS != nil || session == nil {
                updateParameterSets(sps: s, pps: p)
            }
        }
        
        guard let session = session, let formatDesc = formatDesc, !sliceNALs.isEmpty else { return }
        
        var avccData = Data()
        for nal in sliceNALs {
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { avccData.append(contentsOf: $0) }
            avccData.append(nal)
        }
        
        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: avccData.count, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status1 == noErr, let block = blockBuffer else { return }
        
        let status2 = avccData.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avccData.count)
        }
        guard status2 == noErr else { return }
        
        frameCounter &+= 1
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(frameCounter), timescale: 60), decodeTimeStamp: .invalid)
        var sampleSize = avccData.count
        
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDesc,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else { return }
        
        let decodeStatus = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], frameRefcon: nil, infoFlagsOut: nil)
        if decodeStatus != noErr {
            consecutiveErrors += 1
            if decodeStatus == kVTInvalidSessionErr || consecutiveErrors >= 15 {
                consecutiveErrors = 0
                recreateSession()
            }
        } else {
            consecutiveErrors = 0
        }
    }
    
    private func recreateSession() {
        guard let sps = sps, let pps = pps else { return }
        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let ptrs = [spsPtr, ppsPtr]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &newDesc
                )
            }
        }
        guard status == noErr, let desc = newDesc else { return }
        formatDesc = desc
        
        if let old = session { VTDecompressionSessionInvalidate(old); session = nil }
        
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refCon, _, status, _, imageBuffer, pts, _ in
                guard status == noErr, let pb = imageBuffer, let ref = refCon else { return }
                let decoder = Unmanaged<HardwareDecoder>.fromOpaque(ref).takeUnretainedValue()
                decoder.onFrameDecoded?(pb, UInt64(pts.value))
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        if VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: desc,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &callbackRecord, decompressionSessionOut: &newSession
        ) == noErr, let s = newSession {
            VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
        }
    }
}