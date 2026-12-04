#!/usr/bin/env swift
// Standalone battery & audio-mode logger for measuring AirPods and Mac battery
// impact across A2DP vs 48 kHz Stereo HFP, without adding Bluetooth entitlements
// or background polling to Airband.app.
//
// Usage:
//   swift scripts/battery-logger.swift [--interval 60] [--output battery-log.csv] [--once]

import AudioToolbox
import CoreAudio
import Foundation
import IOKit.ps

// MARK: - CLI Args

struct Options {
    var intervalSeconds: Double = 60
    var outputPath: String = "battery-log.csv"
    var once: Bool = false
}

func parseArgs() -> Options {
    var opts = Options()
    var i = 1
    let args = CommandLine.arguments
    while i < args.count {
        switch args[i] {
        case "--interval", "-i":
            if i + 1 < args.count, let v = Double(args[i + 1]), v >= 1 {
                opts.intervalSeconds = v
                i += 2
            } else {
                fputs("error: --interval requires a number >= 1\n", stderr)
                exit(2)
            }
        case "--output", "-o":
            if i + 1 < args.count {
                opts.outputPath = args[i + 1]
                i += 2
            } else {
                fputs("error: --output requires a file path\n", stderr)
                exit(2)
            }
        case "--once":
            opts.once = true
            i += 1
        case "-h", "--help":
            print("""
            Usage: swift scripts/battery-logger.swift [options]

            Options:
              -i, --interval <seconds>  Polling interval in seconds (default: 60)
              -o, --output <path>       CSV output path (default: battery-log.csv)
                  --once                Log a single sample and exit
            """)
            exit(0)
        default:
            fputs("error: unknown argument: \(args[i])\n", stderr)
            exit(2)
        }
    }
    return opts
}

// MARK: - CoreAudio Selectors (BTAudioHALPlugin)

enum BTSelector {
    static let shsp: AudioObjectPropertySelector = 0x7368_7370 // StereoHFPSupported
    static let shal: AudioObjectPropertySelector = 0x7368_616C // StereoHFPAllowed
    static let shen: AudioObjectPropertySelector = 0x7368_656E // StereoHFPEnabled
    static let avcp: AudioObjectPropertySelector = 0x6176_6370 // CurrentAudioProfile
    static let lstm: AudioObjectPropertySelector = 0x6C73_746D // ListenMode (1=off, 2=anc, 3=transparency, 4=adaptive)
}

func fourCC(_ raw: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((raw >> 24) & 0xFF),
        UInt8((raw >> 16) & 0xFF),
        UInt8((raw >> 8) & 0xFF),
        UInt8(raw & 0xFF)
    ]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let s = String(bytes: bytes, encoding: .ascii) {
        return s
    }
    return String(format: "0x%08x", raw)
}

func listeningModeLabel(_ raw: UInt32?) -> String {
    guard let raw else { return "" }
    switch raw {
    case 1: return "off"
    case 2: return "anc"
    case 3: return "transparency"
    case 4: return "adaptive"
    default: return String(raw)
    }
}

// MARK: - CoreAudio Queries

func getUInt32(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> UInt32? {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    var val: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &val) == noErr ? val : nil
}

func getDouble(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Double? {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var val: Double = 0
    var size = UInt32(MemoryLayout<Double>.size)
    return AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &val) == noErr ? val : nil
}

func getString(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cfStr: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr) == noErr,
          let str = cfStr?.takeRetainedValue() else {
        return nil
    }
    return str as String
}

func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr else { return 0 }
    return Int(size) / MemoryLayout<AudioStreamID>.size
}

func allAudioDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
        return []
    }
    var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    let status = devices.withUnsafeMutableBytes { buf in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, buf.baseAddress!)
    }
    return status == noErr ? devices : []
}

func defaultOutputDeviceID() -> AudioDeviceID {
    getUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) ?? 0
}

func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyRelatedDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    let status = devices.withUnsafeMutableBytes { buf in
        AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, buf.baseAddress!)
    }
    return status == noErr ? devices : []
}

func volumePercent(_ deviceID: AudioDeviceID) -> Int? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    var vol: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &vol) == noErr {
        return Int((min(max(vol, 0), 1) * 100).rounded())
    }
    var sum: Float32 = 0
    var count = 0
    for ch: UInt32 in [1, 2] {
        var chAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: ch)
        var v: Float32 = 0
        var s = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectGetPropertyData(deviceID, &chAddr, 0, nil, &s, &v) == noErr {
            sum += v
            count += 1
        }
    }
    guard count > 0 else { return nil }
    return Int((min(max(sum / Float32(count), 0), 1) * 100).rounded())
}

struct HeadsetAudioSnapshot {
    let name: String
    let profile: String
    let sampleRateHz: Int?
    let highStereo: Bool
    let shsp: UInt32?
    let shal: UInt32?
    let shen: UInt32?
    let mediaPlaying: Bool
    let micActive: Bool
    let volumePct: Int?
    let listeningMode: String
}

