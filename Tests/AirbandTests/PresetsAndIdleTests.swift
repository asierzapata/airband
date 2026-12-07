import AppKit
import CoreAudio
import Foundation
import XCTest
@testable import Airband

@MainActor
final class PresetsAndIdleTests: XCTestCase {
    private var hardware: ScriptedHeadsetHardware!
    private var keeper: RecordingInputKeeper!
    private var defaults: UserDefaults!
    private var suiteName: String!

    private static var fastTiming: HighStereoTimingConfig {
        HighStereoTimingConfig(
            inputIdlePollInterval: 0.01,
            inputIdleTimeout: 0.5,
            postInputIdleSettle: 0.01,
            a2dpPollInterval: 0.01,
            a2dpWaitTimeout: 0.5,
            scoPollInterval: 0.01,
            scoWaitTimeout: 0.5,
            postSCOSettle: 0.01,
            audioPauseRecheckDelay: 0.02,
            postEngageRefreshDelays: [0.05]
        )
    }

    private static var fastVolumeConfig: StereoHFPTransitionConfig {
        var config = StereoHFPTransitionConfig.default
        config.fadeOutDuration = 0.01
        config.fadeOutSteps = 2
        config.fadeOutMaxDuration = 0.02
        config.postFadeOutSettle = 0
        config.entryFadeInDuration = 0.01
        config.entryFadeInSteps = 2
        config.entrySettleDelay = 0.05
        config.volumeSyncInterval = 0.01
        config.volumeSyncTimeout = 0.1
        config.rebalanceCheckDelays = []
        return config
    }

