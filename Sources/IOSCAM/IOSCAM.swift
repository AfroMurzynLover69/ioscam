import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import UIKit
import Darwin
import Metal
import CoreImage
import os

/// Szybki, nieuczciwy zamek dla gorącej ścieżki wideo (zamiast cięższego NSLock).
private final class UnfairLock {
    private var raw = os_unfair_lock_s()
    @inline(__always) func lock() { os_unfair_lock_lock(&raw) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(&raw) }
}

private let PORT: UInt16 = 4699
private let PORT_AUDIO: UInt16 = 4701
private let SERVICE = "_iriunwebcam._tcp"

// Profile jakosciowe webcam (HEVC). Domyslnie 1080p30 300 Mb/s (najostrzejsza twarz bez filtrow); 720p30 300 Mb/s; 720p60 150 Mb/s; 1080p60 10 Mb/s; 4K30 60 Mb/s; 4K60 5 Mb/s.
private struct VideoMode {
    let key: String
    let width: Int
    let height: Int
    let fps: Int
    let mbps: Double
}

private let VIDEO_MODES: [String: VideoMode] = [
    "720p30": VideoMode(key: "720p30", width: 1280, height: 720, fps: 30, mbps: 300.0),
    "720p60": VideoMode(key: "720p60", width: 1280, height: 720, fps: 60, mbps: 150.0),
    "1080p30": VideoMode(key: "1080p30", width: 1920, height: 1080, fps: 30, mbps: 300.0),
    "1080p60": VideoMode(key: "1080p60", width: 1920, height: 1080, fps: 60, mbps: 10.0),
    "4k30": VideoMode(key: "4k30", width: 3840, height: 2160, fps: 30, mbps: 60.0),
    "4k60": VideoMode(key: "4k60", width: 3840, height: 2160, fps: 60, mbps: 5.0),
]
private let DEFAULT_VIDEO_MODE = "720p30"
private let VIDEO_MODE_DEFAULTS_KEY = "iriun.v2.videoMode"
// Tryby kontroli bitrate'u VideoToolbox:
//  std_cbr      - standardowy rate control + ConstantBitRate (domyslny: zdejmuje limit ~110 Mb/s z low-latency RC)
//  std_abr      - standardowy rate control + AverageBitRate (bez DataRateLimits)
//  std_abr_limit- standardowy rate control + AverageBitRate + DataRateLimits
//  ll_abr_limit - low-latency RC + AverageBitRate + DataRateLimits (stary domyslny; limit ~110 Mb/s przy 720p60)
//  ll_abr       - low-latency RC + tylko AverageBitRate (bez DataRateLimits)
//  ll_cbr       - low-latency RC + ConstantBitRate
private let RATE_CONTROL_MODES = ["ll_abr_limit", "ll_abr", "ll_cbr", "std_abr_limit", "std_abr", "std_cbr"]
private let RATE_CONTROL_DEFAULTS_KEY = "iriun.v2.rateControlMode.v2"
private let DEFAULT_RATE_CONTROL_MODE = "std_cbr"
private let MIC_LEGACY_DEFAULTS_KEY = "iriun.v2.micEnabled"
private let BITRATE_OVERRIDE_DEFAULTS_KEY = "iriun.v2.runtimeMbpsByMode"
private let DEFAULT_EXPOSURE_BIAS_EV: Float = 0.0
private let DEFAULT_HDR_ENABLED = true