func findActiveBluetoothHeadset() -> HeadsetAudioSnapshot? {
    let devices = allAudioDevices()
    let defaultOut = defaultOutputDeviceID()
    var byUID: [String: AudioDeviceID] = [:]
    for d in devices {
        if let uid = getString(d, kAudioDevicePropertyDeviceUID) { byUID[uid] = d }
    }

    var candidates: [(id: AudioDeviceID, isDefault: Bool, shsp: Bool, name: String, uid: String)] = []
    for d in devices {
        guard getUInt32(d, kAudioDevicePropertyDeviceIsAlive) == 1,
              let transport = getUInt32(d, kAudioDevicePropertyTransportType),
              transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
              streamCount(d, scope: kAudioDevicePropertyScopeOutput) > 0,
              let uid = getString(d, kAudioDevicePropertyDeviceUID)
        else { continue }
        let name = getString(d, kAudioObjectPropertyName) ?? "Bluetooth Audio"
        let shsp = getUInt32(d, BTSelector.shsp) == 1
        candidates.append((d, d == defaultOut, shsp, name, uid))
    }

    candidates.sort { lhs, rhs in
        if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
        if lhs.shsp != rhs.shsp { return lhs.shsp }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    guard let picked = candidates.first else { return nil }
    let outID = picked.id

    var inputID: AudioDeviceID?
    for rel in relatedDevices(outID) where rel != outID && rel != 0 {
        if let t = getUInt32(rel, kAudioDevicePropertyTransportType),
           t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE,
           streamCount(rel, scope: kAudioDevicePropertyScopeInput) > 0 {
            inputID = rel
            break
        }
    }
    if inputID == nil, picked.uid.hasSuffix(":output") {
        let candidateUID = String(picked.uid.dropLast(":output".count)) + ":input"
        if let cand = byUID[candidateUID], streamCount(cand, scope: kAudioDevicePropertyScopeInput) > 0 {
            inputID = cand
        }
    }
    if inputID == nil, streamCount(outID, scope: kAudioDevicePropertyScopeInput) > 0 {
        inputID = outID
    }

    let profileRaw = getUInt32(outID, BTSelector.avcp)
    let profile = profileRaw.map(fourCC) ?? ""
    let rate = getDouble(outID, kAudioDevicePropertyNominalSampleRate).flatMap { $0 > 0 ? Int($0.rounded()) : nil }
    let highStereo = (profile == "tsco") && ((rate ?? 0) >= 44_100)
    let mediaPlaying = getUInt32(outID, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    let micActive = inputID.map { getUInt32($0, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 } ?? false

    return HeadsetAudioSnapshot(
        name: picked.name,
        profile: profile,
        sampleRateHz: rate,
        highStereo: highStereo,
        shsp: getUInt32(outID, BTSelector.shsp),
        shal: getUInt32(outID, BTSelector.shal),
        shen: getUInt32(outID, BTSelector.shen),
        mediaPlaying: mediaPlaying,
        micActive: micActive,
        volumePct: volumePercent(outID),
        listeningMode: listeningModeLabel(getUInt32(outID, BTSelector.lstm))
    )
}

// MARK: - AirPods Battery via system_profiler (zero Bluetooth TCC prompt)

struct HeadsetBattery {
    var left: Int?
    var right: Int?
    var caseLevel: Int?
    var main: Int?
}

func normalizeName(_ name: String) -> String {
    var out = ""
    for s in name.unicodeScalars {
        switch s {
        case "\u{2018}", "\u{2019}", "\u{201B}", "\u{02BC}", "\u{2032}", "`", "\u{00B4}":
            out.unicodeScalars.append("'")
        case "\u{00A0}", "\u{2007}", "\u{202F}":
            out.unicodeScalars.append(" ")
        default:
            out.unicodeScalars.append(s)
        }
    }
    return out.trimmingCharacters(in: .whitespaces).lowercased()
}

func parsePercentString(_ raw: Any?) -> Int? {
    if let n = raw as? Int { return (0...100).contains(n) ? n : nil }
    guard let str = raw as? String else { return nil }
    let digits = str.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")
    guard let val = Int(digits), (0...100).contains(val) else { return nil }
    return val
}

func readHeadsetBattery(matchingName targetName: String) -> HeadsetBattery {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    proc.arguments = ["SPBluetoothDataType", "-json"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sections = root["SPBluetoothDataType"] as? [[String: Any]] else {
            return HeadsetBattery()
        }
        let needle = normalizeName(targetName)
        for section in sections {
            guard let connected = section["device_connected"] as? [[String: Any]] else { continue }
            for entry in connected {
                for (name, val) in entry {
                    guard normalizeName(name) == needle, let props = val as? [String: Any] else { continue }
                    return HeadsetBattery(
                        left: parsePercentString(props["device_batteryLevelLeft"]),
                        right: parsePercentString(props["device_batteryLevelRight"]),
                        caseLevel: parsePercentString(props["device_batteryLevelCase"]),
                        main: parsePercentString(props["device_batteryLevelMain"])
                    )
                }
            }
        }
    } catch {
        return HeadsetBattery()
    }
    return HeadsetBattery()
}

// MARK: - Mac Battery via IOKit

func readMacBattery() -> (pct: Int?, source: String) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
        return (nil, "Unknown")
    }
    for item in list {
        guard let desc = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any] else {
            continue
        }
        let type = desc[kIOPSTypeKey] as? String
        if type != kIOPSInternalBatteryType { continue }
        let cap = desc[kIOPSCurrentCapacityKey] as? Int
        let state = desc[kIOPSPowerSourceStateKey] as? String
        let source: String
        if state == kIOPSACPowerValue {
            source = "AC"
        } else if state == kIOPSBatteryPowerValue {
            source = "Battery"
        } else {
            source = "Unknown"
        }
        return (cap, source)
    }
    return (nil, "AC")
}

