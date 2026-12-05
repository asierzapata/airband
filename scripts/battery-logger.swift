#!/usr/bin/env swift
// Standalone battery & audio-mode logger for measuring AirPods and Mac battery
// impact across A2DP vs 48 kHz Stereo HFP (with and without Instant Mic),
// without adding Bluetooth or audio-capture entitlements to Airband.app.
//
// Usage:
//   swift scripts/battery-logger.swift [--interval 60] [--output battery-log.csv] [--once] [--tap]

import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import IOKit.ps

// MARK: - CLI Args

struct Options {
    var intervalSeconds: Double = 60
    var outputPath: String = "battery-log.csv"
    var once: Bool = false
    var useProcessTap: Bool = false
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
        case "--tap":
            opts.useProcessTap = true
            i += 1
        case "--no-tap":
            opts.useProcessTap = false
            i += 1
        case "-h", "--help":
            print("""
            Usage: swift scripts/battery-logger.swift [options]

            Options:
              -i, --interval <seconds>  Logging interval in seconds (default: 60)
              -o, --output <path>       CSV output path (default: battery-log.csv)
                  --once                Measure a short window and exit
                  --tap                 Enable CoreAudio Process Tap PCM metering (dBFS/active %;
                                        caveat: global tap keeps default output DeviceIsRunningSomewhere=1
                                        during silence, which can perturb idle battery tests)
                  --no-tap              Disable Process Tap metering (default)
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

// MARK: - CoreAudio Helpers

func getUInt32(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> UInt32? {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    var val: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &val) == noErr ? val : nil
}

func getFloat32(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Float32? {
    var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    var val: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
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
    if let vol = getFloat32(deviceID, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput) {
        return Int((min(max(vol, 0), 1) * 100).rounded())
    }
    var sum: Float32 = 0
    var count = 0
    for ch: UInt32 in [1, 2] {
        if let v = getFloat32(deviceID, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: ch) {
            sum += v
            count += 1
        }
    }
    guard count > 0 else { return nil }
    return Int((min(max(sum / Float32(count), 0), 1) * 100).rounded())
}

func volumeDecibels(_ deviceID: AudioDeviceID, fallbackPct: Int?) -> Double? {
    var measured: Double?
    if let db = getFloat32(deviceID, kAudioDevicePropertyVolumeDecibels, scope: kAudioDevicePropertyScopeOutput, element: kAudioObjectPropertyElementMain) {
        measured = Double(db)
    } else {
        var sum: Double = 0
        var count = 0
        for ch: UInt32 in [1, 2] {
            if let db = getFloat32(deviceID, kAudioDevicePropertyVolumeDecibels, scope: kAudioDevicePropertyScopeOutput, element: ch) {
                sum += Double(db)
                count += 1
            }
        }
        if count > 0 {
            measured = sum / Double(count)
        }
    }
    // Bluetooth HAL devices apply absolute volume in headset firmware and often report 0.0 dB on the host.
    if let m = measured, !(abs(m) < 0.01 && (fallbackPct ?? 100) < 100) {
        return m
    }
    if let scalar = getFloat32(deviceID, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput), scalar > 0 {
        return 20.0 * log10(Double(scalar))
    }
    if let pct = fallbackPct, pct > 0 {
        return 20.0 * log10(Double(pct) / 100.0)
    }
    return measured
}

// MARK: - CoreAudio Process & Airband Inspection

struct AudioProcessSummary {
    var airbandHoldingInput: Bool = false
    var otherMicActive: Bool = false
    var otherMicBundles: [String] = []
    var outputClients: Int = 0
}

let ignoredInputBundles: Set<String> = [
    "com.apple.CoreSpeech",
    "com.apple.corespeechd",
    "com.apple.assistantd"
]

func processDevices(_ processID: AudioObjectID) -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(processID, &addr, 0, nil, &size) == noErr, size > 0 else {
        return []
    }
    var devs = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    let status = devs.withUnsafeMutableBytes { buf in
        AudioObjectGetPropertyData(processID, &addr, 0, nil, &size, buf.baseAddress!)
    }
    return status == noErr ? devs : []
}

func inspectAudioProcesses(headsetInputID: AudioDeviceID? = nil) -> AudioProcessSummary {
    var summary = AudioProcessSummary()
    let selfPID = getpid()
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
        return summary
    }
    var procs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    let status = procs.withUnsafeMutableBytes { buf in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, buf.baseAddress!)
    }
    guard status == noErr else { return summary }

    for proc in procs {
        var pid: pid_t = 0
        var pidSize = UInt32(MemoryLayout<pid_t>.size)
        var pidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(proc, &pidAddr, 0, nil, &pidSize, &pid)
        if pid == selfPID { continue }

        let bundleID = getString(proc, kAudioProcessPropertyBundleID) ?? ""
        let runningAny = getUInt32(proc, kAudioProcessPropertyIsRunning) == 1
        let runningIn = getUInt32(proc, kAudioProcessPropertyIsRunningInput) == 1
        let runningOut = getUInt32(proc, kAudioProcessPropertyIsRunningOutput) == 1

        if runningOut {
            summary.outputClients += 1
        }
        if bundleID == "codes.kaeden.airband" {
            // Airband's zero-stream InputKeeper sets IsRunning=1 (and may leave IsRunningInput=0).
            if runningIn || runningAny {
                summary.airbandHoldingInput = true
            }
            continue
        }
        if runningIn && !ignoredInputBundles.contains(bundleID) {
            if let headsetInputID {
                let devs = processDevices(proc)
                if !devs.isEmpty && !devs.contains(headsetInputID) { continue }
            }
            summary.otherMicActive = true
            if !bundleID.isEmpty && !summary.otherMicBundles.contains(bundleID) {
                summary.otherMicBundles.append(bundleID)
            }
        }
    }
    return summary
}

struct AirbandPreferences {
    var isEnabled: Bool?
    var prewarmMic: Bool?
}

func readAirbandPreferences() -> AirbandPreferences {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let candidates = [
        home.appendingPathComponent("Library/Containers/codes.kaeden.airband/Data/Library/Preferences/codes.kaeden.airband.plist"),
        home.appendingPathComponent("Library/Preferences/codes.kaeden.airband.plist")
    ]
    let existing = candidates.compactMap { url -> (url: URL, mtime: Date)? in
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return nil
        }
        return (url, mtime)
    }.sorted { $0.mtime > $1.mtime }

    guard let newest = existing.first,
          let data = try? Data(contentsOf: newest.url),
          let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        return AirbandPreferences()
    }
    // Airband registers both Airband.isEnabled and Airband.prewarmMic with default true.
    return AirbandPreferences(
        isEnabled: (dict["Airband.isEnabled"] as? Bool) ?? true,
        prewarmMic: (dict["Airband.prewarmMic"] as? Bool) ?? true
    )
}

// MARK: - CoreAudio Process Tap Output Meter

struct MeterIntervalStats {
    var rmsDbfs: Double?
    var peakDbfs: Double?
    var activePct: Double?
    var framesSampled: UInt64 = 0
}

final class OutputAudioMeter {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "codes.kaeden.airband.battery-logger.meter", qos: .utility)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?

    private var sumSquares: Double = 0
    private var peakAbs: Float = 0
    private var totalSamples: UInt64 = 0
    private var activeSamples: UInt64 = 0
    private var channelCount: UInt32 = 2
    private let activeThreshold: Float = 0.001 // -60 dBFS

    private(set) var isRunning = false

    func start() -> Bool {
        guard #available(macOS 14.2, *) else {
            fputs("note: CoreAudio Process Tap requires macOS 14.2+; falling back to IO duty-cycle metering\n", stderr)
            return false
        }

        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        let tapUUID = UUID()
        desc.uuid = tapUUID
        desc.name = "AirbandBatteryLoggerTap"
        desc.muteBehavior = .unmuted
        desc.isPrivate = true

        var createdTap: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTap)
        guard tapStatus == noErr, createdTap != AudioObjectID(kAudioObjectUnknown) else {
            fputs("note: CoreAudio Process Tap unavailable (status \(tapStatus)); grant System Audio Recording or pass --no-tap. Falling back to IO duty-cycle metering.\n", stderr)
            return false
        }
        tapID = createdTap

        var fmt = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &fmtSize, &fmt) == noErr, fmt.mChannelsPerFrame > 0 {
            channelCount = fmt.mChannelsPerFrame
        }

        let aggUID = "codes.kaeden.airband.battery-logger.\(tapUUID.uuidString)"
        // Tap-only aggregate device (empty sub-device list) so we never start IO on the AirPods themselves.
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AirbandBatteryLoggerMeter",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [] as [[String: Any]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var createdAgg: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAgg)
        guard aggStatus == noErr, createdAgg != AudioDeviceID(kAudioObjectUnknown) else {
            fputs("note: failed to create aggregate meter device (status \(aggStatus)); falling back to IO duty-cycle metering.\n", stderr)
            stop()
            return false
        }
        aggregateDeviceID = createdAgg

        var createdIOProc: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProc, aggregateDeviceID, queue) { [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            self.ingest(bufferList: inInputData)
        }
        guard ioStatus == noErr, let ioProc = createdIOProc else {
            fputs("note: failed to attach meter IOProc (status \(ioStatus)); falling back to IO duty-cycle metering.\n", stderr)
            stop()
            return false
        }
        ioProcID = ioProc

        let startStatus = AudioDeviceStart(aggregateDeviceID, ioProc)
        guard startStatus == noErr else {
            fputs("note: failed to start meter IOProc (status \(startStatus)); falling back to IO duty-cycle metering.\n", stderr)
            stop()
            return false
        }

        isRunning = true
        return true
    }

    private func ingest(bufferList: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        var localSumSq: Double = 0
        var localPeak: Float = 0
        var localSamples: UInt64 = 0
        var localActive: UInt64 = 0
        let threshold = activeThreshold

        for buf in buffers {
            guard let ptr = buf.mData, buf.mDataByteSize >= MemoryLayout<Float32>.size else { continue }
            let count = Int(buf.mDataByteSize) / MemoryLayout<Float32>.size
            let samples = ptr.bindMemory(to: Float32.self, capacity: count)
            for idx in 0..<count {
                let s = samples[idx]
                if !s.isFinite { continue }
                let a = abs(s)
                localSumSq += Double(s) * Double(s)
                if a > localPeak { localPeak = a }
                if a >= threshold { localActive += 1 }
                localSamples += 1
            }
        }

        guard localSamples > 0 else { return }
        lock.lock()
        sumSquares += localSumSq
        if localPeak > peakAbs { peakAbs = localPeak }
        totalSamples += localSamples
        activeSamples += localActive
        lock.unlock()
    }

    func harvestAndReset() -> MeterIntervalStats {
        lock.lock()
        let sumSq = sumSquares
        let peak = peakAbs
        let total = totalSamples
        let active = activeSamples
        let channels = UInt64(max(channelCount, 1))
        sumSquares = 0
        peakAbs = 0
        totalSamples = 0
        activeSamples = 0
        lock.unlock()

        guard total > 0 else { return MeterIntervalStats() }
        let rms = sqrt(sumSq / Double(total))
        let rmsDb: Double? = rms > 1e-6 ? 20.0 * log10(rms) : nil
        let peakDb: Double? = peak > 1e-6 ? 20.0 * log10(Double(peak)) : nil
        let activePct = (Double(active) / Double(total)) * 100.0
        return MeterIntervalStats(
            rmsDbfs: rmsDb,
            peakDbfs: peakDb,
            activePct: activePct,
            framesSampled: total / channels
        )
    }

    func stop() {
        isRunning = false
        if aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit {
        stop()
    }
}

// MARK: - Bluetooth Headset Snapshot & Duty-Cycle Accumulator

struct HeadsetAudioSnapshot {
    let outputDeviceID: AudioDeviceID
    let inputDeviceID: AudioDeviceID?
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
    let volumeDb: Double?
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

    let volPct = volumePercent(outID)
    return HeadsetAudioSnapshot(
        outputDeviceID: outID,
        inputDeviceID: inputID,
        name: picked.name,
        profile: profile,
        sampleRateHz: rate,
        highStereo: highStereo,
        shsp: getUInt32(outID, BTSelector.shsp),
        shal: getUInt32(outID, BTSelector.shal),
        shen: getUInt32(outID, BTSelector.shen),
        mediaPlaying: mediaPlaying,
        micActive: micActive,
        volumePct: volPct,
        volumeDb: volumeDecibels(outID, fallbackPct: volPct),
        listeningMode: listeningModeLabel(getUInt32(outID, BTSelector.lstm))
    )
}

struct DutyCycleStats {
    var ticks: Int = 0
    var outputRunningTicks: Int = 0
    var micRunningTicks: Int = 0
    var instantMicHoldingTicks: Int = 0
    var otherMicTicks: Int = 0

    mutating func recordTick() {
        ticks += 1
        let hs = findActiveBluetoothHeadset()
        if let hs {
            if hs.mediaPlaying { outputRunningTicks += 1 }
            if hs.micActive { micRunningTicks += 1 }
        }
        let procs = inspectAudioProcesses(headsetInputID: hs?.inputDeviceID)
        if procs.airbandHoldingInput { instantMicHoldingTicks += 1 }
        if procs.otherMicActive { otherMicTicks += 1 }
    }

    func pct(_ count: Int) -> Double? {
        guard ticks > 0 else { return nil }
        return (Double(count) / Double(ticks)) * 100.0
    }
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
    "airband_enabled",
    "instant_mic_pref",
    "instant_mic_holding",
    "other_mic_active",
    "media_playing",
    "mic_active",
    "output_clients",
    "output_io_duty_pct",
    "mic_io_duty_pct",
    "instant_mic_duty_pct",
    "other_mic_duty_pct",
    "output_rms_dbfs",
    "output_peak_dbfs",
    "output_active_pct",
    "volume_pct",
    "volume_db",
    "output_effective_dbfs",
    "meter_mode",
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

var checkedExistingHeader = false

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
        checkedExistingHeader = true
    } else {
        if !checkedExistingHeader {
            checkedExistingHeader = true
            if let existing = try? String(contentsOf: url, encoding: .utf8),
               let firstLine = existing.split(separator: "\n", maxSplits: 1).first,
               String(firstLine) != csvHeader {
                fputs("warning: \(url.path) has a different CSV header from an older logger version; consider writing to a new --output file\n", stderr)
            }
        }
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((line + "\n").utf8))
    }
}

// MARK: - Formatting

func optInt(_ v: Int?) -> String { v.map(String.init) ?? "" }
func optU32(_ v: UInt32?) -> String { v.map(String.init) ?? "" }
func optBool(_ v: Bool?) -> String { v.map { $0 ? "1" : "0" } ?? "" }
func optDouble(_ v: Double?, digits: Int = 1) -> String {
    guard let v, v.isFinite else { return "" }
    return String(format: "%.\(digits)f", v)
}

// MARK: - Main Loop

let opts = parseArgs()
let outURL = URL(fileURLWithPath: opts.outputPath, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime]

let meter = OutputAudioMeter()
if opts.useProcessTap {
    print("Starting CoreAudio Process Tap (approve System Audio Recording if prompted)...")
    fflush(stdout)
}
let tapActive = opts.useProcessTap ? meter.start() : false
let meterMode = tapActive ? "tap" : "io_only"

var shouldExit = false
let signalQueue = DispatchQueue(label: "codes.kaeden.airband.battery-logger.signals")
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
let handleStop: () -> Void = {
    shouldExit = true
    meter.stop()
    exit(0)
}
sigintSource.setEventHandler(handler: handleStop)
sigtermSource.setEventHandler(handler: handleStop)
sigintSource.resume()
sigtermSource.resume()

func collectInterval(seconds: Double) -> DutyCycleStats {
    var duty = DutyCycleStats()
    let end = Date().addingTimeInterval(seconds)
    duty.recordTick()
    while !shouldExit {
        let remaining = end.timeIntervalSinceNow
        if remaining <= 0 { break }
        Thread.sleep(forTimeInterval: min(1.0, remaining))
        if shouldExit { break }
        duty.recordTick()
    }
    return duty
}

func logSample(duty: DutyCycleStats) {
    let now = iso.string(from: Date())
    let audio = findActiveBluetoothHeadset()
    let procs = inspectAudioProcesses(headsetInputID: audio?.inputDeviceID)
    let prefs = readAirbandPreferences()
    let meterStats = tapActive ? meter.harvestAndReset() : MeterIntervalStats()
    let headsetBat = audio.map { readHeadsetBattery(matchingName: $0.name) } ?? HeadsetBattery()
    let mac = readMacBattery()

    let effectiveDbfs: Double? = {
        guard let rms = meterStats.rmsDbfs, let volDb = audio?.volumeDb else { return nil }
        return rms + volDb
    }()

    let fields: [String] = [
        now,
        audio?.name ?? "",
        audio?.profile ?? "",
        optInt(audio?.sampleRateHz),
        audio.map { $0.highStereo ? "1" : "0" } ?? "",
        optU32(audio?.shsp),
        optU32(audio?.shal),
        optU32(audio?.shen),
        optBool(prefs.isEnabled),
        optBool(prefs.prewarmMic),
        procs.airbandHoldingInput ? "1" : "0",
        procs.otherMicActive ? "1" : "0",
        audio.map { $0.mediaPlaying ? "1" : "0" } ?? "",
        audio.map { $0.micActive ? "1" : "0" } ?? "",
        String(procs.outputClients),
        optDouble(duty.pct(duty.outputRunningTicks)),
        optDouble(duty.pct(duty.micRunningTicks)),
        optDouble(duty.pct(duty.instantMicHoldingTicks)),
        optDouble(duty.pct(duty.otherMicTicks)),
        optDouble(meterStats.rmsDbfs),
        optDouble(meterStats.peakDbfs),
        optDouble(meterStats.activePct),
        optInt(audio?.volumePct),
        optDouble(audio?.volumeDb),
        optDouble(effectiveDbfs),
        meterMode,
        audio?.listeningMode ?? "",
        optInt(headsetBat.left),
        optInt(headsetBat.right),
        optInt(headsetBat.caseLevel),
        optInt(headsetBat.main),
        optInt(mac.pct),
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
            let imState: String
            if procs.airbandHoldingInput {
                imState = "hold"
            } else if prefs.prewarmMic == true {
                imState = "pref-on"
            } else if prefs.prewarmMic == false {
                imState = "off"
            } else {
                imState = "?"
            }
            let levelStr: String
            if let rms = meterStats.rmsDbfs, let act = meterStats.activePct {
                let effStr = effectiveDbfs.map { String(format: " eff:%.1fdB", $0) } ?? ""
                levelStr = String(format: "rms:%.1fdBFS%@ act:%.0f%%", rms, effStr, act)
            } else if let ioDuty = duty.pct(duty.outputRunningTicks) {
                levelStr = String(format: "io:%.0f%%", ioDuty)
            } else {
                levelStr = "silent"
            }
            let otherMicPct = duty.pct(duty.otherMicTicks).map { Int($0.rounded()) } ?? 0
            let micLabel = otherMicPct > 0 ? "mic:\(otherMicPct)%" : "mic:0%"
            modeDesc = "\(a.name) [\(a.profile) \(rate) vol:\(vol) \(levelStr) im:\(imState) \(micLabel) mode:\(anc)]"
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

print("Logging AirPods & Mac battery every \(Int(opts.intervalSeconds))s to \(outURL.path) [meter: \(meterMode)] (Ctrl+C to stop)")
fflush(stdout)

if opts.once {
    let duty = collectInterval(seconds: tapActive ? 1.5 : 0.2)
    logSample(duty: duty)
    meter.stop()
    exit(0)
}

// Log an initial baseline row after a short warm-up window, then full interval rows.
let initialDuty = collectInterval(seconds: tapActive ? 1.5 : 0.2)
logSample(duty: initialDuty)

while !shouldExit {
    let duty = collectInterval(seconds: opts.intervalSeconds)
    if shouldExit { break }
    logSample(duty: duty)
}
meter.stop()