@main
struct IOSCAMApp: SwiftUI.App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var stream = CameraStream()
    @State private var showSettings = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.title3)
                    .padding(12)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                ForEach(stream.hudLines, id: \.self) { line in
                    Text(line)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(12)
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
            stream.registerTouch()
        })
        .statusBarHidden(true)
        .sheet(isPresented: $showSettings) {
            SettingsView(stream: stream)
                .preferredColorScheme(.dark)
        }
        .onAppear { stream.start() }
        .onDisappear { stream.stop() }
        .onChange(of: scenePhase) { _, phase in
            stream.sceneChanged(phase == .active)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var stream: CameraStream
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Kamera") {
                    Picker("Tryb wideo", selection: Binding(
                        get: { stream.videoModeKey },
                        set: { _ = stream.setResolution($0) }
                    )) {
                        Text("720p30").tag("720p30")
                        Text("720p60").tag("720p60")
                        Text("1080p30").tag("1080p30")
                        Text("1080p60").tag("1080p60")
                        Text("4K30").tag("4k30")
                        Text("4K60").tag("4k60")
                    }
                    .pickerStyle(.menu)
                    Text("Wybrany: \(modeSummary)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("AF • autoekspozycja iOS uwzględniająca twarz • AWB • HDR włączony (gdy obsługiwany) • zmiana trybu restartuje strumień")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("4K60 wymaga mocnego Wi-Fi (idealnie 5 GHz) • działa z IriunCamPC (v2) oraz oryginalnym Iriun Webcam • enkoder sam się odtwarza po zawieszeniu")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Dźwięk i API") {
                    Toggle("Wysyłaj mikrofon do PC", isOn: Binding(
                        get: { stream.micEnabled },
                        set: { _ = stream.setMicEnabled($0 ? "on" : "off") }
                    ))
                    Toggle("Lokalne API HTTP", isOn: Binding(
                        get: { stream.apiEnabled },
                        set: { stream.setAPIEnabled($0) }
                    ))
                    Text("API działa w sieci lokalnej na porcie 4700.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Sprzęt (iOS)") {
                    ForEach(stream.hardwareLines, id: \.self) { line in
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Bitrate") {
                    paramRow("Stały", modeBitrate)
                    Text("Bitrate można zmienić w locie przez GET /bitrate?mbps=X (nadpisanie jest zapamiętywane osobno dla każdego trybu).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Diagnostyka") {
                    Button {
                        stream.runDiagnostics()
                    } label: {
                        Label("Uruchom test diagnostyczny", systemImage: "stethoscope")
                    }
                    ForEach(stream.diagLines, id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Ustawienia")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Gotowe") { dismiss() }
                }
            }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
            stream.registerTouch()
        })
    }

    private func paramRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private var modeSummary: String {
        switch stream.videoModeKey {
        case "4k60": return "4K 3840×2160 • 60 fps • HEVC"
        case "4k30": return "4K 3840×2160 • 30 fps • HEVC"
        case "1080p60": return "1080p 1920×1080 • 60 fps • HEVC"
        case "720p60": return "720p 1280×720 • 60 fps • HEVC"
        case "720p30": return "720p 1280×720 • 30 fps • HEVC"
        default: return "1080p 1920×1080 • 30 fps • HEVC"
        }
    }

    private var modeBitrate: String { stream.bitrateSummary }

}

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
    private let startedAt = Date()
    private var api: StatusAPI?

    // Mikrofon: przechwytywanie AVAudioEngine -> mono PCM s16le 48 kHz -> pakiet 0x0C.
    private let audioLock = UnfairLock()
    private var mic: MicrophoneCapture?
    private var micWanted = true

    @Published var hardwareLines: [String] = []
    @Published var hudLines: [String] = []
    @Published var diagLines: [String] = []
    @Published private(set) var micEnabled = true
    @Published private(set) var apiEnabled = true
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
        micWanted = UserDefaults.standard.object(forKey: MIC_LEGACY_DEFAULTS_KEY) as? Bool ?? true
        micEnabled = micWanted
        apiEnabled = UserDefaults.standard.object(forKey: "iriun.v2.apiEnabled") as? Bool ?? true
        if let savedRc = UserDefaults.standard.string(forKey: RATE_CONTROL_DEFAULTS_KEY),
           RATE_CONTROL_MODES.contains(savedRc) {
            rateControlMode = savedRc
        }
    }

    private func currentRateControlMode() -> String {
        stateLock.lock(); defer { stateLock.unlock() }; return rateControlMode
    }

    /// Zmiana trybu kontroli bitrate'u VideoToolbox (GET /ratecontrol?mode=...). Restartuje strumien.
    @discardableResult
    func setRateControlMode(_ raw: String) -> Bool {
        let v = raw.lowercased()
        guard RATE_CONTROL_MODES.contains(v) else { return false }
        stateLock.lock(); let same = rateControlMode == v; rateControlMode = v; stateLock.unlock()
        UserDefaults.standard.set(v, forKey: RATE_CONTROL_DEFAULTS_KEY)
        guard !same else { return true }
        logEvent("rate control -> \(v)")
        let wasRunning = isRunning()
        sessionQueue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            guard let self else { return }
            self.stopInternal()
            if wasRunning { self.startInternal() }
        }
        return true
    }

    private func isMicWanted() -> Bool {
        audioLock.lock(); defer { audioLock.unlock() }; return micWanted
    }

    private func currentMic() -> MicrophoneCapture? {
        audioLock.lock(); defer { audioLock.unlock() }; return mic
    }

    @discardableResult
    func setMicEnabled(_ raw: String) -> Bool {
        let value: Bool
        switch raw.lowercased() {
        case "on", "1", "true", "yes": value = true
        case "off", "0", "false", "no": value = false
        default: return false
        }
        audioLock.lock(); micWanted = value; audioLock.unlock()
        UserDefaults.standard.set(value, forKey: MIC_LEGACY_DEFAULTS_KEY)
        DispatchQueue.main.async { [weak self] in self?.micEnabled = value }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isMicWanted() && self.isRunning() {
                if self.currentMic() == nil { self.startMicrophone() }
            } else {
                self.stopMicrophone()
            }
        }
        return true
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

    /// Zapamietany w UserDefaults nadpisany bitrate (GET /bitrate?mbps=X) dla danego trybu.
    /// Dzieki temu np. 4K30 ustawione na 20 Mb/s pozostaje 20 Mb/s po restarcie aplikacji.
    private func savedBitrateOverride(for modeKey: String) -> Double? {
        guard let raw = UserDefaults.standard.dictionary(forKey: BITRATE_OVERRIDE_DEFAULTS_KEY),
              let num = raw[modeKey] as? NSNumber else { return nil }
        let v = num.doubleValue
        return (v.isFinite && v >= 1 && v <= 1000) ? v : nil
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
    private let snapshotLock = UnfairLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private let ciContext = CIContext(options: nil)
    private var capturedFrames = 0
    private var encodedFrames = 0
    private var prevCapturedFrames = 0
    private var prevEncodedFrames = 0
    private var lastMetrics: [String: Any] = [:]
    private var runtimeBitrateMbps: Double = VIDEO_MODES[DEFAULT_VIDEO_MODE]!.mbps
    private var effectiveBitrateMbps: Double = VIDEO_MODES[DEFAULT_VIDEO_MODE]!.mbps
    private var congestedTicks = 0
    private var stableTicks = 0
    private let logLock = UnfairLock()
    private var logs: [String] = []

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
        let t = String(format: "%.1f", ProcessInfo.processInfo.systemUptime)
        logLock.lock()
        logs.append("[\(t)s] \(msg)")
        if logs.count > 120 { logs.removeFirst(logs.count - 120) }
        logLock.unlock()
        NSLog("IOSCAM: %@", msg)
    }

    private func logsSnapshot() -> [String] {
        logLock.lock(); defer { logLock.unlock() }; return logs
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            self.scheduleAutoDim()
            self.updateAPIListener()
        }
        sessionQueue.async { [weak self] in self?.startInternal() }
    }

    /// Testowa zmiana stabilizacji w locie (GET /stab?mode=off|auto|standard|cinematic).
    func stabCommand(_ raw: String) -> Bool {
        let mode: AVCaptureVideoStabilizationMode
        switch raw.lowercased() {
        case "off", "0", "no": mode = .off
        case "standard": mode = .standard
        case "cinematic": mode = .cinematic
        case "auto", "on", "1": mode = .auto
        default: return false
        }
        return sessionQueue.sync {
            guard let conn = output?.connection(with: .video), conn.isVideoStabilizationSupported else { return false }
            conn.preferredVideoStabilizationMode = mode
            logEvent("stabilizacja -> \(raw)")
            return true
        }
    }

    func setAPIEnabled(_ enabled: Bool) {
        apiEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "iriun.v2.apiEnabled")
        updateAPIListener()
    }

    private func updateAPIListener() {
        guard apiEnabled else {
            api?.stop()
            api = nil
            return
        }
        if api != nil { return }
        let srv = StatusAPI(
            port: 4700,
            snapshot: { [weak self] in self?.apiStatus() ?? ["ok": false] },
            onTorch: { [weak self] raw in self?.torchCommand(raw) ?? false },
            onBitrate: { [weak self] mbps in self?.runtimeBitrate(mbps) ?? false },
            onStab: { [weak self] raw in self?.stabCommand(raw) ?? false },
            onCamera: { [weak self] values in self?.cameraCommand(values) ?? false },
            onKeyFrame: { [weak self] in self?.requestKeyFrame() ?? false },
            onStream: { [weak self] raw in self?.streamCommand(raw) ?? false },
            onSnapshot: { [weak self] in self?.snapshotJPEG() },
            onDiag: { [weak self] in self?.diagnostics() ?? ["ok": false] },
            onRateControl: { [weak self] raw in self?.setRateControlMode(raw) ?? false }
        )
        srv.start()
        self.api = srv
        self.logEvent("start aplikacji + API 4700")
    }

    /// Testowa zmiana bitrate'u w locie (GET /bitrate?mbps=X).
    func runtimeBitrate(_ mbps: Double) -> Bool {
        guard mbps.isFinite, mbps >= 1, mbps <= 1000 else { return false }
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

    func torchCommand(_ raw: String) -> Bool {
        let q = raw.lowercased()
        let target: Bool
        if ["1", "on", "true", "yes"].contains(q) {
            target = true
        } else if ["0", "off", "false", "no"].contains(q) {
            target = false
        } else if q == "toggle" {
            let cur = sessionQueue.sync { device?.torchMode == .on }
            target = !cur
        } else {
            return false
        }
        return sessionQueue.sync {
            guard let dev = device, dev.hasTorch else { return false }
            do {
                try dev.lockForConfiguration()
                if target {
                    if dev.isTorchModeSupported(.on) { try dev.setTorchModeOn(level: 1.0) } else { dev.unlockForConfiguration(); return false }
                } else {
                    dev.torchMode = .off
                }
                dev.unlockForConfiguration()
                return true
            } catch {
                return false
            }
        }
    }

    /// Controls accepted by GET /camera?...: native iOS camera settings (zoom, focus,
    /// exposure, wb, torch, stabilization, hdr, lowLight) and resolution mode.
    func cameraCommand(_ values: [String: String]) -> Bool {
        // Filtry beauty zostaly usuniete – odrzucamy stare klucze API.
        let removedKeys: Set<String> = ["beauty", "tone", "bright", "beautyOn"]
        if values.keys.contains(where: { removedKeys.contains($0) }) { return false }
        var deviceValues = values
        var modeRaw: String?
        if let r = deviceValues.removeValue(forKey: "resolution") { modeRaw = r }
        if let r = deviceValues.removeValue(forKey: "mode") { modeRaw = r }
        if let raw = modeRaw {
            guard setResolution(raw) else { return false }
            if deviceValues.isEmpty { return true }
        }
        if deviceValues.isEmpty { return true }
        return deviceCameraCommand(deviceValues)
    }

    private func deviceCameraCommand(_ values: [String: String]) -> Bool {
        sessionQueue.sync { () -> Bool in
            guard let dev = device else { return false }
            do {
                try dev.lockForConfiguration()
                defer { dev.unlockForConfiguration() }

                if values["reset"] == "1" {
                    // Powrot do natywnych automatyki iPhone'a (bez wymuszania HDR/EV/zoom/stabilizacji).
                    if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
                    if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                    if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
                    return true
                }

                if let raw = values["zoom"] {
                    guard let factor = Double(raw), factor.isFinite else { return false }
                    dev.videoZoomFactor = CGFloat(min(max(factor, Double(dev.minAvailableVideoZoomFactor)), Double(dev.maxAvailableVideoZoomFactor)))
                }

                if let raw = values["focus"] {
                    switch raw.lowercased() {
                    case "continuous", "auto-continuous":
                        guard dev.isFocusModeSupported(.continuousAutoFocus) else { return false }
                        dev.focusMode = .continuousAutoFocus
                    case "auto", "once":
                        guard dev.isFocusModeSupported(.autoFocus) else { return false }
                        dev.focusMode = .autoFocus
                    case "locked", "manual":
                        guard dev.isFocusModeSupported(.locked) else { return false }
                        if let rawLens = values["focusLens"] {
                            guard let lens = Double(rawLens), lens.isFinite else { return false }
                            dev.setFocusModeLocked(lensPosition: Float(min(max(lens, 0), 1)), completionHandler: nil)
                        } else {
                            dev.focusMode = .locked
                        }
                    default: return false
                    }
                }

                if let raw = values["exposure"] {
                    switch raw.lowercased() {
                    case "continuous", "auto-continuous":
                        guard dev.isExposureModeSupported(.continuousAutoExposure) else { return false }
                        dev.exposureMode = .continuousAutoExposure
                    case "auto", "once":
                        guard dev.isExposureModeSupported(.autoExpose) else { return false }
                        dev.exposureMode = .autoExpose
                    case "locked", "manual":
                        guard dev.isExposureModeSupported(.locked) else { return false }
                        dev.exposureMode = .locked
                    default: return false
                    }
                }
                if let rawBias = values["exposureBias"] {
                    guard let bias = Double(rawBias), bias.isFinite else { return false }
                    dev.setExposureTargetBias(Float(min(max(bias, Double(dev.minExposureTargetBias)), Double(dev.maxExposureTargetBias))), completionHandler: nil)
                }

                if let raw = values["wb"] {
                    switch raw.lowercased() {
                    case "auto", "continuous":
                        guard dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return false }
                        dev.whiteBalanceMode = .continuousAutoWhiteBalance
                    case "locked", "manual":
                        guard dev.isWhiteBalanceModeSupported(.locked) else { return false }
                        dev.whiteBalanceMode = .locked
                    default: return false
                    }
                }
                if values["temperature"] != nil || values["tint"] != nil {
                    guard dev.isWhiteBalanceModeSupported(.locked) else { return false }
                    let temperature = Float(values["temperature"].flatMap(Double.init) ?? 5000)
                    let tint = Float(values["tint"].flatMap(Double.init) ?? 0)
                    guard temperature.isFinite, tint.isFinite else { return false }
                    let requested = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: temperature, tint: tint)
                    var gains = dev.deviceWhiteBalanceGains(for: requested)
                    let maxGain = dev.maxWhiteBalanceGain
                    gains.redGain = min(max(gains.redGain, 1), maxGain)
                    gains.greenGain = min(max(gains.greenGain, 1), maxGain)
                    gains.blueGain = min(max(gains.blueGain, 1), maxGain)
                    dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                }

                if let raw = values["torch"] {
                    guard dev.hasTorch else { return false }
                    switch raw.lowercased() {
                    case "on", "1", "true":
                        let level = Float(values["torchLevel"].flatMap(Double.init) ?? 1)
                        guard level.isFinite, dev.isTorchModeSupported(.on) else { return false }
                        try dev.setTorchModeOn(level: min(max(level, 0.01), 1))
                    case "off", "0", "false": dev.torchMode = .off
                    case "toggle":
                        if dev.torchMode == .on { dev.torchMode = .off }
                        else if dev.isTorchModeSupported(.on) { try dev.setTorchModeOn(level: 1) }
                        else { return false }
                    default: return false
                    }
                } else if let rawLevel = values["torchLevel"] {
                    guard let level = Double(rawLevel), level.isFinite, dev.hasTorch else { return false }
                    if level <= 0 { dev.torchMode = .off }
                    else if dev.isTorchModeSupported(.on) { try dev.setTorchModeOn(level: Float(min(level, 1))) }
                    else { return false }
                }

                if let raw = values["stabilization"] {
                    let mode: AVCaptureVideoStabilizationMode
                    switch raw.lowercased() {
                    case "off": mode = .off
                    case "auto": mode = .auto
                    case "standard": mode = .standard
                    case "cinematic": mode = .cinematic
                    default: return false
                    }
                    guard let conn = output?.connection(with: .video), conn.isVideoStabilizationSupported else { return false }
                    conn.preferredVideoStabilizationMode = mode
                }

                if let raw = values["hdr"] {
                    switch raw.lowercased() {
                    case "auto": dev.automaticallyAdjustsVideoHDREnabled = true
                    case "on", "1", "true":
                        guard dev.activeFormat.isVideoHDRSupported else { return false }
                        dev.automaticallyAdjustsVideoHDREnabled = false
                        dev.isVideoHDREnabled = true
                    case "off", "0", "false":
                        dev.automaticallyAdjustsVideoHDREnabled = false
                        if dev.activeFormat.isVideoHDRSupported { dev.isVideoHDREnabled = false }
                    default: return false
                    }
                }

                if let raw = values["lowLight"] {
                    guard dev.isLowLightBoostSupported else { return false }
                    switch raw.lowercased() {
                    case "on", "1", "true": dev.automaticallyEnablesLowLightBoostWhenAvailable = true
                    case "off", "0", "false": dev.automaticallyEnablesLowLightBoostWhenAvailable = false
                    default: return false
                    }
                }

                logEvent("camera API: \(values)")
                return true
            } catch {
                logEvent("camera API error: \(error.localizedDescription)")
                return false
            }
        }
    }

    func streamCommand(_ raw: String) -> Bool {
        let action = raw.lowercased()
        guard ["start", "stop", "restart"].contains(action) else { return false }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            switch action {
            case "start": if !self.isRunning() { self.startInternal() }
            case "stop": self.stopInternal()
            case "restart": self.stopInternal(); self.startInternal()
            default: break
            }
        }
        return true
    }

    func requestKeyFrame() -> Bool {
        guard let enc = currentEncoder() else { return false }
        enc.requestKeyFrame()
        return true
    }

    private func apiStatus() -> [String: Any] {
        metricsLock.lock()
        let metrics = lastMetrics
        let runtime = runtimeBitrateMbps
        let effective = effectiveBitrateMbps
        let wd = watchdogInfo
        metricsLock.unlock()
        let enc = currentEncoder()
        let clients = currentServer()?.clientInfos() ?? []
        let stabilization = sessionQueue.sync { () -> String in
            guard let mode = output?.connection(with: .video)?.preferredVideoStabilizationMode else { return "unavailable" }
            switch mode {
            case .off: return "off"
            case .standard: return "standard"
            case .cinematic: return "cinematic"
            case .auto: return "auto"
            case .cinematicExtended: return "cinematicExtended"
            case .previewOptimized: return "previewOptimized"
            case .cinematicExtendedEnhanced: return "cinematicExtendedEnhanced"
            case .lowLatency: return "lowLatency"
            @unknown default: return "unknown"
            }
        }
        let cameraStatus = sessionQueue.sync { () -> [String: Any] in
            guard let dev = device else { return ["available": false] }
            let exposureMs = CMTimeGetSeconds(dev.exposureDuration) * 1000
            let gains = dev.deviceWhiteBalanceGains
            let faceDrivenAE: Bool
            if #available(iOS 15.4, *) { faceDrivenAE = dev.isFaceDrivenAutoExposureEnabled } else { faceDrivenAE = false }
            return [
                "available": true,
                "zoom": Double(dev.videoZoomFactor),
                "zoomMin": Double(dev.minAvailableVideoZoomFactor),
                "zoomMax": Double(dev.maxAvailableVideoZoomFactor),
                "focusMode": String(describing: dev.focusMode),
                "focusLens": Double(dev.lensPosition),
                "exposureMode": String(describing: dev.exposureMode),
                "faceDrivenAutoExposure": faceDrivenAE,
                "exposureBias": Double(dev.exposureTargetBias),
                "exposureBiasMin": Double(dev.minExposureTargetBias),
                "exposureBiasMax": Double(dev.maxExposureTargetBias),
                "iso": Double(dev.iso),
                "exposureDurationMs": exposureMs.isFinite ? exposureMs : 0,
                "whiteBalanceMode": String(describing: dev.whiteBalanceMode),
                "whiteBalanceGains": ["red": Double(gains.redGain), "green": Double(gains.greenGain), "blue": Double(gains.blueGain)],
                "torchAvailable": dev.hasTorch,
                "torchOn": dev.torchMode == .on,
                "hdrSupported": dev.activeFormat.isVideoHDRSupported,
                "hdrEnabled": dev.isVideoHDREnabled,
                "hdrAuto": dev.automaticallyAdjustsVideoHDREnabled,
                "lowLightSupported": dev.isLowLightBoostSupported,
                "lowLightAuto": dev.automaticallyEnablesLowLightBoostWhenAvailable,
                "stabilization": stabilization,
            ]
        }
        let activeMode = currentMode()
        let rate: [String: Any] = [
            "fixedMbps": activeMode.mbps,
            "runtimeMbps": runtime,
            "effectiveMbps": effective,
            "adaptive": true,
        ]
        let micObj = currentMic()
        let audioInfo: [String: Any] = [
            "enabled": isMicWanted(),
            "running": micObj?.isRunning ?? false,
            "chunksSent": micObj?.chunksSent ?? 0,
            "packetsSent": micObj?.packetsSent ?? 0,
            "bytesSent": micObj?.bytesSent ?? 0,
            "level": Double(micObj?.currentLevel ?? 0),
            "sampleRate": 48000,
            "channels": 1,
            "format": "pcm_s16le",
        ]
        let modesList: [[String: Any]] = VIDEO_MODES.values.sorted {
            $0.width != $1.width ? $0.width < $1.width : $0.fps < $1.fps
        }.map { m in
            ["key": m.key, "width": m.width, "height": m.height, "fps": m.fps, "mbps": m.mbps]
        }
        let eh = enc?.health() ?? [:]
        return [
            "ok": true,
            "app": "IOSCAM",
            "version": "v2.1",
            "uptime": Int(Date().timeIntervalSince(startedAt)),
            "streaming": isRunning() && (currentServer()?.shouldEncode() ?? false),
            "captureRunning": isRunning(),
            "transmissionPaused": !(currentServer()?.shouldEncode() ?? false),
            "stabilization": stabilization,
            "camera": cameraStatus,
            "dimmed": screenDimmed,
            "mode": ["key": activeMode.key, "width": activeMode.width, "height": activeMode.height, "targetFps": activeMode.fps],
            "modes": modesList,
            "bitrate": rate,
            "audio": audioInfo,
            "metrics": metrics,
            "watchdog": wd,
            "clients": clients,
            "encoder": [
                "hardware": enc?.hardwareAccelerated ?? false,
                "rateControlMode": currentRateControlMode(),
                "codec": "HEVC",
                "profile": "Main",
                "pixelFormat": "420v",
            "lowLatencyRateControl": currentRateControlMode().hasPrefix("ll_"),
                "maxInFlightFrames": 1,
                "errors": eh["errors"] ?? 0,
                "consecutiveErrors": eh["consecutiveErrors"] ?? 0,
                "drops": eh["drops"] ?? 0,
                "lastError": eh["lastError"] ?? 0,
                "keyFrames": eh["keyFrames"] ?? 0,
                "restarts": wd["encoderRestarts"] ?? 0,
            ] as [String: Any],
            "screen": ["dimmed": screenDimmed, "autoDimSeconds": autoDimSeconds] as [String: Any],
            "hardware": hardwareLines,
            "logs": logsSnapshot(),
            "endpoints": [
                "GET /status", "GET /health", "GET /logs", "GET /snapshot (ostatnia klatka JPEG)", "GET /diag (test diagnostyczny)",
                "GET /ratecontrol?mode=ll_abr_limit|ll_abr|ll_cbr|std_abr_limit|std_abr|std_cbr (tryb kontroli bitrate VT; restart strumienia)",
                "GET /torch?on=1|0|toggle", "GET /bitrate?mbps=X",
                "GET /stab?mode=off|auto|standard|cinematic",
                "GET /camera (state) or /camera?zoom=X&focus=continuous|auto|locked&focusLens=0..1&exposure=continuous|auto|locked&exposureBias=X&wb=auto|locked&temperature=K&tint=X&torch=on|off&torchLevel=0..1&stabilization=MODE&hdr=on|off|auto&lowLight=on|off",
                "GET /camera?resolution=720p30|720p60|1080p30|1080p60|4k30|4k60 (restartuje strumien; domyslny 1080p30 = 1920x1080@30 300 Mb/s, 720p30 = 1280x720@30 300 Mb/s, 720p60 = 1280x720@60 150 Mb/s, 1080p60 = 1920x1080@60 10 Mb/s, 4k = 4k60 3840x2160@60 5 Mb/s, 4k30 = 3840x2160@30 60 Mb/s)",
                "GET /camera?reset=1", "GET /keyframe", "GET /stream?action=start|stop|restart",
            "Mikrofon i API można włączać i wyłączać w ustawieniach aplikacji",
                "TCP 4699: wideo HEVC 0x08/format 0x0A dla IriunCamPC (handshake v2 0x0E) i oryginalnego Iriun Webcam (legacy); TCP 4701: handshake 0x0E -> audio 0x0C (fallback 4699 tylko v2)",
            ],
        ]
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            UIApplication.shared.isIdleTimerDisabled = false
            self?.cancelAutoDim()
            self?.restoreBrightness()
            self?.api?.stop()
            self?.api = nil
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
        let info = hardwareInfo(dev)
        DispatchQueue.main.async { [weak self] in self?.hardwareLines = info }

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

    // Keep the selected bitrate as the ceiling. Adapt only after sustained
    // transport pressure, and recover gradually once the queue clears.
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
                next = max(min(10, target), old * 0.75)
                congestedTicks = 0
            }
        } else {
            congestedTicks = 0
            stableTicks += 1
            if stableTicks >= 10 {
                next = min(target, old * 1.08 + 1)
                stableTicks = 0
            }
        }
        if abs(next - old) >= 1 { effectiveBitrateMbps = next }
        metricsLock.unlock()
        if abs(next - old) >= 1 {
            enc.setBitrate(Int((next * 1_000_000).rounded()))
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

    private func deviceModelIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            let ptr = raw.bindMemory(to: CChar.self)
            guard let base = ptr.baseAddress else { return "?" }
            return String(cString: base)
        }
    }

    private func hardwareInfo(_ dev: AVCaptureDevice) -> [String] {
        var lines: [String] = []
        let proc = ProcessInfo.processInfo
        lines.append("Model: \(deviceModelIdentifier()) • iOS \(UIDevice.current.systemVersion)")
        lines.append("CPU: \(proc.activeProcessorCount) wątków • RAM: \(proc.physicalMemory / (1024 * 1024)) MB")

        // Co sprzętowo potrafi kamera (formaty, HDR, stabilizacja, AF/AE/AWB).
        var maxFps: [String: Double] = [:]
        var hdrSupported = false
        for f in dev.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            if f.isVideoHDRSupported { hdrSupported = true }
            let key = "\(d.width)×\(d.height)"
            let top = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            if top > (maxFps[key] ?? 0) { maxFps[key] = top }
        }
        let wanted = ["3840×2160", "1920×1080", "1280×720"]
        let fmtList = wanted.compactMap { key -> String? in
            guard let fps = maxFps[key], fps > 0 else { return nil }
            let name = key == "3840×2160" ? "4K" : (key == "1920×1080" ? "1080p" : "720p")
            return "\(name)@\(Int(fps.rounded()))"
        }
        if !fmtList.isEmpty { lines.append("Formaty: \(fmtList.joined(separator: " • "))") }
        lines.append("HDR: \(hdrSupported ? "tak" : "nie") (auto=\(dev.automaticallyAdjustsVideoHDREnabled ? "on" : "off"), teraz=\(dev.isVideoHDREnabled ? "ON" : "off")) • LowLight: \(dev.isLowLightBoostSupported ? "tak" : "nie")")
        lines.append("AF: ciągły • AE: ciągły • AWB: ciągły • Latarka: \(dev.hasTorch ? "tak" : "nie") • Zoom: 1–\(Int(dev.maxAvailableVideoZoomFactor))×")
        lines.append("HEVC: sprzętowy VideoToolbox (low-latency) • 420v 8-bit")
        return lines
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
        snapshotLock.lock(); latestPixelBuffer = pb; snapshotLock.unlock()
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

    /// Podglad ostatniej klatki z kamery jako JPEG (GET /snapshot) – do kontroli obrazu.
    func snapshotJPEG(maxDimension: Int = 1920, quality: CGFloat = 0.85) -> Data? {
        snapshotLock.lock(); let pb = latestPixelBuffer; snapshotLock.unlock()
        guard let pb else { return nil }
        let ci = CIImage(cvPixelBuffer: pb)
        let ext = ci.extent
        let maxDim = max(ext.width, ext.height)
        guard maxDim > 0 else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / maxDim)
        let scaled = scale < 1.0 ? ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ci
        guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: quality)
    }

    // MARK: - Test diagnostyczny (UI + GET /diag)

    /// Pelna diagnostyka: uprawnienia, format kamery (binned/FOV/range), presja systemowa,
    /// enkoder, FPS, mikrofon, klienci, lista formatow 720p/1080p/4K. Zwraca slownik JSON-ready.
    func diagnostics() -> [String: Any] {
        let mode = currentMode()
        let enc = currentEncoder()
        let eh = enc?.health() ?? [:]
        var issues: [String] = []
        var checks: [String: Bool] = [:]

        let camAuth: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: camAuth = "authorized"
        case .notDetermined: camAuth = "notDetermined"
        case .denied: camAuth = "denied"
        case .restricted: camAuth = "restricted"
        @unknown default: camAuth = "unknown"
        }
        checks["cameraPermission"] = camAuth == "authorized"
        if camAuth != "authorized" { issues.append("Brak uprawnienia kamery (\(camAuth))") }

        let micAuth: String
        switch AVAudioApplication.shared.recordPermission {
        case .granted: micAuth = "granted"
        case .denied: micAuth = "denied"
        case .undetermined: micAuth = "undetermined"
        @unknown default: micAuth = "unknown"
        }
        checks["micPermission"] = micAuth == "granted"
        if isMicWanted() && micAuth != "granted" { issues.append("Brak uprawnienia mikrofonu (\(micAuth))") }

        let streaming = isRunning()
        checks["streaming"] = streaming
        if !streaming { issues.append("Strumien nie jest uruchomiony") }

        metricsLock.lock()
        let m = lastMetrics
        metricsLock.unlock()
        let fpsEnc = (m["fpsEncoded"] as? Double) ?? 0
        let encodingExpected = currentServer()?.shouldEncode() ?? false
        let fpsOk = streaming && (!encodingExpected || fpsEnc >= Double(mode.fps) * 0.9)
        checks["fpsTarget"] = fpsOk
        if streaming && !fpsOk { issues.append(String(format: "FPS %.1f ponizej celu %d", fpsEnc, mode.fps)) }

        var hw = true
        if #available(iOS 17.4, *) { hw = enc?.hardwareAccelerated ?? false }
        checks["encoderHardware"] = hw
        if !hw { issues.append("Enkoder HEVC nie jest sprzetowy") }
        let encErrors = (eh["errors"] as? Int) ?? 0
        let encDrops = (eh["drops"] as? Int) ?? 0
        checks["encoderNoErrors"] = encErrors == 0
        if encErrors > 0 { issues.append("Bledy enkodera: \(encErrors)") }
        checks["encoderNoDrops"] = encDrops == 0
        if encDrops > 0 { issues.append("Enkoder zgubil klatki: \(encDrops)") }

        var camInfo: [String: Any] = ["available": false]
        let formatsList: [[String: Any]] = sessionQueue.sync {
            guard let dev = device else { return [] }
            let fmt = dev.activeFormat
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            let ranges: [[String: Any]] = fmt.videoSupportedFrameRateRanges.map {
                ["min": $0.minFrameRate, "max": $0.maxFrameRate]
            }
            let ps = dev.systemPressureState
            let level: String
            switch ps.level {
            case .nominal: level = "nominal"
            case .fair: level = "fair"
            case .serious: level = "serious"
            case .critical: level = "critical"
            case .shutdown: level = "shutdown"
            default: level = "unknown"
            }
            var factors: [String] = []
            if ps.factors.contains(.systemTemperature) { factors.append("systemTemperature") }
            if ps.factors.contains(.peakPower) { factors.append("peakPower") }
            if ps.factors.contains(.depthModuleTemperature) { factors.append("depthModuleTemperature") }
            let thermal: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermal = "nominal"
            case .fair: thermal = "fair"
            case .serious: thermal = "serious"
            case .critical: thermal = "critical"
            @unknown default: thermal = "unknown"
            }
            camInfo = [
                "available": true,
                "model": deviceModelIdentifier(),
                "ios": UIDevice.current.systemVersion,
                "activeWidth": Int(d.width),
                "activeHeight": Int(d.height),
                "activeBinned": fmt.isVideoBinned,
                "activeHDRSupported": fmt.isVideoHDRSupported,
                "activeFOV": Double(fmt.videoFieldOfView),
                "activeFrameRateRanges": ranges,
                "maxZoom": Double(dev.maxAvailableVideoZoomFactor),
                "systemPressureLevel": level,
                "systemPressureFactors": factors,
                "thermalState": thermal,
            ]
            var list: [[String: Any]] = []
            for f in dev.formats {
                let fd = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let w = Int(fd.width), h = Int(fd.height)
                guard (w == 1280 && h == 720) || (w == 1920 && h == 1080) || (w == 3840 && h == 2160) else { continue }
                let r = f.videoSupportedFrameRateRanges
                list.append([
                    "width": w, "height": h,
                    "minFps": r.map { $0.minFrameRate }.min() ?? 0,
                    "maxFps": r.map { $0.maxFrameRate }.max() ?? 0,
                    "binned": f.isVideoBinned,
                    "hdr": f.isVideoHDRSupported,
                    "fov": Double(f.videoFieldOfView),
                ])
            }
            return list
        }

        if let aw = camInfo["activeWidth"] as? Int, let ah = camInfo["activeHeight"] as? Int {
            let fmtOk = aw == mode.width && ah == mode.height
            checks["cameraFormatMatchesMode"] = fmtOk
            if !fmtOk { issues.append("Aktywny format \(aw)x\(ah) != tryb \(mode.width)x\(mode.height)") }
            let ranges = (camInfo["activeFrameRateRanges"] as? [[String: Any]]) ?? []
            let supportsFps = ranges.contains { r in
                let mn = (r["min"] as? Double) ?? 0
                let mx = (r["max"] as? Double) ?? 0
                return mn <= Double(mode.fps) && mx >= Double(mode.fps)
            }
            checks["cameraFormatSupportsFps"] = supportsFps
            if !supportsFps { issues.append("Format kamery nie wspiera \(mode.fps) fps") }
        } else {
            checks["cameraFormatMatchesMode"] = false
            issues.append("Kamera niedostepna")
        }
        if let binned = camInfo["activeBinned"] as? Bool {
            checks["formatNonBinned"] = !binned
            if binned { issues.append("Aktywny format jest binned (obnizona jakosc)") }
        }
        let pressure = (camInfo["systemPressureLevel"] as? String) ?? "unknown"
        let pressureOk = pressure == "nominal" || pressure == "fair"
        checks["systemPressureOk"] = pressureOk
        if !pressureOk { issues.append("Presja systemowa kamery: \(pressure) (termika)") }

        let micOk = isMicWanted() && (currentMic()?.isRunning ?? false)
        checks["microphoneRunning"] = micOk
        if isMicWanted() && !micOk { issues.append("Mikrofon nie dziala") }

        let clients = currentServer()?.clientInfos() ?? []
        let videoClients = clients.filter { ($0["video"] as? Bool) == true }.count
        checks["clientConnected"] = videoClients > 0
        if videoClients == 0 { issues.append("Brak klienta wideo (Iriun)") }

        return [
            "ok": issues.isEmpty,
            "time": ISO8601DateFormatter().string(from: Date()),
            "mode": ["key": mode.key, "width": mode.width, "height": mode.height, "fps": mode.fps, "mbps": effectiveBitrateMbps(for: mode)],
            "checks": checks,
            "issues": issues,
            "camera": camInfo,
            "formats": formatsList,
            "encoder": [
                "hardware": hw,
                "errors": encErrors,
                "drops": encDrops,
                "encodeMs": eh["encodeMsAvg"] ?? 0,
                "encodeMsMax": eh["encodeMsMax"] ?? 0,
                "submitMs": eh["submitMsAvg"] ?? 0,
            ] as [String: Any],
            "metrics": m,
            "clients": clients,
        ]
    }

    /// Uruchamia test diagnostyczny z UI i wypelnia `diagLines` (ekran Ustawien).
    func runDiagnostics() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let d = self.diagnostics()
            let checks = (d["checks"] as? [String: Bool]) ?? [:]
            let issues = (d["issues"] as? [String]) ?? []
            var lines: [String] = []
            lines.append(issues.isEmpty ? "Wynik: OK — brak problemow" : "Wynik: UWAGI (\(issues.count))")
            let labels: [(String, String)] = [
                ("cameraPermission", "Uprawnienie kamery"),
                ("micPermission", "Uprawnienie mikrofonu"),
                ("streaming", "Strumien uruchomiony"),
                ("cameraFormatMatchesMode", "Format kamery zgodny z trybem"),
                ("cameraFormatSupportsFps", "Format wspiera FPS trybu"),
                ("formatNonBinned", "Format pelny (non-binned)"),
                ("fpsTarget", "FPS zgodny z celem"),
                ("encoderHardware", "Enkoder HEVC sprzetowy"),
                ("encoderNoErrors", "Brak bledow enkodera"),
                ("encoderNoDrops", "Brak zgubionych klatek"),
                ("microphoneRunning", "Mikrofon dziala"),
                ("clientConnected", "Klient wideo polaczony"),
                ("systemPressureOk", "Termika / presja systemowa OK"),
            ]
            for (k, label) in labels {
                if let v = checks[k] { lines.append("\(v ? "✓" : "✗") \(label)") }
            }
            if let ci = d["camera"] as? [String: Any] {
                let w = ci["activeWidth"] as? Int ?? 0
                let h = ci["activeHeight"] as? Int ?? 0
                let b = (ci["activeBinned"] as? Bool ?? false) ? "binned" : "non-binned"
                let p = ci["systemPressureLevel"] as? String ?? "?"
                let fov = ci["activeFOV"] as? Double ?? 0
                lines.append("Kamera: \(w)x\(h) • \(b) • FOV \(String(format: "%.1f", fov))° • presja: \(p)")
            }
            if let e = d["encoder"] as? [String: Any] {
                let ms = e["encodeMs"] as? Double ?? 0
                let mx = e["encodeMsMax"] as? Double ?? 0
                let er = e["errors"] as? Int ?? 0
                let dr = e["drops"] as? Int ?? 0
                lines.append(String(format: "Enkoder: %.1f ms (max %.1f) • bledy %d • dropy %d", ms, mx, er, dr))
            }
            if let mm = d["metrics"] as? [String: Any] {
                let fps = mm["fpsEncoded"] as? Double ?? 0
                let mbps = mm["mbps"] as? Double ?? 0
                let lat = mm["latencyMs"] as? Double ?? 0
                lines.append(String(format: "Strumien: %.1f fps • %.1f Mb/s • latencja %.1f ms", fps, mbps, lat))
            }
            for i in issues { lines.append("⚠︎ \(i)") }
            DispatchQueue.main.async { self.diagLines = lines }
        }
    }
}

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
    var chunksSent: Int { lock.lock(); defer { lock.unlock() }; return chunks }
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

