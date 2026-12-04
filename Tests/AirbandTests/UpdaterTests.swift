import AppKit
import Sparkle
import XCTest
@testable import Airband

@MainActor
final class QuietUserDriverTests: XCTestCase {
    private var driver: QuietUserDriver!
    private var replies: [SPUUserUpdateChoice] = []

    override func setUp() async throws {
        driver = QuietUserDriver()
        replies = []
    }

    private func record() -> (SPUUserUpdateChoice) -> Void {
        { [weak self] choice in self?.replies.append(choice) }
    }

    func testScheduledFindHoldsReplyAndShowsAvailable() {
        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: record())

        XCTAssertEqual(driver.status, .available(version: "1.2.0"))
        XCTAssertTrue(driver.status.hasUpdate)
        XCTAssertTrue(replies.isEmpty, "Sparkle's reply must be held until the user chooses to install")
    }

    func testInstallFromAvailableDownloadsThenInstallsWithoutPrompting() {
        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: record())

        XCTAssertTrue(driver.requestInstall())
        XCTAssertEqual(replies, [.install])
        XCTAssertEqual(driver.status, .downloading(version: "1.2.0", progress: nil))

        driver.handleDownloadStarted()
        driver.handleDownloadExpectedLength(200)
        driver.handleDownloadReceived(50)
        XCTAssertEqual(driver.status, .downloading(version: "1.2.0", progress: 0.25))

        driver.handleReadyToInstall(reply: record())
        XCTAssertEqual(replies, [.install, .install], "ready-to-install is answered at once after the user asked")
        XCTAssertEqual(driver.status, .installing(version: "1.2.0"))
    }

    func testAlreadyDownloadedUpdateIsReadyToInstall() {
        driver.handleUpdateFound(version: "2.0.0", stage: .downloaded, reply: record())
        XCTAssertEqual(driver.status, .readyToInstall(version: "2.0.0"))
        XCTAssertTrue(replies.isEmpty)
    }

    func testDownloadedFindInstallsOnRequest() {
        driver.handleUpdateFound(version: "1.3.0", stage: .downloaded, reply: record())
        XCTAssertEqual(driver.status, .readyToInstall(version: "1.3.0"))

        XCTAssertTrue(driver.requestInstall())
        XCTAssertEqual(replies, [.install])
        XCTAssertEqual(driver.status, .installing(version: "1.3.0"))
    }

    func testReadyToInstallHoldsReplyUntilRequested() {
        driver.handleUpdateFound(version: "1.3.0", stage: .notDownloaded, reply: record())
        // Sparkle replaces the found reply with a ready reply after a background download.
        driver.handleReadyToInstall(reply: record())
        XCTAssertEqual(driver.status, .readyToInstall(version: "1.3.0"))
        XCTAssertTrue(replies.isEmpty)

        XCTAssertTrue(driver.requestInstall())
        XCTAssertEqual(replies, [.install])
        XCTAssertEqual(driver.status, .installing(version: "1.3.0"))
    }

    func testNotFoundIsUpToDateAndSurvivesDismiss() {
        driver.handleCheckStarted()
        XCTAssertEqual(driver.status, .checking)

        driver.handleNotFound()
        XCTAssertEqual(driver.status, .upToDate)
        XCTAssertFalse(driver.status.hasUpdate)

        driver.handleDismiss()
        XCTAssertEqual(driver.status, .upToDate)
    }

    func testErrorIsReportedWithoutBadge() {
        driver.handleError(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "offline"]))
        XCTAssertEqual(driver.status, .failed(message: "offline"))
        XCTAssertFalse(driver.status.hasUpdate)
    }

    func testDismissDropsPendingRepliesAndClearsBadge() {
        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: record())
        driver.handleDismiss()

        XCTAssertEqual(driver.status, .idle)
        XCTAssertFalse(driver.requestInstall(), "a dismissed session's reply must never be called")
        XCTAssertTrue(replies.isEmpty)
    }

    func testArmedInstallAnswersNextFindImmediately() {
        driver.armInstallWhenReady()
        driver.handleUpdateFound(version: "1.4.0", stage: .notDownloaded, reply: record())

        XCTAssertEqual(replies, [.install])
        XCTAssertEqual(driver.status, .downloading(version: "1.4.0", progress: nil))
    }

    func testPermissionRequestDeclinesAutomaticChecks() {
        var response: SUUpdatePermissionResponse?
        let request = SPUUpdatePermissionRequest(systemProfile: [])
        driver.show(request) { response = $0 }

        let answer = try? XCTUnwrap(response)
        XCTAssertEqual(answer?.automaticUpdateChecks, false, "update checks are opt-in")
        XCTAssertEqual(answer?.sendSystemProfile, false)
    }

    func testStatusChangesAreForwarded() {
        var seen: [UpdateStatus] = []
        driver.onStatusChange = { seen.append($0) }

        driver.handleCheckStarted()
        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: { _ in })

        XCTAssertEqual(seen, [.checking, .available(version: "1.2.0")])
    }
}

