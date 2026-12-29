import Foundation
import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import CoreMedia
import UIKit
// MARK: - Kamera -> enkoder -> Iriun (720p60 / 1080p30 / 1080p60 / 4K30 / 4K60, czysty obraz z kamery iOS)

final class CameraStream: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    // Priorytety (QoS): kamera/odbieranie klatek = najwyzszy, sesja/ABR = wysoki, statystyki/API = tlo.
    private let sessionQueue = DispatchQueue(label: "iriun.v2.session", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "iriun.v2.video", qos: .userInteractive)
    private let statsQueue = DispatchQueue(label: "iriun.v2.stats", qos: .utility)
    private let stateLock = UnfairLock()

    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private var output: AVCaptureVideoDataOutput?
    private var lockedRotationAngle: CGFloat = 0
    private var encoder: Encoder?
    private var server: IriunServer?
    private var timer: DispatchSourceTimer?
    private var running = false

    // Auto-wygaszanie ekranu: 5 s bez dotkniecia -> jasnosc 0; dotyk przywraca.
    private var dimWork: DispatchWorkItem?
    private var savedBrightness: CGFloat = 0.5
    private var screenDimmed = false
    private let autoDimSeconds: TimeInterval = 5.0

    // Mikrofon: przechwytywanie AVAudioEngine -> mono PCM s16le 48 kHz -> pakiet 0x0C.
    private let audioLock = UnfairLock()
    private var mic: MicrophoneCapture?
    private var micWanted = false

    @Published var hudLines: [String] = []
    @Published private(set) var bitrateSummary = "300 Mb/s"

    // Tryb wideo (1080p30 / 1080p60 / 4k30 / 4k60) – stan do UI; wybor trzymany w UserDefaults.
    @Published var videoModeKey = DEFAULT_VIDEO_MODE
    private var mode: VideoMode = VIDEO_MODES[DEFAULT_VIDEO_MODE]!
    private var rateControlMode = DEFAULT_RATE_CONTROL_MODE

    override init() {
        super.init()
        // Apply the requested initial profile once when upgrading from older builds.
        let profileMigration = "iriun.v2.profile720p30v1"
        if !UserDefaults.standard.bool(forKey: profileMigration) {
            UserDefaults.standard.set(DEFAULT_VIDEO_MODE, forKey: VIDEO_MODE_DEFAULTS_KEY)
            var overrides = UserDefaults.standard.dictionary(forKey: BITRATE_OVERRIDE_DEFAULTS_KEY) ?? [:]
            overrides.removeValue(forKey: DEFAULT_VIDEO_MODE)
            UserDefaults.standard.set(overrides, forKey: BITRATE_OVERRIDE_DEFAULTS_KEY)
            UserDefaults.standard.set(true, forKey: profileMigration)
        }
        if let saved = UserDefaults.standard.string(forKey: VIDEO_MODE_DEFAULTS_KEY) {
            if let m = VIDEO_MODES[saved] {
                mode = m
                videoModeKey = m.key
            } else {
                // Stary/usuniety tryb (np. portrait) -> wroc do domyslnego 1080p30.
                UserDefaults.standard.removeObject(forKey: VIDEO_MODE_DEFAULTS_KEY)
            }
        }
        micWanted = UserDefaults.standard.object(forKey: MIC_LEGACY_DEFAULTS_KEY) as? Bool ?? false
        if let savedRc = UserDefaults.standard.string(forKey: RATE_CONTROL_DEFAULTS_KEY),
           RATE_CONTROL_MODES.contains(savedRc) {
            rateControlMode = savedRc
        }
    }

    private func currentRateControlMode() -> String {
        stateLock.lock(); defer { stateLock.unlock() }; return rateControlMode
    }

    private func isMicWanted() -> Bool {
        audioLock.lock(); defer { audioLock.unlock() }; return micWanted
    }

    private func currentMic() -> MicrophoneCapture? {
        audioLock.lock(); defer { audioLock.unlock() }; return mic
    }

    private func startMicrophone() {
        guard isMicWanted() else { return }
        stopMicrophone()
        guard let srv = currentServer() else { return }
        let m = MicrophoneCapture(onPcm: { [weak self] pcm in
            guard let self, self.isMicWanted() else { return }
            srv.sendAudio(pcm: pcm, pts: Float(ProcessInfo.processInfo.systemUptime))
        }, onLog: { [weak self] msg in
            self?.logEvent(msg)
        })
        do {
            try m.start()
            audioLock.lock(); mic = m; audioLock.unlock()
        } catch {
            logEvent("mikrofon: \(error.localizedDescription)")
        }
    }

    private func stopMicrophone() {
        audioLock.lock(); let old = mic; mic = nil; audioLock.unlock()
        old?.stop()
    }

    private func currentMode() -> VideoMode {
        stateLock.lock(); defer { stateLock.unlock() }; return mode
    }

    /// Zapamietany w UserDefaults nadpisany bitrate dla danego trybu.
    /// Dzieki temu np. 4K30 ustawione na 20 Mb/s pozostaje 20 Mb/s po restarcie aplikacji.
    private func savedBitrateOverride(for modeKey: String) -> Double? {
        guard let raw = UserDefaults.standard.dictionary(forKey: BITRATE_OVERRIDE_DEFAULTS_KEY),
              let num = raw[modeKey] as? NSNumber else { return nil }
        let v = num.doubleValue
        return (v.isFinite && v >= MIN_BITRATE_MBPS && v <= MAX_BITRATE_MBPS) ? v : nil
    }

    private func storeBitrateOverride(_ mbps: Double, for modeKey: String) {
        var dict = UserDefaults.standard.dictionary(forKey: BITRATE_OVERRIDE_DEFAULTS_KEY) ?? [:]
        dict[modeKey] = NSNumber(value: mbps)
        UserDefaults.standard.set(dict, forKey: BITRATE_OVERRIDE_DEFAULTS_KEY)
    }

    private func effectiveBitrateMbps(for videoMode: VideoMode) -> Double {
        savedBitrateOverride(for: videoMode.key) ?? videoMode.mbps
    }

    /// Zmiana trybu wideo (1080p30 / 1080p60 / 4k30 / 4k60) z UI lub API. Restartuje strumien.
    /// "720p60" to tryb domyslny (preset optimum); "1080p30"/"1080p60" daja wieksza rozdzielczosc, "4k" oznacza 4K60.
    @discardableResult
    func setResolution(_ raw: String) -> Bool {
        let key: String
        switch raw.lowercased() {
        case "1080p60", "1080p60fps", "108060", "fhd60", "1920x1080x60", "1920x1080@60": key = "1080p60"
        case "4k", "4k60", "2160p", "2160p60", "3840x2160", "3840x2160x60": key = "4k60"
        case "4k30", "2160p30", "3840x2160x30": key = "4k30"
        case "1080", "1080p", "1080p30", "fhd", "1920x1080": key = "1080p30"
        case "720p60", "720p60fps", "72060", "hd60", "1280x720x60", "1280x720@60": key = "720p60"
        case "720p30", "720p30fps", "72030", "hd30", "1280x720x30", "1280x720@30", "720", "720p", "hd", "1280x720": key = "720p30"
        default: return false
        }
        guard let target = VIDEO_MODES[key] else { return false }
        stateLock.lock()
        let same = mode.key == target.key
        if !same { mode = target }
        stateLock.unlock()
        if same { return true }
        UserDefaults.standard.set(target.key, forKey: VIDEO_MODE_DEFAULTS_KEY)
        publishMode(target)
        logEvent("tryb -> \(target.key) \(target.width)x\(target.height)@\(target.fps) \(Int(target.mbps)) Mb/s")
        let wasRunning = isRunning()
        let switchMode = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stopInternal()
            if wasRunning {
                self.startInternal()
            }
            return
        }
        sessionQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: switchMode)
        return true
    }

    private func publishMode(_ m: VideoMode) {
        let apply = { [weak self] in
            guard let self else { return }
            self.videoModeKey = m.key
            self.bitrateSummary = "\(Int(self.effectiveBitrateMbps(for: m))) Mb/s"
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private let gpuDevice = MTLCreateSystemDefaultDevice()
    private var statsTimer: DispatchSourceTimer?
    private var prevCPU: [UInt32]?
    private var prevSentBytes: UInt64 = 0
    private var prevStatsTime: TimeInterval = 0
    private let metricsLock = UnfairLock()
    private var latencyEwmaMs = 0.0
    private var sendEwmaMs = 0.0
    private var frameKBEwma = 0.0
    private var capturedFrames = 0
    private var encodedFrames = 0
    private var prevCapturedFrames = 0
    private var prevEncodedFrames = 0
    private var lastMetrics: [String: Any] = [:]
    private var runtimeBitrateMbps: Double = VIDEO_MODES[DEFAULT_VIDEO_MODE]!.mbps
    private var effectiveBitrateMbps: Double = VIDEO_MODES[DEFAULT_VIDEO_MODE]!.mbps
    private var congestedTicks = 0
    private var stableTicks = 0

    // Watchdog dlugoterminowy: wykrywa zawieszenie enkodera (kamera dostarcza klatki, enkoder milczy)
    // i brak klatek z kamery; odtwarza VTCompressionSession, a w ostatecznosci caly strumien.
    private let watchdogLock = UnfairLock()
    private var appActive = true
    private var watchdogStallSec = 0
    private var captureStallSec = 0
    private var lastEncRestartAt: TimeInterval = 0
    private var lastFullRestartAt: TimeInterval = 0
    private var encRestartTimes: [TimeInterval] = []
    private var encRestarts = 0
    private var streamRestarts = 0
    private var watchdogReason = ""
    private var watchdogInfo: [String: Any] = [:]

    private func logEvent(_ msg: String) {
        LogFile.shared.append(msg)
        NSLog("IOSCAM: %@", msg)
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            self.scheduleAutoDim()
            LogDownloadServer.shared.start()
            self.logEvent("LogDownloadServer start na porcie 4702")
        }
        sessionQueue.async { [weak self] in self?.startInternal() }
    }

    func runtimeBitrate(_ mbps: Double) -> Bool {
        guard mbps.isFinite, mbps >= MIN_BITRATE_MBPS, mbps <= MAX_BITRATE_MBPS else { return false }
        let bps = Int((mbps * 1_000_000).rounded())
        guard let enc = currentEncoder() else { return false }
        enc.setBitrate(bps)
        DispatchQueue.main.async { [weak self] in self?.bitrateSummary = "\(Int(mbps)) Mb/s" }
        metricsLock.lock()
        runtimeBitrateMbps = mbps
        effectiveBitrateMbps = mbps
        congestedTicks = 0
        stableTicks = 0
        metricsLock.unlock()
        let modeKey = currentMode().key
        storeBitrateOverride(mbps, for: modeKey)
        logEvent("bitrate -> \(mbps) Mb/s (tryb \(modeKey), max zapamietany)")
        return true
    }

    func requestKeyFrame() -> Bool {
        guard let enc = currentEncoder() else { return false }
        enc.requestKeyFrame()
        return true
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            UIApplication.shared.isIdleTimerDisabled = false
            self?.cancelAutoDim()
            self?.restoreBrightness()
            LogDownloadServer.shared.stop()
        }
        sessionQueue.async { [weak self] in self?.stopInternal() }
    }

    func sceneChanged(_ active: Bool) {
        watchdogLock.lock(); appActive = active; watchdogLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if active {
                UIApplication.shared.isIdleTimerDisabled = true
                self.scheduleAutoDim()
            } else {
                self.cancelAutoDim()
                self.restoreBrightness()
            }
        }
    }

    func registerTouch() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.registerTouch() }
            return
        }
        restoreBrightness()
        scheduleAutoDim()
    }

    private func scheduleAutoDim() {
        dimWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.screenDimmed else { return }
            self.savedBrightness = max(UIScreen.main.brightness, 0.05)
            UIScreen.main.brightness = 0.0
            self.screenDimmed = true
        }
        dimWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autoDimSeconds, execute: work)
    }

    private func cancelAutoDim() {
        dimWork?.cancel()
        dimWork = nil
    }

    private func restoreBrightness() {
        guard screenDimmed else { return }
        UIScreen.main.brightness = savedBrightness
        screenDimmed = false
    }

    private func isRunning() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return running
    }

    private func setRunning(_ v: Bool) {
        stateLock.lock(); running = v; stateLock.unlock()
    }

    private func currentEncoder() -> Encoder? {
        stateLock.lock(); defer { stateLock.unlock() }; return encoder
    }

    private func startInternal() {
        guard !isRunning() else { return }
        let activeMode = currentMode()
        let w = activeMode.width
        let h = activeMode.height
        let f = activeMode.fps
        let activeMbps = effectiveBitrateMbps(for: activeMode)
        DispatchQueue.main.async { [weak self] in self?.bitrateSummary = "\(Int(activeMbps)) Mb/s" }
        let bitrate = Int((activeMbps * 1_000_000).rounded())
        setRunning(true)
        guard ensureCameraPermission() else {
            setRunning(false)
            NSLog("IOSCAM: brak uprawnienia kamery")
            return
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .back
        )
        guard let dev = discovery.devices.first,
              let format = pickFormat(dev, width: w, height: h, fps: f) else {
            setRunning(false)
            NSLog("IOSCAM: brak kamery %dx%d@%d", w, h, f)
            return
        }
        do {
            try configure(dev, format: format, fps: f)
        } catch {
            setRunning(false)
            NSLog("IOSCAM: konfiguracja kamery: %@", error.localizedDescription)
            return
        }

        let s = AVCaptureSession()
        s.beginConfiguration()
        s.sessionPreset = .inputPriority
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            guard s.canAddInput(input) else { throw NSError(domain: "IOSCAM", code: -1) }
            s.addInput(input)
        } catch {
            setRunning(false)
            NSLog("IOSCAM: kamera: %@", error.localizedDescription)
            return
        }

        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: videoQueue)
        guard s.canAddOutput(out) else {
            setRunning(false)
            NSLog("IOSCAM: nie mozna dodac wyjscia wideo")
            return
        }
        s.addOutput(out)

        let coord = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: nil)
        let angle = lockedLandscapeAngle(coord)
        lockedRotationAngle = angle
        if let conn = out.connection(with: .video) {
            if conn.isVideoMirroringSupported { conn.isVideoMirrored = false }
            // Stabilizacja: zostawiamy decyzje iPhone'owi (natywne ustawienie polaczenia).
            // Kamera zablokowana poziomo (0/180) – pion (90/270) jest ignorowany.
            if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
        }
        s.commitConfiguration()

        let enc: Encoder
        do {
            let rcMode = currentRateControlMode()
            enc = Encoder(width: w, height: h, fps: f, bitrate: bitrate, rateMode: rcMode) { [weak self] frame in
                self?.handleEncodedFrame(frame)
            } onLog: { [weak self] msg in
                self?.logEvent(msg)
            }
            try enc.start()
        } catch {
            setRunning(false)
            s.stopRunning()
            NSLog("IOSCAM: enkoder: %@", error.localizedDescription)
            return
        }

        let srv = IriunServer(
            width: w, height: h, fps: f,
            onKeyFrame: { [weak self] in
                guard let self else { return }
                self.currentEncoder()?.requestKeyFrame()
            },
            onWrite: { [weak self] durationSec, bytes, latencyMs in
                self?.noteWrite(durationMs: durationSec * 1000.0, bytes: bytes, latencyMs: latencyMs)
            },
            onWriteFailure: {},
            onEvent: { [weak self] msg in self?.logEvent(msg) }
        )

        session = s
        self.output = out
        device = dev
        stateLock.lock()
        encoder = enc; server = srv
        stateLock.unlock()
        metricsLock.lock()
        prevSentBytes = 0
        prevStatsTime = ProcessInfo.processInfo.systemUptime
        latencyEwmaMs = 0
        sendEwmaMs = 0
        frameKBEwma = 0
        capturedFrames = 0; encodedFrames = 0
        prevCapturedFrames = 0; prevEncodedFrames = 0
        lastMetrics = [:]
        runtimeBitrateMbps = activeMbps
        effectiveBitrateMbps = activeMbps
        congestedTicks = 0
        stableTicks = 0
        metricsLock.unlock()
        let nowUp = ProcessInfo.processInfo.systemUptime
        watchdogLock.lock()
        encRestartTimes = []
        watchdogStallSec = 0
        captureStallSec = 0
        lastEncRestartAt = nowUp
        lastFullRestartAt = nowUp
        watchdogLock.unlock()
        startStatsTimer()
        logEvent("stream start \(activeMode.key) \(w)x\(h)@\(f) @ \(Int(activeMbps)) Mb/s (HDR \(DEFAULT_HDR_ENABLED ? "on" : "off"))")

        guard srv.start() else {
            stopInternal()
            NSLog("IOSCAM: port %d zajety", PORT)
            return
        }
        s.startRunning()
        startMicrophone()
        let t = DispatchSource.makeTimerSource(queue: sessionQueue)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self, let conn = self.output?.connection(with: .video) else { return }
            // Utrzymuje staly poziomy kat nawet gdy telefon zostanie obrocony do pionu.
            let angle = self.lockedRotationAngle
            if conn.isVideoRotationAngleSupported(angle), conn.videoRotationAngle != angle {
                conn.videoRotationAngle = angle
            }
        }
        t.resume()
        timer = t

    }

    /// Kamera zablokowana poziomo: mapuje kat z RotationCoordinator na 0/180 stopni.
    /// Wartosci 90/270 (telefon w pionie) sa traktowane jak 0, wiec strumien zostaje 16:9.
    private func lockedLandscapeAngle(_ coord: AVCaptureDevice.RotationCoordinator) -> CGFloat {
        let raw = coord.videoRotationAngleForHorizonLevelCapture.truncatingRemainder(dividingBy: 360)
        let n = raw < 0 ? raw + 360 : raw
        return (n >= 135 && n < 225) ? 180 : 0
    }

    private func currentServer() -> IriunServer? {
        stateLock.lock(); defer { stateLock.unlock() }; return server
    }

    private func startStatsTimer() {
        statsTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: statsQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.updateHud() }
        t.resume()
        statsTimer = t
    }

    // Keep the selected bitrate as the ceiling. Back off toward 5 Mb/s when
    // receiver queues fill or frames are skipped, then recover after queues clear.
    private func adjustBitrateForNetwork() {
        guard let pressure = currentServer()?.sampleNetworkPressure(),
              let enc = currentEncoder() else { return }
        metricsLock.lock()
        let target = runtimeBitrateMbps
        let old = effectiveBitrateMbps
        var next = old
        if pressure {
            congestedTicks += 1
            stableTicks = 0
            if congestedTicks >= 2 {
                // Small periodic steps avoid visible quality pumping while
                // still backing off quickly when the receiver queue fills.
                next = max(MIN_BITRATE_MBPS, old * 0.90)
                congestedTicks = 0
            }
        } else {
            congestedTicks = 0
            stableTicks += 1
            if stableTicks >= 5 {
                // Recover slowly so bitrate does not oscillate around the
                // network's sustainable capacity.
                next = min(target, old * 1.03 + 0.25)
                stableTicks = 0
            }
        }
        if abs(next - old) >= 0.1 { effectiveBitrateMbps = min(target, max(MIN_BITRATE_MBPS, next)) }
        let effective = effectiveBitrateMbps
        metricsLock.unlock()
        if abs(next - old) >= 0.1 {
            enc.setBitrate(Int((effective * 1_000_000).rounded()))
            DispatchQueue.main.async { [weak self] in
                self?.bitrateSummary = String(format: "%.0f Mb/s", effective)
            }
        }
    }

    private func updateHud() {
        let cpu = cpuUsagePercent()
        let (ramUsed, ramTotal) = ramUsageMB()
        let now = ProcessInfo.processInfo.systemUptime
        metricsLock.lock()
        let sent = currentServer()?.sentBytes() ?? prevSentBytes
        let dt = max(now - prevStatsTime, 0.001)
        let mbps = Double(sent &- prevSentBytes) * 8.0 / dt / 1_000_000.0
        prevSentBytes = sent
        prevStatsTime = now
        let captured = capturedFrames
        let encoded = encodedFrames
        let lat = latencyEwmaMs
        let sendMs = sendEwmaMs
        let frameKB = frameKBEwma
        let fpsEnc = Double(encoded - prevEncodedFrames) / dt
        let fpsCam = Double(captured - prevCapturedFrames) / dt
        prevEncodedFrames = encoded
        prevCapturedFrames = captured
        metricsLock.unlock()

        // Najpierw watchdog (moze wymienic enkoder albo zlecic pelny restart), potem statystyki.
        adjustBitrateForNetwork()
        metricsLock.lock()
        let encoderTargetMbps = effectiveBitrateMbps
        metricsLock.unlock()
        let encHealth = currentEncoder()?.health() ?? [:]
        let encoderExpected = currentServer()?.shouldEncode() ?? false
        runWatchdog(fpsCam: fpsCam, fpsEnc: fpsEnc, target: currentMode().fps, encHealth: encHealth, encoderExpected: encoderExpected)
        let thermo: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermo = "nominalna"
        case .fair: thermo = "ciepła"
        case .serious: thermo = "gorąca"
        case .critical: thermo = "przegrzana"
        @unknown default: thermo = "?"
        }
        let gpuName = gpuDevice?.name ?? "GPU"
        let gpuMem = Double(gpuDevice?.currentAllocatedSize ?? 0) / 1_048_576.0
        let targetFps = currentMode().fps
        let encodeMs = (encHealth["encodeMsAvg"] as? Double) ?? 0
        let encodeMsMax = (encHealth["encodeMsMax"] as? Double) ?? 0
        let submitMs = (encHealth["submitMsAvg"] as? Double) ?? 0
        let metrics: [String: Any] = [
            "fpsEncoded": fpsEnc,
            "fpsCamera": fpsCam,
            "targetFps": targetFps,
            "latencyMs": lat,
            "mbps": mbps,
            "encoderTargetMbps": encoderTargetMbps,
            "cpuPct": cpu,
            "ramUsedMB": ramUsed,
            "ramTotalMB": ramTotal,
            "gpuAllocatedMB": gpuMem,
            "thermal": thermo,
            "encodeMs": encodeMs,
            "encodeMsMax": encodeMsMax,
            "submitMs": submitMs,
            "sendMs": sendMs,
            "frameKB": frameKB,
        ]
        watchdogLock.lock()
        let wd: [String: Any] = [
            "encoderRestarts": encRestarts,
            "streamRestarts": streamRestarts,
            "stallSeconds": watchdogStallSec,
            "captureStallSeconds": captureStallSec,
            "lastReason": watchdogReason,
            "encoderErrors": encHealth["errors"] ?? 0,
            "encoderConsecutiveErrors": encHealth["consecutiveErrors"] ?? 0,
            "encoderDrops": encHealth["drops"] ?? 0,
            "encoderKeyFrames": encHealth["keyFrames"] ?? 0,
        ]
        watchdogLock.unlock()
        metricsLock.lock(); lastMetrics = metrics; watchdogInfo = wd; metricsLock.unlock()

        let micObj = currentMic()
        let micState: String
        if !isMicWanted() {
            micState = "wył."
        } else if let micObj, micObj.isRunning {
            micState = String(format: "ON • %d paczek • %.1f kB • poziom %.2f",
                              micObj.packetsSent, Double(micObj.bytesSent) / 1000.0, micObj.currentLevel)
        } else {
            micState = "oczekuje"
        }
        let lines = [
            encoderExpected ? "Transmisja aktywna" : "Transmisja wstrzymana • brak klientów wideo",
            String(format: "FPS: %.1f / %d (kamera %.1f)", fpsEnc, targetFps, fpsCam),
            String(format: "Latencja app: %.0f ms", lat),
            String(format: "Enkoder: %.1f ms (max %.1f) • Wysyłka: %.2f ms • Klatka: %.0f kB", encodeMs, encodeMsMax, sendMs, frameKB),
            String(format: "CPU: %.0f%%  RAM: %.0f/%.0f MB", cpu, ramUsed, ramTotal),
            "GPU: \(gpuName) (pam. \(String(format: "%.1f", gpuMem)) MB)",
            String(format: "Sieć: %.1f Mb/s", mbps),
            "Mikrofon: \(micState)",
            "Termika: \(thermo)",
        ]
        DispatchQueue.main.async { [weak self] in self?.hudLines = lines }
    }

    private func runWatchdog(fpsCam: Double, fpsEnc: Double, target: Int, encHealth: [String: Any], encoderExpected: Bool) {
        guard isRunning() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let t = Double(max(1, target))
        let consecutive = (encHealth["consecutiveErrors"] as? Int) ?? 0
        let mode = currentMode()

        var doEncRestart = false
        var doFullRestart = false
        var reason = ""
        var recentCount = 0

        watchdogLock.lock()
        encRestartTimes = encRestartTimes.filter { now - $0 < 60.0 }
        recentCount = encRestartTimes.count
        let active = appActive
        let sinceEnc = now - lastEncRestartAt
        let sinceFull = now - lastFullRestartAt
        // Enkoder zawieszony: kamera dostarcza klatki, ale z VT nie wychodzi prawie nic.
        if !encoderExpected {
            watchdogStallSec = 0
        } else if fpsCam >= t * 0.4 && fpsEnc < t * 0.35 && sinceEnc > 4.0 {
            watchdogStallSec += 1
        } else if fpsEnc >= t * 0.5 || fpsCam < t * 0.2 {
            watchdogStallSec = 0
        }
        // Kamera milczy (np. przerwanie sesji AVCapture) tylko wtedy, gdy aplikacja jest aktywna.
        if active && fpsCam < t * 0.2 && (!encoderExpected || fpsEnc < t * 0.2) && sinceFull > 15.0 {
            captureStallSec += 1
        } else {
            captureStallSec = 0
        }
        let stall = watchdogStallSec
        let capStall = captureStallSec

        if encoderExpected && consecutive >= 10 && sinceEnc > 2.0 {
            if recentCount >= 3 {
                doFullRestart = true
                reason = "powtarzane bledy VT (\(consecutive) z rzedu, \(recentCount) restartow w 60 s)"
            } else {
                doEncRestart = true
                reason = "VT blad z rzedu \(consecutive)"
            }
        } else if stall >= 3 && sinceEnc > 4.0 {
            if recentCount >= 3 {
                doFullRestart = true
                reason = "powtarzajace sie zawieszenie enkodera (\(recentCount) restartow w 60 s)"
            } else {
                doEncRestart = true
                reason = "zawieszenie enkodera \(stall) s (kamera \(Int(fpsCam.rounded())) fps, enkoder \(Int(fpsEnc.rounded())) fps)"
            }
        } else if capStall >= 8 && active {
            doFullRestart = true
            reason = "brak klatek z kamery przez \(capStall) s"
        }
        if doFullRestart {
            streamRestarts += 1
            lastFullRestartAt = now
            lastEncRestartAt = now
            encRestartTimes = []
            watchdogStallSec = 0
            captureStallSec = 0
            watchdogReason = reason
        } else if doEncRestart {
            lastEncRestartAt = now
            watchdogStallSec = 0
            watchdogReason = reason
        }
        let streamCount = streamRestarts
        watchdogLock.unlock()

        if doFullRestart {
            logEvent("watchdog: pelny restart strumienia #\(streamCount) (\(reason))")
            sessionQueue.async { [weak self] in
                guard let self else { return }
                self.stopInternal()
                self.startInternal()
            }
            return
        }
        if doEncRestart {
            // Odtworzenie samego VTCompressionSession: klienci zostaja polaczeni, nowy enkoder
            // dostaje klatke kluczowa, a serwer pobiera aktualny enkoder przez currentEncoder().
            let bps = Int((effectiveBitrateMbps(for: mode) * 1_000_000).rounded())
            do {
                let newEnc = Encoder(width: mode.width, height: mode.height, fps: mode.fps, bitrate: bps, rateMode: currentRateControlMode()) { [weak self] frame in
                    self?.handleEncodedFrame(frame)
                } onLog: { [weak self] msg in
                    self?.logEvent(msg)
                }
                try newEnc.start()
                stateLock.lock()
                if !running {
                    stateLock.unlock()
                    newEnc.stop()
                    return
                }
                let old = encoder
                encoder = newEnc
                stateLock.unlock()
                old?.stop()
                newEnc.requestKeyFrame()
                watchdogLock.lock()
                encRestarts += 1
                lastEncRestartAt = ProcessInfo.processInfo.systemUptime
                encRestartTimes.append(lastEncRestartAt)
                let n = encRestarts
                watchdogLock.unlock()
                logEvent("watchdog: restart enkodera #\(n) (\(reason))")
            } catch {
                logEvent("watchdog: nie udalo sie odtworzyc enkodera (\(error.localizedDescription)); kolejna proba za chwile")
                watchdogLock.lock(); lastEncRestartAt = ProcessInfo.processInfo.systemUptime; watchdogLock.unlock()
            }
        }
    }

    private func cpuUsagePercent() -> Double {
        var numCPU: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPU, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else { return 0 }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let st = 4 // user, system, idle, nice
        let n = Int(numCPU)
        var current = [UInt32](repeating: 0, count: n * st)
        for i in 0..<(n * st) {
            current[i] = UInt32(bitPattern: info[i])
        }
        defer { prevCPU = current }
        guard let prev = prevCPU, prev.count == current.count else { return 0 }
        var busy = 0.0
        var total = 0.0
        for i in Swift.stride(from: 0, to: current.count, by: st) {
            let user = Double(current[i]) - Double(prev[i])
            let system = Double(current[i + 1]) - Double(prev[i + 1])
            let idle = Double(current[i + 2]) - Double(prev[i + 2])
            let nice = Double(current[i + 3]) - Double(prev[i + 3])
            busy += user + system + nice
            total += user + system + idle + nice
        }
        return total > 0 ? busy / total * 100.0 : 0
    }

    private func ramUsageMB() -> (Double, Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        let used = kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576.0 : 0
        let total = Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576.0
        return (used, total)
    }

    private func stopInternal() {
        setRunning(false)
        stopMicrophone()
        statsTimer?.cancel(); statsTimer = nil
        timer?.cancel(); timer = nil
        output?.setSampleBufferDelegate(nil, queue: nil)
        session?.stopRunning(); session = nil
        output = nil; device = nil; lockedRotationAngle = 0
        stateLock.lock()
        let enc = encoder; let srv = server
        encoder = nil; server = nil
        stateLock.unlock()
        enc?.stop()
        srv?.stop()
        watchdogLock.lock()
        encRestartTimes = []
        watchdogStallSec = 0
        captureStallSec = 0
        watchdogLock.unlock()
    }

    private func ensureCameraPermission() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined:
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            AVCaptureDevice.requestAccess(for: .video) { granted in ok = granted; sem.signal() }
            _ = sem.wait(timeout: .now() + 120)
            return ok
        default: return false
        }
    }

    private func pickFormat(_ dev: AVCaptureDevice, width: Int, height: Int, fps: Int) -> AVCaptureDevice.Format? {
        var best: (AVCaptureDevice.Format, Double)?
        for f in dev.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard Int(d.width) == width, Int(d.height) == height else { continue }
            guard f.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }) else { continue }
            let mx = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? Double(fps)
            // Preferuj format wspierajacy HDR, gdy HDR ma byc wlaczony.
            let hdrPenalty = (DEFAULT_HDR_ENABLED && !f.isVideoHDRSupported) ? 500.0 : 0.0
            let score = abs(mx - Double(fps)) + hdrPenalty
            if best == nil || score < best!.1 { best = (f, score) }
        }
        return best?.0
    }

    private func configure(_ dev: AVCaptureDevice, format: AVCaptureDevice.Format, fps: Int) throws {
        try dev.lockForConfiguration()
        defer { dev.unlockForConfiguration() }
        // Ustawiamy tylko to, co wynika z wybranego trybu wideo (format + 30/60 fps).
        dev.activeFormat = format
        let fd = CMTime(value: 1, timescale: CMTimeScale(fps))
        dev.activeVideoMinFrameDuration = fd
        dev.activeVideoMaxFrameDuration = fd
        // Reszte ustawien kamery zostawiamy iPhone'owi (natywne auto):
        // AF/AE/AWB w trybie ciaglym (auto), auto HDR/EDR, auto Low Light, zoom 1x, stabilizacja wg iOS.
        if dev.isFocusModeSupported(.continuousAutoFocus) {
            dev.focusMode = .continuousAutoFocus
        } else if dev.isFocusModeSupported(.autoFocus) {
            dev.focusMode = .autoFocus
        }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
        // NIE wymuszamy: HDR/EDR, face-driven AE, EV bias, Low Light, zoom, stabilizacji – decyduje iPhone.
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        stateLock.lock()
        let run = running
        let enc = encoder
        let srv = server
        stateLock.unlock()
        guard run, let enc, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        metricsLock.lock(); capturedFrames += 1; metricsLock.unlock()
        // Snapshot remains available through the API even while transmission is paused.
        guard srv?.shouldEncode() == true, enc.tryAcquireSlot() else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let us = Int64((CMTimeGetSeconds(pts) * 1_000_000).rounded())
        let capturedNs = DispatchTime.now().uptimeNanoseconds
        enc.encode(pb, ptsUs: max(0, us), capturedNs: capturedNs)
    }

    private func handleEncodedFrame(_ frame: Frame) {
        metricsLock.lock(); encodedFrames += 1; metricsLock.unlock()
        currentServer()?.send(frame)
    }

    private func noteWrite(durationMs: Double, bytes: Int, latencyMs: Double) {
        metricsLock.lock()
        latencyEwmaMs = latencyEwmaMs <= 0 ? latencyMs : latencyEwmaMs * 0.9 + latencyMs * 0.1
        sendEwmaMs = sendEwmaMs <= 0 ? durationMs : sendEwmaMs * 0.9 + durationMs * 0.1
        let kb = Double(bytes) / 1024.0
        frameKBEwma = frameKBEwma <= 0 ? kb : frameKBEwma * 0.9 + kb * 0.1
        metricsLock.unlock()
    }
}