// MARK: - Serwer Iriun (TCP 4699 + Bonjour)

final class IriunServer {
    private let width: Int32
    private let height: Int32
    private let fps: Float
    private let onKeyFrame: () -> Void
    private let onWrite: (Double, Int, Double) -> Void
    private let onWriteFailure: () -> Void
    private let onEvent: (String) -> Void
    private let queue = DispatchQueue(label: "iriun.v2.server", qos: .userInteractive)
    private let name = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var listener: NWListener?
    private var audioListener: NWListener?
    private var clients: [Client] = []
    private var audioClients: [AudioClient] = []
    private var running = false
    private let byteLock = UnfairLock()
    private var sentBytesTotal: UInt64 = 0
    private var audioChunksTotal: UInt64 = 0
    private var audioBytesTotal: UInt64 = 0
    // Keep at most one frame waiting for the server queue. If network work
    // falls behind, replace it with the newest frame instead of building delay.
    private let pendingFrameLock = UnfairLock()
    private var pendingFrame: Frame?
    private var pendingDiscontinuity = false
    private var frameDeliveryScheduled = false
    private let gateLock = UnfairLock()
    private var videoAllowed = false
    // Access only on the server queue.
    private var activeClients: [Client] = []
    private var audioRecipients: [AudioClient] = []
    private var audioFallback: [Client] = []
    private var lastKeyRequest: UInt64 = 0
    private var keyRequestScheduled = false

