import Foundation
import SwiftUI
import AVFoundation
import VideoToolbox
import Network
import CoreMedia
import UIKit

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
            SettingsView(stream: stream, onClose: { showSettings = false })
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
    var onClose: () -> Void
    @State private var bitrateText: String = ""
    @State private var selectedRes: String = "720p"
    @State private var selectedFps: String = "30"
    @FocusState private var bitrateFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Rozdzielczość") {
                    Picker("Rozdzielczość", selection: $selectedRes) {
                        Text("720p").tag("720p")
                        Text("1080p").tag("1080p")
                        Text("4K").tag("4k")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: selectedRes) { _, _ in applyMode() }
                }

                Section("FPS") {
                    Picker("FPS", selection: $selectedFps) {
                        Text("30").tag("30")
                        Text("60").tag("60")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: selectedFps) { _, _ in applyMode() }
                }

                Section("Bitrate auto (5–1000 Mb/s)") {
                    HStack {
                        TextField("Limit, np. 1000", text: $bitrateText)
                            .keyboardType(.decimalPad)
                            .focused($bitrateFocused)
                        Button("Zastosuj") {
                            bitrateFocused = false
                            let normalized = bitrateText.replacingOccurrences(of: ",", with: ".")
                            if let mbps = Double(normalized), mbps > 0 {
                                _ = stream.runtimeBitrate(mbps)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Text("Aktualny: \(stream.bitrateSummary)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("To ustawienie jest limitem maksymalnym. Przy zacinaniu obrazu bitrate spada automatycznie; po ustabilizowaniu połączenia rośnie stopniowo.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Ustawienia")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        bitrateFocused = false
                        onClose()
                    } label: {
                        Text("Gotowe")
                            .fontWeight(.semibold)
                    }
                }
            }
            .onAppear {
                let key = stream.videoModeKey.lowercased()
                if key.hasPrefix("4k") { selectedRes = "4k" }
                else if key.hasPrefix("1080p") { selectedRes = "1080p" }
                else { selectedRes = "720p" }
                selectedFps = key.hasSuffix("60") ? "60" : "30"
                let digits = stream.bitrateSummary.filter { $0.isNumber || $0 == "." }
                bitrateText = digits
            }
        }
    }

    private func applyMode() {
        let modeKey = "\(selectedRes)\(selectedFps)"
        if modeKey != stream.videoModeKey {
            _ = stream.setResolution(modeKey)
        }
    }
}
