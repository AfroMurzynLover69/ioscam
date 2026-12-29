import Foundation
import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import CoreMedia
import UIKit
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
                let ep = String(describing: conn.endpoint)
                if ep.hasPrefix("127.0.0.1:") || ep.hasPrefix("::1") || ep.hasPrefix("localhost:") {
                    conn.cancel()
                    return
                }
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

