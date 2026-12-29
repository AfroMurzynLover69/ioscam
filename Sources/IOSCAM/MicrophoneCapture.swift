import Foundation
import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import CoreMedia
import UIKit
// MARK: - Mikrofon (AVAudioEngine -> mono PCM s16le 48 kHz -> pakiet 0x0C)

final class MicrophoneCapture {
    private let lock = UnfairLock()
    private let onPcm: (Data) -> Void
    private let onLog: (String) -> Void
    private let targetFormat: AVAudioFormat
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var converterInFormat: AVAudioFormat?
    private var outputBuffer: AVAudioPCMBuffer?
    private var running = false
    private var chunks = 0
    private var packets = 0
    private var bytes = 0
    private var level: Float = 0

    init(onPcm: @escaping (Data) -> Void, onLog: @escaping (String) -> Void) {
        self.onPcm = onPcm
        self.onLog = onLog
        self.targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true)!
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var packetsSent: Int { lock.lock(); defer { lock.unlock() }; return packets }
    var bytesSent: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    var currentLevel: Float { lock.lock(); defer { lock.unlock() }; return level }

    private static func permissionGranted() -> Bool {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return true
            case .undetermined:
                let sem = DispatchSemaphore(value: 0)
                var ok = false
                AVAudioApplication.requestRecordPermission { granted in
                    ok = granted
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 60)
                return ok
            default: return false
            }
        } else {
            let session = AVAudioSession.sharedInstance()
            switch session.recordPermission {
            case .granted: return true
            case .undetermined:
                let sem = DispatchSemaphore(value: 0)
                var ok = false
                session.requestRecordPermission { granted in
                    ok = granted
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 60)
                return ok
            default: return false
            }
        }
    }

    func start() throws {
        if isRunning { return }
        guard Self.permissionGranted() else {
            throw NSError(domain: "IOSCAM", code: -2, userInfo: [NSLocalizedDescriptionKey: "brak zgody na mikrofon"])
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: [])
        try session.setPreferredSampleRate(48000)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)

        let eng = AVAudioEngine()
        let input = eng.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw NSError(domain: "IOSCAM", code: -3, userInfo: [NSLocalizedDescriptionKey: "brak wejscia mikrofonu"])
        }
        guard let conv = AVAudioConverter(from: fmt, to: targetFormat) else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw NSError(domain: "IOSCAM", code: -4, userInfo: [NSLocalizedDescriptionKey: "konwersja audio niedostepna"])
        }
        conv.primeMethod = .none
        lock.lock()
        converter = conv
        converterInFormat = fmt
        running = true
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        eng.prepare()
        do {
            try eng.start()
        } catch {
            input.removeTap(onBus: 0)
            lock.lock()
            running = false
            converter = nil
            converterInFormat = nil
            lock.unlock()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
        lock.lock(); engine = eng; lock.unlock()
        onLog("mikrofon start (\(Int(fmt.sampleRate)) Hz, \(fmt.channelCount) kan.)")
    }

    func stop() {
        lock.lock()
        let eng = engine
        let wasRunning = running
        engine = nil
        running = false
        converter = nil
        converterInFormat = nil
        outputBuffer = nil
        level = 0
        lock.unlock()
        if let eng {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if wasRunning { onLog("mikrofon stop") }
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        let inFrames = Int(buffer.frameLength)
        if inFrames <= 0 { return }
        lock.lock()
        guard running, let conv = converter, let inFmt = converterInFormat else {
            lock.unlock(); return
        }
        let ratio = 48000.0 / max(1.0, inFmt.sampleRate)
        let outCap = AVAudioFrameCount(Double(inFrames) * ratio) + 64
        let out: AVAudioPCMBuffer
        if let cached = outputBuffer, cached.frameCapacity >= outCap {
            out = cached
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else {
                lock.unlock(); return
            }
            outputBuffer = allocated
            out = allocated
        }
        out.frameLength = 0
        var supplied = false
        var err: NSError?
        let status = conv.convert(to: out, error: &err) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        let frames = Int(out.frameLength)
        guard (status == .haveData || status == .inputRanDry), frames > 0,
              let p = out.int16ChannelData?[0] else {
            lock.unlock(); return
        }
        var sum: Double = 0
        for i in 0..<frames {
            let v = Double(p[i])
            sum += v * v
        }
        let rms = Float((sum / Double(frames)).squareRoot() / 32768.0)
        let data = Data(bytes: p, count: frames * 2)
        chunks += 1
        packets += 1
        bytes += data.count
        level = level * 0.7 + rms * 0.3
        lock.unlock()
        onPcm(data)
    }
}