// MARK: - CSV Output

let csvHeader = [
    "timestamp_iso",
    "headset_name",
    "audio_profile",
    "sample_rate_hz",
    "high_stereo",
    "shsp",
    "shal",
    "shen",
    "media_playing",
    "mic_active",
    "volume_pct",
    "listening_mode",
    "left_pct",
    "right_pct",
    "case_pct",
    "headset_main_pct",
    "mac_battery_pct",
    "mac_power_source"
].joined(separator: ",")

func csvEscape(_ s: String) -> String {
    if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
        return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
    return s
}

func appendLine(_ line: String, to url: URL) throws {
    let fm = FileManager.default
    let dir = url.deletingLastPathComponent()
    if !fm.fileExists(atPath: dir.path) {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let needsHeader: Bool = {
        guard fm.fileExists(atPath: url.path),
              let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return true
        }
        return size.intValue == 0
    }()
    if needsHeader {
        try (csvHeader + "\n" + line + "\n").write(to: url, atomically: true, encoding: .utf8)
    } else {
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((line + "\n").utf8))
    }
}

// MARK: - Main Loop

let opts = parseArgs()
let outURL = URL(fileURLWithPath: opts.outputPath, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime]

func optStr(_ v: Int?) -> String { v.map(String.init) ?? "" }
func optU32(_ v: UInt32?) -> String { v.map(String.init) ?? "" }

func sampleOnce() {
    let now = iso.string(from: Date())
    let audio = findActiveBluetoothHeadset()
    let headsetBat = audio.map { readHeadsetBattery(matchingName: $0.name) } ?? HeadsetBattery()
    let mac = readMacBattery()

    let fields: [String] = [
        now,
        audio?.name ?? "",
        audio?.profile ?? "",
        optStr(audio?.sampleRateHz),
        audio.map { $0.highStereo ? "1" : "0" } ?? "",
        optU32(audio?.shsp),
        optU32(audio?.shal),
        optU32(audio?.shen),
        audio.map { $0.mediaPlaying ? "1" : "0" } ?? "",
        audio.map { $0.micActive ? "1" : "0" } ?? "",
        optStr(audio?.volumePct),
        audio?.listeningMode ?? "",
        optStr(headsetBat.left),
        optStr(headsetBat.right),
        optStr(headsetBat.caseLevel),
        optStr(headsetBat.main),
        optStr(mac.pct),
        mac.source
    ]

    let row = fields.map(csvEscape).joined(separator: ",")
    do {
        try appendLine(row, to: outURL)
        let modeDesc: String
        if let a = audio {
            let rate = a.sampleRateHz.map { "\($0 / 1000)kHz" } ?? "—"
            let vol = a.volumePct.map { "\($0)%" } ?? "—"
            let anc = a.listeningMode.isEmpty ? "—" : a.listeningMode
            modeDesc = "\(a.name) [\(a.profile) \(rate) vol:\(vol) play:\(a.mediaPlaying ? 1 : 0) mic:\(a.micActive ? 1 : 0) mode:\(anc)]"
        } else {
            modeDesc = "no Bluetooth headset"
        }
        var batParts: [String] = []
        if let l = headsetBat.left { batParts.append("L:\(l)%") }
        if let r = headsetBat.right { batParts.append("R:\(r)%") }
        if let c = headsetBat.caseLevel { batParts.append("Case:\(c)%") }
        if let m = headsetBat.main { batParts.append("Headset:\(m)%") }
        if let mp = mac.pct { batParts.append("Mac:\(mp)%(\(mac.source))") }
        print("[\(now)] \(modeDesc) | \(batParts.joined(separator: " "))")
        fflush(stdout)
    } catch {
        fputs("error writing \(outURL.path): \(error)\n", stderr)
    }
}

print("Logging AirPods & Mac battery every \(Int(opts.intervalSeconds))s to \(outURL.path) (Ctrl+C to stop)")
fflush(stdout)
sampleOnce()
if opts.once { exit(0) }

signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }

while true {
    Thread.sleep(forTimeInterval: opts.intervalSeconds)
    sampleOnce()
}
