import Foundation
import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import CoreMedia
import UIKit
// MARK: - Logi do pliku (Documents/ioscam.log) + pobieranie sieciowe (port 4702)

final class LogFile {
    static let shared = LogFile()
    private let queue = DispatchQueue(label: "iriun.v2.logfile", qos: .utility)
    private let maxBytes: Int64 = 5 * 1024 * 1024
    private let iso = ISO8601DateFormatter()
    let fileURL: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = docs.appendingPathComponent("ioscam.log")
    }

    func append(_ msg: String) {
        let now = iso.string(from: Date())
        let up = String(format: "%.2f", ProcessInfo.processInfo.systemUptime)
        let line = "[\(now)] [up \(up)s] \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: self.fileURL.path),
               let size = attrs[.size] as? Int64, size > self.maxBytes {
                let prev = self.fileURL.deletingLastPathComponent().appendingPathComponent("ioscam.prev.log")
                try? fm.removeItem(at: prev)
                try? fm.moveItem(at: self.fileURL, to: prev)
            }
            if fm.fileExists(atPath: self.fileURL.path),
               let handle = try? FileHandle(forWritingTo: self.fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: self.fileURL, options: .atomic)
            }
        }
    }

    func readAll() -> Data {
        queue.sync {
            (try? Data(contentsOf: fileURL)) ?? Data("Brak logów.\n".utf8)
        }
    }
}

final class LogDownloadServer {
    static let shared = LogDownloadServer()
    private let queue = DispatchQueue(label: "iriun.v2.logserver", qos: .utility)
    private var listener: NWListener?
    private let port: UInt16 = 4702

    private init() {}

    func start() {
        queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            guard let p = NWEndpoint.Port(rawValue: self.port),
                  let l = try? NWListener(using: .tcp, on: p) else { return }
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.start(queue: self.queue)
            self.listener = l
        }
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
            let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = req.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            guard firstLine.hasPrefix("GET ") else {
                let body = Data("Method Not Allowed\n".utf8)
                let hdr = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(hdr.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            let body = LogFile.shared.readAll()
            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Disposition: attachment; filename=\"ioscam.log\"\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(hdr.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
        }
    }
}

