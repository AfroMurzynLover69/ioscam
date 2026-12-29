import Foundation
import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import CoreMedia
import UIKit
// MARK: - Enkoder HEVC (VideoToolbox)

struct Frame {
    let data: Data
    let ptsUs: Int64
    let key: Bool
    let config: Data?
    let capturedNs: UInt64
}

final class Encoder {
    private let width: Int32
    private let height: Int32
    private let fps: Int32
    private let bitrate: Int
    private let rateMode: String
    private let onFrame: (Frame) -> Void
    private let onLog: (String) -> Void
    private let lock = UnfairLock()
    private var errorCount = 0
    private var consecutiveErrors = 0
    private var dropCount = 0
    private var lastError: OSStatus = 0
    private var keyFrames = 0
    private var session: VTCompressionSession?
    private var running = false
    private var inFlight = 0
    private var lastOut: UInt64 = 0
    private var encLatEwmaMs = 0.0
    private var encLatMaxMs = 0.0
    private var submitEwmaMs = 0.0
    // Ring buffer zamiast słownika: zero hashowania i alokacji na klatkę.
    private var capPts = [Int64](repeating: -1, count: 16)
    private var capNs = [UInt64](repeating: 0, count: 16)
    private var capIdx = 0
    private var wantKey = false
    private var config: Data?

    init(
        width: Int, height: Int, fps: Int, bitrate: Int,
        rateMode: String = DEFAULT_RATE_CONTROL_MODE,
        onFrame: @escaping (Frame) -> Void,
        onLog: @escaping (String) -> Void = { _ in }
    ) {
        self.width = Int32(width)
        self.height = Int32(height)
        self.fps = Int32(max(1, fps))
        self.bitrate = max(1_000_000, bitrate)
        self.rateMode = rateMode
        self.onFrame = onFrame
        self.onLog = onLog
    }