    func shouldEncode() -> Bool {
        gateLock.lock(); defer { gateLock.unlock() }; return videoAllowed
    }

    // Connection state is confined to the server queue.
    private func updateClients() {
        let active = clients.filter { $0.isVideoActive }
        let allowed = running && !active.isEmpty
        let newClients = active.filter { client in !activeClients.contains { $0 === client } }
        activeClients = active
        updateAudioRoutes()
        gateLock.lock()
        videoAllowed = allowed
        gateLock.unlock()
        if allowed && !newClients.isEmpty {
            newClients.forEach { $0.requireKeyFrame() }
            requestKeyFrameSoon()
        }
    }

    private func updateAudioRoutes() {
        let hosts = Set(activeClients.compactMap { $0.peerHost })
        audioRecipients = audioClients.filter { client in
            guard client.isV2, let host = client.peerHost else { return false }
            return hosts.contains(host)
        }
        let dedicatedHosts = Set(audioRecipients.compactMap { $0.peerHost })
        audioFallback = activeClients.filter { client in
            guard let host = client.peerHost else { return true }
            return !dedicatedHosts.contains(host)
        }
    }

    // Coalesce requests so a slow receiver cannot continuously force keyframes.
    fileprivate func requestKeyFrameSoon() {
        let now = DispatchTime.now().uptimeNanoseconds
        let interval: UInt64 = 1_000_000_000
        if lastKeyRequest == 0 || now &- lastKeyRequest >= interval {
            lastKeyRequest = now
            onKeyFrame()
        } else if !keyRequestScheduled {
            keyRequestScheduled = true
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(interval - (now &- lastKeyRequest)))) { [weak self] in
                guard let self else { return }
                self.keyRequestScheduled = false
                guard self.running, !self.activeClients.isEmpty else { return }
                self.lastKeyRequest = DispatchTime.now().uptimeNanoseconds
                self.onKeyFrame()
            }
        }
    }

    init(
        width: Int, height: Int, fps: Int,
        onKeyFrame: @escaping () -> Void,
        onWrite: @escaping (Double, Int, Double) -> Void,
        onWriteFailure: @escaping () -> Void,
        onEvent: @escaping (String) -> Void
    ) {
        self.width = Int32(width)
        self.height = Int32(height)
        self.fps = Float(fps)
        self.onKeyFrame = onKeyFrame
        self.onWrite = onWrite
        self.onWriteFailure = onWriteFailure
        self.onEvent = onEvent
    }

    fileprivate func noteWrite(duration: Double, bytes: Int, latencyMs: Double) {
        byteLock.lock(); sentBytesTotal &+= UInt64(bytes); byteLock.unlock()
        onWrite(duration, bytes, latencyMs)
    }

    func sentBytes() -> UInt64 {
        byteLock.lock(); defer { byteLock.unlock() }; return sentBytesTotal
    }

    func clientInfos() -> [[String: Any]] {
        queue.sync { clients.map { $0.info() } + audioClients.map { $0.info() } }
    }

    // Sample on the stats timer, off the network queue. A single slow
    // receiver should not lower quality for healthy receivers.
    func sampleNetworkPressure() -> Bool? {
        queue.sync {
            guard !activeClients.isEmpty else { return nil }
            let congested = activeClients.reduce(0) { $0 + ($1.samplePressure() ? 1 : 0) }
            return congested * 2 > activeClients.count
        }
    }

    fileprivate func noteWriteFailure() {
        onWriteFailure()
    }

    func start() -> Bool {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: PORT), let l = try? NWListener(using: params, on: port) else { return false }
        l.service = NWListener.Service(name: name, type: SERVICE, txtRecord: txt([("name", "iPhone"), ("version", "1.0")]))
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            self.queue.async {
                guard self.running else { conn.cancel(); return }
                conn.start(queue: self.queue)
                let c = Client(conn: conn, server: self)
                self.clients.append(c)
                self.updateClients()
                c.start()
                self.onEvent("klient polaczony: \(String(describing: conn.endpoint))")
            }
        }
        listener = l
        running = true
        l.start(queue: queue)

        // Osobny kanal audio (TCP 4701): pakiety 0x0C nie stoja w kolejce za duzymi klatkami 4K,
        // wiec dzwiek nie ma przerw przy 4K30. Gdy nikt nie slucha 4701, audio leci po 4699.
        let atcp = NWProtocolTCP.Options()
        atcp.noDelay = true
        atcp.enableKeepalive = true
        let aparams = NWParameters(tls: nil, tcp: atcp)
        aparams.allowLocalEndpointReuse = true
        if let aport = NWEndpoint.Port(rawValue: PORT_AUDIO),
           let al = try? NWListener(using: aparams, on: aport) {
            al.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                self.queue.async {
                    guard self.running else { conn.cancel(); return }
                    conn.start(queue: self.queue)
                    let c = AudioClient(conn: conn, server: self)
                    self.audioClients.append(c)
                    c.start()
                    self.onEvent("klient audio \(PORT_AUDIO): \(String(describing: conn.endpoint))")
                }
            }
            audioListener = al
            al.start(queue: queue)
        } else {
            onEvent("audio \(PORT_AUDIO): port niedostepny (audio pojedzie po \(PORT))")
        }
        return true
    }

    func stop() {
        queue.sync {
            running = false
            updateClients()
            let old = clients
            clients.removeAll()
            old.forEach { $0.stop() }
            let oldAudio = audioClients
            audioClients.removeAll()
            oldAudio.forEach { $0.stop() }
            listener?.cancel()
            listener = nil
            audioListener?.cancel()
            audioListener = nil
        }
    }

    func send(_ frame: Frame) {
        pendingFrameLock.lock()
        if pendingFrame != nil { pendingDiscontinuity = true }
        pendingFrame = frame
        guard !frameDeliveryScheduled else {
            pendingFrameLock.unlock()
            return
        }
        frameDeliveryScheduled = true
        pendingFrameLock.unlock()

        queue.async { [weak self] in
            self?.deliverLatestFrames()
        }
    }

    /// Wysyla fragment mono PCM s16le 48 kHz (pakiet typu 0x0C). Priorytet: dedykowany kanal 4701;
    /// gdy nikt nie jest podlaczony na 4701, awaryjnie tym samym TCP co wideo (4699).
    func sendAudio(pcm: Data, pts: Float) {
        guard !pcm.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, self.running, self.shouldEncode() else { return }
            self.audioChunksTotal &+= 1
            self.audioBytesTotal &+= UInt64(pcm.count)
            for client in self.audioRecipients { client.sendAudio(pcm: pcm, pts: pts) }
            for client in self.audioFallback { client.sendAudio(pcm: pcm, pts: pts) }
        }
    }

    func audioSent() -> (chunks: UInt64, bytes: UInt64) {
        queue.sync { (audioChunksTotal, audioBytesTotal) }
    }

    private func deliverLatestFrames() {
        pendingFrameLock.lock()
        let frame = pendingFrame
        let discontinuity = pendingDiscontinuity
        pendingFrame = nil
        pendingDiscontinuity = false
        frameDeliveryScheduled = false
        pendingFrameLock.unlock()
        guard let frame, shouldEncode() else { return }
        if discontinuity && !frame.key {
            for client in activeClients { client.requireKeyFrame() }
            requestKeyFrameSoon()
        }
        for client in activeClients { client.send(frame) }
    }

    fileprivate func closed(_ c: Client) {
        onEvent("klient rozlaczony: \(c.peerInfo())")
        clients.removeAll { $0 === c }
        updateClients()
    }

    fileprivate func audioClosed(_ c: AudioClient) {
        onEvent("klient audio rozlaczony: \(c.peerInfo())")
        audioClients.removeAll { $0 === c }
        updateAudioRoutes()
    }

    fileprivate func formatPacket() -> Data {
        var p = Data([24, 0, 0, 0x0A])
        put32(&p, 0x0001_0000); put32(&p, 1)
        put32(&p, UInt32(bitPattern: width)); put32(&p, UInt32(bitPattern: height))
        put32(&p, fps.bitPattern)
        return p
    }

    private func txt(_ pairs: [(String, String)]) -> Data {
        var d = Data()
        for (k, v) in pairs {
            let s = Array("\(k)=\(v)".utf8)
            d.append(UInt8(s.count)); d.append(contentsOf: s)
        }
        return d
    }

    fileprivate func put32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }

    fileprivate static func host(of connection: NWConnection) -> String? {
        if case let .hostPort(host, _) = connection.endpoint { return String(describing: host) }
        return nil
    }

    fileprivate final class Client {
        private let conn: NWConnection
        private unowned let server: IriunServer
        private let queue: DispatchQueue
        private let peer: String
        private var stopped = false
        private var formatSent = false
        private var v2 = false
        private var video = false
        private var waitKey = true
        private var base: Int64 = -1
        private var buf = Data()
        private var framesSent = 0
        private var inFlightFrames = 0
        private let maxInFlightFrames = 6
        private var skippedFrames = 0
        private var sampledSkips: Int?
        private var audioInFlight = 0
        private var audioPacketsSent = 0
        private let maxAudioInFlight = 4

        init(conn: NWConnection, server: IriunServer) {
            self.conn = conn
            self.server = server
            self.queue = server.queue
            self.peer = String(describing: conn.endpoint)
        }

        func info() -> [String: Any] {
            ["peer": peer, "v2": v2, "video": video, "sentFrames": framesSent, "inFlight": inFlightFrames,
             "waitingForKeyframe": waitKey, "skippedFrames": skippedFrames, "maxInFlight": maxInFlightFrames,
             "audioJoined": video, "audioPackets": audioPacketsSent, "audioInFlight": audioInFlight]
        }

        var peerHost: String? { IriunServer.host(of: conn) }
        var isVideoActive: Bool { video && !stopped }
        func requireKeyFrame() { waitKey = true }
        func samplePressure() -> Bool {
            defer { sampledSkips = skippedFrames }
            guard let previous = sampledSkips else { return false }
            return skippedFrames - previous > 1 || inFlightFrames >= 4
        }
        func peerInfo() -> String { peer }

        func start() {
            rawSend(Data([4, 0, 0, 0x03]))
            queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in self?.formatIfNeeded() }
            // Obslugujemy oba typy klientow:
            //  - IriunCamPC (v2): wysyla handshake 0x0E, dostaje tez audio 0x0C,
            //  - oryginalny Iriun Webcam (legacy): bez 0x0E, dostaje wideo 0x08 i format 0x0A.
            receive()
        }

        func stop() {
            if stopped { return }
            stopped = true
            conn.cancel()
            buf.removeAll()
            server.closed(self)
        }

        private func rawSend(_ d: Data, measure: Bool = false, capturedNs: UInt64 = 0, audio: Bool = false, measureBytes: Int? = nil) {
            if stopped { return }
            let start = DispatchTime.now().uptimeNanoseconds
            conn.send(content: d, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let duration = Double(nowNs &- start) / 1_000_000_000.0
                let latencyMs = capturedNs > 0 ? Double(nowNs &- capturedNs) / 1_000_000.0 : duration * 1000.0
                // NWConnection callbacks run on the server queue.
                if measure {
                    self.inFlightFrames = max(0, self.inFlightFrames - 1)
                    if self.waitKey && self.inFlightFrames == 0 && !self.stopped {
                        self.server.requestKeyFrameSoon()
                    }
                }
                if audio { self.audioInFlight = max(0, self.audioInFlight - 1) }
                if err != nil {
                    if measure { self.server.noteWriteFailure() }
                    self.stop()
                    return
                }
                if measure { self.server.noteWrite(duration: duration, bytes: measureBytes ?? d.count, latencyMs: latencyMs) }
            })
        }

        func sendAudio(pcm: Data, pts: Float) {
            // 0x0C to nasze rozszerzenie – wysylamy je tylko do klientow v2 (IriunCamPC).
            if stopped || !video || !v2 { return }
            // Twardy limit kolejki audio: przy zapchaniu sieci pomijamy najnowszy fragment,
            // zeby glos nie narastal w opoznieniu.
            if audioInFlight >= maxAudioInFlight { return }
            let total = 8 + pcm.count
            var p = Data(capacity: total)
            p.append(UInt8(total & 0xff)); p.append(UInt8((total >> 8) & 0xff)); p.append(UInt8((total >> 16) & 0xff))
            p.append(0x0C)
            server.put32(&p, pts.bitPattern)
            p.append(pcm)
            audioInFlight += 1
            audioPacketsSent += 1
            rawSend(p, audio: true)
        }

        private func formatIfNeeded() {
            if formatSent || stopped { return }
            formatSent = true
            rawSend(server.formatPacket())
        }

        func send(_ f: Frame) {
            if stopped || !video { return }
            if waitKey {
                if !f.key { skippedFrames += 1; return }
                waitKey = false
            }
            // Twardy limit kolejki: nie pozwalamy rosnać opoznieniu (bufor bloat).
            // Wolny klient czeka na kolejną okresową klatkę kluczową.
            if inFlightFrames >= maxInFlightFrames {
                waitKey = true
                skippedFrames += 1
                return
            }
            if base < 0 { base = f.ptsUs }
            let cfg: Data? = f.key ? f.config : nil
            let cfgCount = cfg?.count ?? 0
            let total = 8 + cfgCount + f.data.count
            guard total <= 0xFF_FFFF else {
                waitKey = true
                return
            }
            // TCP jest strumieniem. Wysyłamy nagłówek i dane razem w batch,
            // bez kopiowania całej klatki do drugiego bufora.
            var p = Data(capacity: 8 + cfgCount)
            p.append(UInt8(total & 0xff)); p.append(UInt8((total >> 8) & 0xff)); p.append(UInt8((total >> 16) & 0xff))
            p.append(0x08)
            let sec = Float(max(0, Double(f.ptsUs - base) / 1_000_000))
            server.put32(&p, sec.bitPattern)
            if let cfg, cfgCount > 0 { p.append(cfg) }
            framesSent += 1
            inFlightFrames += 1
            conn.batch {
                conn.send(content: p, completion: .contentProcessed { [weak self] err in
                    if err != nil { self?.queue.async { [weak self] in self?.stop() } }
                })
                rawSend(f.data, measure: true, capturedNs: f.capturedNs, measureBytes: total)
            }
        }

        private func receive() {
            if stopped { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, err in
                guard let self else { return }
                self.queue.async {
                    if self.stopped { return }
                    if let data, !data.isEmpty { self.buf.append(data) }
                    self.parse()
                    if self.stopped { return }
                    if err != nil || done { self.stop(); return }
                    self.receive()
                }
            }
        }

        private func parse() {
            while !stopped {
                guard buf.count >= 4 else { return }
                let b0 = UInt8(buf[buf.startIndex]), b1 = UInt8(buf[buf.startIndex + 1]), b2 = UInt8(buf[buf.startIndex + 2])
                let type = UInt8(buf[buf.startIndex + 3])
                let len = Int(b0) | (Int(b1) << 8) | (Int(b2) << 16)
                if len < 4 || len > 16 * 1024 * 1024 { stop(); return }
                guard buf.count >= len else { return }
                buf.removeFirst(len)
                if type == 0x0E {
                    if !v2 {
                        v2 = true
                        server.onEvent("v2 handshake: \(peer)")
                    }
                } else if type == 0x04 {
                    formatIfNeeded()
                } else if type == 0x0B {
                    video = true
                    if !v2 {
                        server.onEvent("klient legacy (Iriun Webcam): start wideo \(peer)")
                    }
                    server.updateClients()
                }
            }
        }
    }

    /// Klient dedykowanego kanalu audio (TCP 4701): odbiera tylko pakiety 0x0C.
    fileprivate final class AudioClient {
        private let conn: NWConnection
        private unowned let server: IriunServer
        private let queue: DispatchQueue
        private let peer: String
        private var stopped = false
        private var v2 = false
        private var buf = Data()
        private var audioInFlight = 0
        private var audioPacketsSent = 0
        private let maxAudioInFlight = 6

        var isV2: Bool { v2 && !stopped }
        var peerHost: String? { IriunServer.host(of: conn) }

        init(conn: NWConnection, server: IriunServer) {
            self.conn = conn
            self.server = server
            self.queue = server.queue
            self.peer = String(describing: conn.endpoint)
        }

        func peerInfo() -> String { peer }

        func info() -> [String: Any] {
            ["peer": peer, "v2": v2, "video": false, "audioOnly": true, "sentFrames": 0, "inFlight": 0,
             "audioJoined": v2, "audioPackets": audioPacketsSent, "audioInFlight": audioInFlight]
        }

        func start() {
            queue.asyncAfter(deadline: .now() + .milliseconds(2000)) { [weak self] in
                guard let self, !self.v2, !self.stopped else { return }
                self.server.onEvent("brak handshake v2 na porcie audio – zamykam klienta: \(self.peer)")
                self.stop()
            }
            receive()
        }

        func stop() {
            if stopped { return }
            stopped = true
            conn.cancel()
            server.audioClosed(self)
        }

        func sendAudio(pcm: Data, pts: Float) {
            if stopped || !v2 { return }
            if audioInFlight >= maxAudioInFlight { return }
            let total = 8 + pcm.count
            var p = Data(capacity: total)
            p.append(UInt8(total & 0xff)); p.append(UInt8((total >> 8) & 0xff)); p.append(UInt8((total >> 16) & 0xff))
            p.append(0x0C)
            server.put32(&p, pts.bitPattern)
            p.append(pcm)
            audioInFlight += 1
            audioPacketsSent += 1
            conn.send(content: p, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                self.queue.async {
                    self.audioInFlight = max(0, self.audioInFlight - 1)
                    if err != nil { self.stop() }
                }
            })
        }

        private func parse() {
            while !stopped {
                guard buf.count >= 4 else { return }
                let b0 = UInt8(buf[buf.startIndex]), b1 = UInt8(buf[buf.startIndex + 1]), b2 = UInt8(buf[buf.startIndex + 2])
                let type = UInt8(buf[buf.startIndex + 3])
                let len = Int(b0) | (Int(b1) << 8) | (Int(b2) << 16)
                if len < 4 || len > 1024 * 1024 { stop(); return }
                guard buf.count >= len else { return }
                buf.removeFirst(len)
                if type == 0x0E, !v2 {
                    v2 = true
                    server.updateAudioRoutes()
                    server.onEvent("v2 handshake audio: \(peer)")
                }
            }
        }

        private func receive() {
            if stopped { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, err in
                guard let self else { return }
                self.queue.async {
                    if self.stopped { return }
                    if let data, !data.isEmpty {
                        self.buf.append(data)
                        self.parse()
                    }
                    if self.stopped { return }
                    if err != nil || done { self.stop(); return }
                    self.receive()
                }
            }
        }
    }
}