@MainActor
final class UpdaterTests: XCTestCase {
    func testUnstartedUpdaterIsIdleAndNotRunning() {
        let updater = Updater(startSparkle: false)
        XCTAssertEqual(updater.status, .idle)
        XCTAssertFalse(updater.isRunning)
        XCTAssertFalse(updater.hasUpdate)
        XCTAssertFalse(updater.canCheckForUpdates)
    }

    func testUpdatesAreOptInByDefault() {
        let updater = Updater(startSparkle: false)
        XCTAssertFalse(updater.checksAutomatically)
        XCTAssertFalse(updater.installsAutomatically)
        XCTAssertFalse(updater.isSparkleLoaded)
    }

    func testStatusChangesNotifyCallback() {
        let driver = QuietUserDriver()
        let updater = Updater(driver: driver, startSparkle: false)
        var seen: [UpdateStatus] = []
        updater.onStatusChange = { seen.append($0) }

        driver.handleCheckStarted()
        driver.handleNotFound()

        XCTAssertEqual(seen, [.checking, .upToDate])
    }

    func testBundledInfoPlistMakesUpdatesOptIn() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: plistURL) as? [String: Any])
        XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, false)
        XCTAssertEqual(plist["SUAutomaticallyUpdate"] as? Bool, false)
        XCTAssertEqual(plist["SUEnableInstallerLauncherService"] as? Bool, true)
        XCTAssertEqual(plist["SUEnableDownloaderService"] as? Bool, true)
        XCTAssertNil(plist["NSBluetoothAlwaysUsageDescription"])

        let entitlementsURL = plistURL.deletingLastPathComponent().appendingPathComponent("Airband.entitlements")
        let entitlements = try XCTUnwrap(NSDictionary(contentsOf: entitlementsURL) as? [String: Any])
        XCTAssertEqual(entitlements["com.apple.security.app-sandbox"] as? Bool, true)
        XCTAssertEqual(entitlements["com.apple.security.device.audio-input"] as? Bool, true)
        XCTAssertNil(entitlements["com.apple.security.network.client"])
        XCTAssertNil(entitlements["com.apple.security.device.bluetooth"])
    }

    func testMirrorsDriverStatus() {
        let driver = QuietUserDriver()
        let updater = Updater(driver: driver, startSparkle: false)

        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: { _ in })

        XCTAssertEqual(updater.status, .available(version: "1.2.0"))
        XCTAssertTrue(updater.hasUpdate)
        XCTAssertEqual(updater.availableVersion, "1.2.0")
    }

    func testSilentBackgroundInstallShowsReadyAndInstallsOnRequest() {
        let delegate = QuietUpdaterDelegate()
        let updater = Updater(delegate: delegate, startSparkle: false)
        var installed = false

        delegate.onWillInstallOnQuit?("1.5.0", { installed = true })
        XCTAssertEqual(updater.status, .readyToInstall(version: "1.5.0"))
        XCTAssertTrue(updater.hasUpdate)

        updater.installAndRestart()
        XCTAssertTrue(installed)
        XCTAssertEqual(updater.status, .installing(version: "1.5.0"))
    }

    func testInstallAndRestartAnswersPendingDriverReply() {
        let driver = QuietUserDriver()
        let updater = Updater(driver: driver, startSparkle: false)
        var choices: [SPUUserUpdateChoice] = []

        driver.handleUpdateFound(version: "1.2.0", stage: .downloaded, reply: { choices.append($0) })
        updater.installAndRestart()

        XCTAssertEqual(choices, [.install])
        XCTAssertEqual(updater.status, .installing(version: "1.2.0"))
    }

    func testUpdateDotKeepsSizeAndTemplate() throws {
        let symbol = try XCTUnwrap(
            NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        )
        let badged = MenuBarIcon.withUpdateDot(symbol)
        XCTAssertEqual(badged.size, symbol.size)
        XCTAssertTrue(badged.isTemplate)
    }
}
