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
final class UnfairLock {
    private var raw = os_unfair_lock_s()
    @inline(__always) func lock() { os_unfair_lock_lock(&raw) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(&raw) }
}

let PORT: UInt16 = 4699
let PORT_AUDIO: UInt16 = 4701
let SERVICE = "_iriunwebcam._tcp"

// Profile jakosciowe webcam (HEVC). Domyslnie 1080p30 300 Mb/s (najostrzejsza twarz bez filtrow); 720p30 300 Mb/s; 720p60 150 Mb/s; 1080p60 10 Mb/s; 4K30 60 Mb/s; 4K60 5 Mb/s.
struct VideoMode {
    let key: String
    let width: Int
    let height: Int
    let fps: Int
    let mbps: Double
}

let VIDEO_MODES: [String: VideoMode] = [
    "720p30": VideoMode(key: "720p30", width: 1280, height: 720, fps: 30, mbps: 300.0),
    "720p60": VideoMode(key: "720p60", width: 1280, height: 720, fps: 60, mbps: 150.0),
    "1080p30": VideoMode(key: "1080p30", width: 1920, height: 1080, fps: 30, mbps: 300.0),
    "1080p60": VideoMode(key: "1080p60", width: 1920, height: 1080, fps: 60, mbps: 10.0),
    "4k30": VideoMode(key: "4k30", width: 3840, height: 2160, fps: 30, mbps: 60.0),
    "4k60": VideoMode(key: "4k60", width: 3840, height: 2160, fps: 60, mbps: 5.0),
]
let DEFAULT_VIDEO_MODE = "720p30"
let MIN_BITRATE_MBPS = 5.0
let MAX_BITRATE_MBPS = 1000.0
let VIDEO_MODE_DEFAULTS_KEY = "iriun.v2.videoMode"
// Tryby kontroli bitrate'u VideoToolbox:
//  std_cbr      - standardowy rate control + ConstantBitRate (domyslny: zdejmuje limit ~110 Mb/s z low-latency RC)
//  std_abr      - standardowy rate control + AverageBitRate (bez DataRateLimits)
//  std_abr_limit- standardowy rate control + AverageBitRate + DataRateLimits
//  ll_abr_limit - low-latency RC + AverageBitRate + DataRateLimits (stary domyslny; limit ~110 Mb/s przy 720p60)
//  ll_abr       - low-latency RC + tylko AverageBitRate (bez DataRateLimits)
//  ll_cbr       - low-latency RC + ConstantBitRate
let RATE_CONTROL_MODES = ["ll_abr_limit", "ll_abr", "ll_cbr", "std_abr_limit", "std_abr", "std_cbr"]
let RATE_CONTROL_DEFAULTS_KEY = "iriun.v2.rateControlMode.v2"
let DEFAULT_RATE_CONTROL_MODE = "std_cbr"
let MIC_LEGACY_DEFAULTS_KEY = "iriun.v2.micEnabled"
let BITRATE_OVERRIDE_DEFAULTS_KEY = "iriun.v2.runtimeMbpsByMode"
let DEFAULT_HDR_ENABLED = false