// MARK: - Testowe API HTTP (port 4700): GET /health, GET /status

final class StatusAPI {
    private let port: UInt16
    private let snapshot: () -> [String: Any]
    private let onTorch: (String) -> Bool
    private let onBitrate: (Double) -> Bool
    private let onStab: (String) -> Bool
    private let onCamera: ([String: String]) -> Bool
    private let onKeyFrame: () -> Bool
    private let onStream: (String) -> Bool
    private let onSnapshot: () -> Data?
    private let onDiag: () -> [String: Any]
    private let onRateControl: (String) -> Bool
    private let queue = DispatchQueue(label: "iriun.v2.api", qos: .utility)
    private var listener: NWListener?

    init(
        port: UInt16,
        snapshot: @escaping () -> [String: Any],
        onTorch: @escaping (String) -> Bool,
        onBitrate: @escaping (Double) -> Bool,
        onStab: @escaping (String) -> Bool,
        onCamera: @escaping ([String: String]) -> Bool,
        onKeyFrame: @escaping () -> Bool,
        onStream: @escaping (String) -> Bool,
        onSnapshot: @escaping () -> Data?,
        onDiag: @escaping () -> [String: Any],
        onRateControl: @escaping (String) -> Bool
    ) {
        self.port = port
        self.snapshot = snapshot
        self.onTorch = onTorch
        self.onBitrate = onBitrate
        self.onStab = onStab
        self.onCamera = onCamera
        self.onKeyFrame = onKeyFrame
        self.onStream = onStream
        self.onSnapshot = onSnapshot
        self.onDiag = onDiag
        self.onRateControl = onRateControl
    }

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port),
              let l = try? NWListener(using: params, on: p) else { return }
        l.newConnectionHandler = { [weak self] conn in
            self?.queue.async { self?.handle(conn) }
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        queue.async { [weak self] in
            self?.listener?.cancel()
            self?.listener = nil
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            self.queue.async {
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let target = Self.target(from: req)
                let path = target.components(separatedBy: "?")[0]
                let status: String
                let body: Data
                var contentType = "application/json"
                if path == "/health" {
                    status = "200 OK"
                    body = Data("{\"ok\":true}".utf8)
                } else if path == "/snapshot" {
                    if let jpg = self.onSnapshot() {
                        status = "200 OK"
                        contentType = "image/jpeg"
                        body = jpg
                    } else {
                        status = "503 Service Unavailable"
                        body = Data("{\"ok\":false,\"error\":\"no frame\"}".utf8)
                    }
                } else if path == "/diag" {
                    status = "200 OK"
                    let obj = self.onDiag()
                    body = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
                } else if path == "/ratecontrol" {
                    let mode = Self.queryParams(from: target)["mode"] ?? ""
                    let ok = self.onRateControl(mode)
                    status = ok ? "200 OK" : "400 Bad Request"
                    body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                } else if path == "/status" {
                    status = "200 OK"
                    let obj = self.snapshot()
                    body = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
                } else if path == "/logs" {
                    status = "200 OK"
                    let logs = (self.snapshot()["logs"] as? [String]) ?? []
                    body = (try? JSONSerialization.data(withJSONObject: ["ok": true, "logs": logs], options: [.sortedKeys])) ?? Data("{}".utf8)
                } else if path == "/torch" {
                    var onValue = "toggle"
                    if let q = target.components(separatedBy: "?").dropFirst().first {
                        for pair in q.components(separatedBy: "&") {
                            let kv = pair.components(separatedBy: "=")
                            if kv.first?.lowercased() == "on" || kv.first?.lowercased() == "mode" {
                                onValue = kv.count > 1 ? kv[1] : "toggle"
                            }
                        }
                    }
                    let ok = self.onTorch(onValue)
                    status = ok ? "200 OK" : "500 Internal Server Error"
                    body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                } else if path == "/bitrate" {
                    var value: Double?
                    if let q = target.components(separatedBy: "?").dropFirst().first {
                        for pair in q.components(separatedBy: "&") {
                            let kv = pair.components(separatedBy: "=")
                            if kv.first?.lowercased() == "mbps", kv.count > 1 {
                                value = Double(kv[1])
                            }
                        }
                    }
                    let ok = value.map { self.onBitrate($0) } ?? false
                    status = ok ? "200 OK" : "400 Bad Request"
                    body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                } else if path == "/stab" {
                    var mode = "auto"
                    if let q = target.components(separatedBy: "?").dropFirst().first {
                        for pair in q.components(separatedBy: "&") {
                            let kv = pair.components(separatedBy: "=")
                            if kv.first?.lowercased() == "mode", kv.count > 1 { mode = kv[1] }
                        }
                    }
                    let ok = self.onStab(mode)
                    status = ok ? "200 OK" : "400 Bad Request"
                    body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                } else if path == "/camera" {
                    let values = Self.queryParams(from: target)
                    if values.isEmpty {
                        status = "200 OK"
                        let camera = self.snapshot()["camera"] ?? ["available": false]
                        body = (try? JSONSerialization.data(withJSONObject: camera, options: [.sortedKeys])) ?? Data("{}".utf8)
                    } else {
                        let ok = self.onCamera(values)
                        status = ok ? "200 OK" : "400 Bad Request"
                        body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                    }
                } else if path == "/keyframe" {
                    let ok = self.onKeyFrame()
                    status = ok ? "200 OK" : "400 Bad Request"
                    body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                } else if path == "/stream" {
                    let action = Self.queryParams(from: target)["action"] ?? ""
                    let ok = self.onStream(action)
                    status = ok ? "200 OK" : "400 Bad Request"
                    body = Data("{\"ok\":\(ok ? "true" : "false")}".utf8)
                } else {
                    status = "404 Not Found"
                    body = Data("{\"ok\":false,\"error\":\"not found\"}".utf8)
                }
                let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var packet = Data(head.utf8)
                packet.append(body)
                conn.send(content: packet, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private static func target(from req: String) -> String {
        guard let line = req.split(separator: "\r\n").first else { return "/" }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        return String(parts[1])
    }

    private static func queryParams(from target: String) -> [String: String] {
        guard let components = URLComponents(string: "http://localhost\(target)") else { return [:] }
        return Dictionary(components.queryItems?.map { ($0.name, $0.value ?? "") } ?? [], uniquingKeysWith: { _, latest in latest })
    }
}