    override func setUp() {
        super.setUp()
        hardware = ScriptedHeadsetHardware()
        keeper = RecordingInputKeeper(hardware: hardware)
        suiteName = "codes.kaeden.airband.presets.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeController() -> AirbandController {
        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            defaults: defaults,
            timing: Self.fastTiming,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false
        )
        waitUntil("initial discovery") { controller.selectedHeadset != nil }
        return controller
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2.0,
        condition: @escaping () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "Timed out waiting for: \(description)")
    }

    func testPresetsApplyAndCustomDetectionWorks() {
        let controller = makeController()
        XCTAssertEqual(controller.activePreset, .balanced)

        controller.applyPreset(.alwaysReady)
        XCTAssertEqual(controller.activePreset, .alwaysReady)
        XCTAssertEqual(controller.idlePauseMode, .off)
        XCTAssertEqual(controller.idleTimeout, .never)
        XCTAssertTrue(controller.prewarmMic)

        controller.applyPreset(.batterySaver)
        XCTAssertEqual(controller.activePreset, .batterySaver)
        XCTAssertEqual(controller.idlePauseMode, .micActivity)
        XCTAssertEqual(controller.micIdleTimeoutMinutes, 15)
        XCTAssertTrue(controller.deferReleaseWhilePlaying)

        controller.prewarmMic = false
        XCTAssertNil(controller.activePreset)
        XCTAssertEqual(controller.activePresetLabel, L10n.text("Custom"))

        controller.applyPreset(.balanced)
        XCTAssertEqual(controller.activePreset, .balanced)
        XCTAssertEqual(controller.idlePauseMode, .userActivity)
        XCTAssertEqual(controller.idleTimeout, .tenMinutes)
    }

    func testOnboardingShownOnlyForFreshInstalls() {
        let fresh = makeController()
        XCTAssertTrue(fresh.shouldShowOnboardingOnLaunch)

        let existingSuite = "codes.kaeden.airband.existing.\(UUID().uuidString)"
        let existingDefaults = UserDefaults(suiteName: existingSuite)!
        defer { existingDefaults.removePersistentDomain(forName: existingSuite) }
        existingDefaults.set(true, forKey: "Airband.isEnabled")

        let existing = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            defaults: existingDefaults,
            timing: Self.fastTiming,
            volumeConfig: Self.fastVolumeConfig,
            micAuthorization: { .authorized },
            integratesWithSystem: false
        )
        XCTAssertFalse(existing.shouldShowOnboardingOnLaunch)
        XCTAssertTrue(existing.hasCompletedOnboarding)
    }

    func testBalancedDefersWhilePlayingUpTo30MinuteHardCap() {
        let controller = makeController()
        controller.applyPreset(.balanced)
        controller.isEnabled = true
        waitUntil("engaged 48 kHz") { controller.state == .activeHighStereo }

        // Simulate a paused browser tab keeping output IO running
        hardware.setOutputRunning(true)
        controller.refreshDevices()
        waitUntil("output running reflected") { controller.selectedHeadset?.isOutputRunning == true }

        // At 15 min idle: deferred because audio output is running
        controller.evaluateIdleState(userIdleSeconds: 15 * 60, externalMicActive: false)
        XCTAssertEqual(controller.state, .activeHighStereo)

        // At 30 min idle: hard deferral cap triggers release
        controller.evaluateIdleState(userIdleSeconds: 30 * 60, externalMicActive: false)
        waitUntil("paused for idle") { controller.state == .pausedForIdleOrLock(reason: "Idle") }
        waitUntil("btfo=0 written") { self.hardware.btfoWrites.last == 0 }
    }

    func testBatterySaverWaitsForAudioPauseThenReleasesAndWakesOnMicActivity() {
        let controller = makeController()
        controller.applyPreset(.batterySaver)
        controller.isEnabled = true
        waitUntil("engaged 48 kHz") { controller.state == .activeHighStereo }

        let t0 = Date()
        controller.evaluateIdleState(now: t0, userIdleSeconds: 5, externalMicActive: true)
        XCTAssertEqual(controller.state, .activeHighStereo)

        // 16 min later with no mic use, while music is playing: defers silently
        hardware.setOutputRunning(true)
        controller.refreshDevices()
        waitUntil("output running reflected") { controller.selectedHeadset?.isOutputRunning == true }

        controller.evaluateIdleState(now: t0.addingTimeInterval(16 * 60), userIdleSeconds: 5, externalMicActive: false)
        XCTAssertEqual(controller.state, .activeHighStereo)

        // Music pauses -> drops cleanly to A2DP without cutting out mid-song
        hardware.setOutputRunning(false)
        controller.refreshDevices()
        waitUntil("paused for mic idle") { controller.state == .pausedForIdleOrLock(reason: "Mic Idle") }
        waitUntil("btfo=0 written") { self.hardware.btfoWrites.last == 0 }

        // Another app opens the mic -> wakes back up
        controller.evaluateIdleState(now: t0.addingTimeInterval(20 * 60), userIdleSeconds: 2, externalMicActive: true)
        waitUntil("re-engaged 48 kHz on mic activity") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites.last, 1)
    }

    func testOnboardingWindowInstantiatesAllStepsAndDeviceStates() {
        hardware.name = "AirPods Pro"
        let controller = makeController()
        let onboarding = OnboardingWindowController(controller: controller)
        for step in OnboardingWindowController.Step.allCases {
            onboarding.setStepForPreview(step)
            onboarding.window?.contentView?.layoutSubtreeIfNeeded()
        }

        let snapshot: (String) -> Void = { filename in
            guard let dir = ProcessInfo.processInfo.environment["AIRBAND_ONBOARDING_SNAPSHOT_DIR"],
                  !dir.isEmpty,
                  let window = onboarding.window,
                  let content = window.contentView else { return }
            let outDir = URL(fileURLWithPath: dir)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            window.appearance = NSAppearance(named: .darkAqua)
            content.layoutSubtreeIfNeeded()
            let bounds = content.bounds
            if let rep = content.bitmapImageRepForCachingDisplay(in: bounds) {
                content.cacheDisplay(in: bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: outDir.appendingPathComponent(filename))
                }
            }
        }

        for step in OnboardingWindowController.Step.allCases {
            onboarding.setStepForPreview(step)
            snapshot("step-\(step.rawValue).png")
        }

        // Exercise all live device-check states on Step 2 (waiting -> HID-blocked -> unsupported -> ready)
        onboarding.setStepForPreview(.device)

        hardware.isConnected = false
        controller.refreshDevices()
        waitUntil("headset disconnected") { controller.selectedHeadset == nil && controller.headsets.isEmpty }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        snapshot("step-1-waiting.png")

        hardware.isConnected = true
        hardware.setStereoHFPAllowed(false)
        controller.refreshDevices()
        waitUntil("headset HID blocked") { controller.selectedHeadset?.isBlockedByHID == true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        snapshot("step-1-hid-blocked.png")

        hardware.setStereoHFPAllowed(true)
        hardware.isStereoHFPSupported = false
        hardware.name = "WH-1000XM5"
        controller.refreshDevices()
        waitUntil("headset unsupported") { controller.selectedHeadset?.canUseStereoHFP == false && controller.selectedHeadset?.isBlockedByHID == false }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        snapshot("step-1-unsupported.png")

        onboarding.window?.close()
    }
}