    func start() throws {
        var s: VTCompressionSession?
        var spec: [String: Any] = [:]
        if #available(iOS 17.4, *) {
            spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String] = true
        }
        if rateMode.hasPrefix("ll_"), #available(iOS 14.5, *) {
            spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String] = true
        }
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: width, height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec.isEmpty ? nil : (spec as CFDictionary),
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, flags, sb in
                guard let refcon else { return }
                let enc = Unmanaged<Encoder>.fromOpaque(refcon).takeUnretainedValue()
                enc.output(status: status, flags: flags, sb: sb)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &s
        )
        guard st == noErr, let session = s else {
            throw NSError(domain: "IOSCAM", code: Int(st))
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int(fps) * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        applyBitrate(session, bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
        var hw = false
        if #available(iOS 17.4, *) {
            // Sesja może tu powstać tylko wtedy, gdy wymagany enkoder sprzętowy jest dostępny.
            hw = true
        }
        lock.lock()
        self.session = session
        hardwareAccelerated = hw
        running = true
        inFlight = 0
        lastOut = DispatchTime.now().uptimeNanoseconds
        encLatEwmaMs = 0
        encLatMaxMs = 0
        submitEwmaMs = 0
        for i in 0..<16 { capPts[i] = -1; capNs[i] = 0 }
        capIdx = 0
        lock.unlock()
    }

    private(set) var hardwareAccelerated = false

    /// Migawka zdrowia enkodera dla watchdoga i /status.
    func health() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "errors": errorCount,
            "consecutiveErrors": consecutiveErrors,
            "drops": dropCount,
            "lastError": lastError,
            "keyFrames": keyFrames,
            "inFlight": inFlight,
            "running": running,
            "encodeMsAvg": encLatEwmaMs,
            "encodeMsMax": encLatMaxMs,
            "submitMsAvg": submitEwmaMs,
            "rateMode": rateMode,
        ]
    }

    private func applyBitrate(_ session: VTCompressionSession, _ bps: Int) {
        let b = max(1_000_000, bps)
        if rateMode.hasSuffix("_cbr") {
            // ConstantBitRate (iOS 16+): nie laczymy z DataRateLimits.
            if #available(iOS 16.0, *) {
                let st = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ConstantBitRate, value: NSNumber(value: b))
                if st == noErr { return }
            }
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: b))
        if rateMode.hasSuffix("_limit") {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                 value: [NSNumber(value: Double(b) / 8.0), NSNumber(value: 1.0)] as CFArray)
        }
    }

    /// Zmiana bitrate'u na zywo (bez restartu kamery).
    func setBitrate(_ bps: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let session else { return }
        applyBitrate(session, bps)
    }

    func tryAcquireSlot() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        if inFlight >= 1 {
            if now &- lastOut > 400_000_000 {
                inFlight = max(0, inFlight - 1)
                lastOut = now
            } else {
                return false
            }
        }
        inFlight += 1
        return true
    }

    private func cancelSlot() {
        lock.lock(); if inFlight > 0 { inFlight -= 1 }; lock.unlock()
    }

    func requestKeyFrame() {
        lock.lock(); wantKey = true; lock.unlock()
    }

    func encode(_ pb: CVPixelBuffer, ptsUs: Int64, capturedNs: UInt64) {
        lock.lock()
        let s = session, run = running, key = wantKey
        wantKey = false
        if run {
            capPts[capIdx] = ptsUs
            capNs[capIdx] = capturedNs
            capIdx = (capIdx + 1) & 15
        }
        lock.unlock()
        guard run, let s else {
            cancelSlot(); return
        }
        let pts = CMTime(value: CMTimeValue(max(0, ptsUs)), timescale: 1_000_000)
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let submitStart = DispatchTime.now().uptimeNanoseconds
        let st = VTCompressionSessionEncodeFrame(
            s, imageBuffer: pb, presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: fps),
            frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
        )
        let submitEnd = DispatchTime.now().uptimeNanoseconds
        let submitMs = Double(submitEnd &- submitStart) / 1_000_000.0
        lock.lock()
        submitEwmaMs = submitEwmaMs <= 0 ? submitMs : submitEwmaMs * 0.9 + submitMs * 0.1
        if st != noErr {
            errorCount += 1
            consecutiveErrors += 1
            lastError = st
        }
        let ec = errorCount, ce = consecutiveErrors
        lock.unlock()
        if st != noErr {
            if ce == 1 || ce % 60 == 0 { onLog("VT encode error \(st) (lacznie \(ec), z rzedu \(ce))") }
            cancelSlot()
        }
    }

    fileprivate func output(status: OSStatus, flags: VTEncodeInfoFlags, sb: CMSampleBuffer?) {
        lock.lock()
        if !running { lock.unlock(); return }
        if inFlight > 0 { inFlight -= 1 }
        lastOut = DispatchTime.now().uptimeNanoseconds
        if flags.contains(.frameDropped) {
            dropCount += 1
            consecutiveErrors = 0
            let n = dropCount
            lock.unlock()
            if n == 1 || n % 120 == 0 { onLog("VT frameDropped (lacznie \(n))") }
            return
        }
        if status != noErr {
            errorCount += 1
            consecutiveErrors += 1
            lastError = status
            let ec = errorCount, ce = consecutiveErrors
            lock.unlock()
            if ce == 1 || ce % 60 == 0 { onLog("VT output error \(status) (lacznie \(ec), z rzedu \(ce))") }
            return
        }
        consecutiveErrors = 0
        lock.unlock()
        guard let sb, CMSampleBufferDataIsReady(sb),
              let data = Self.annexB(sb), !data.isEmpty else { return }
        let key = Self.isKey(sb)
        let newCfg: Data? = key ? CMSampleBufferGetFormatDescription(sb).flatMap { Self.config($0) } : nil
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let us = max(0, Int64((CMTimeGetSeconds(pts) * 1_000_000).rounded()))
        let doneNs = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if let newCfg { config = newCfg }
        if key { keyFrames += 1 }
        let cfg = key ? config : nil
        var cap: UInt64 = 0
        for i in 0..<16 where capPts[i] == us {
            cap = capNs[i]
            capPts[i] = -1
            break
        }
        if cap == 0 { cap = doneNs }
        let encMs = doneNs > cap ? Double(doneNs &- cap) / 1_000_000.0 : 0
        if encMs > 0 {
            encLatEwmaMs = encLatEwmaMs <= 0 ? encMs : encLatEwmaMs * 0.9 + encMs * 0.1
            if encMs > encLatMaxMs { encLatMaxMs = encMs }
        }
        lock.unlock()
        onFrame(Frame(data: data, ptsUs: us, key: key, config: cfg, capturedNs: cap))
    }

    func stop() {
        lock.lock()
        running = false
        let s = session
        session = nil
        lock.unlock()
        if let s {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
    }

    private static func annexB(_ sb: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        func convert(_ raw: UnsafeRawPointer, _ len: Int) -> Data? {
            var out = Data(capacity: len)
            var pos = 0
            while pos + 4 <= len {
                let bytes = raw.advanced(by: pos).assumingMemoryBound(to: UInt8.self)
                let n = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
                pos += 4
                guard n > 0, n <= len - pos else { return nil }
                out.append(contentsOf: Self.startCode)
                let src = raw.advanced(by: pos).assumingMemoryBound(to: UInt8.self)
                out.append(contentsOf: UnsafeBufferPointer(start: src, count: n))
                pos += n
            }
            return pos == len && !out.isEmpty ? out : nil
        }
        var len = 0
        var contiguous = 0
        var ptr: UnsafeMutablePointer<Int8>?
        if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                      totalLengthOut: &len, dataPointerOut: &ptr) == noErr,
           let ptr, len > 0, contiguous == len {
            return convert(UnsafeRawPointer(ptr), len)
        }
        len = CMBlockBufferGetDataLength(block)
        guard len > 0 else { return nil }
        var copy = Data(count: len)
        let result = copy.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: bytes.baseAddress!)
        }
        guard result == noErr else { return nil }
        return copy.withUnsafeBytes { bytes in convert(bytes.baseAddress!, len) }
    }

    private static let startCode: [UInt8] = [0, 0, 0, 1]

    private static func config(_ fmt: CMFormatDescription) -> Data? {
        var count = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        ) == noErr, count > 0 else { return nil }
        var out = Data()
        for i in 0..<count {
            var p: UnsafePointer<UInt8>?
            var size = 0
            let r = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            guard r == noErr, let p, size > 0 else { continue }
            out.append(contentsOf: Self.startCode)
            out.append(contentsOf: UnsafeBufferPointer(start: p, count: size))
        }
        return out.isEmpty ? nil : out
    }

    private static func isKey(_ sb: CMSampleBuffer) -> Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[String: Any]],
              let first = arr.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync as String] as? Bool) ?? false)
    }
}

