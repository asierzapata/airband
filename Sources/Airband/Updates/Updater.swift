import AppKit
import Foundation
import Sparkle

/// What the menu bar shows about updates. Sparkle never presents a window or
/// alert; every state here is rendered as a badge dot and a menu row instead.
enum UpdateStatus: Equatable {
    case idle
    case checking
    case upToDate
    /// Found, not yet downloaded (automatic installs are off, or the check was manual).
    case available(version: String)
    case downloading(version: String, progress: Double?)
    /// Downloaded and staged. It installs on quit, or now via "Install & Restart".
    case readyToInstall(version: String)
    case installing(version: String)
    case failed(message: String)

    var version: String? {
        switch self {
        case .available(let v), .downloading(let v, _), .readyToInstall(let v), .installing(let v):
            return v
        case .idle, .checking, .upToDate, .failed:
            return nil
        }
    }

    /// True when the menu bar icon should carry the update dot.
    var hasUpdate: Bool { version != nil }
}

/// A Sparkle user driver that never shows UI. It turns each Sparkle callback
/// into an `UpdateStatus` and holds Sparkle's reply blocks until the user picks
/// "Install & Restart" from the menu.
@MainActor
final class QuietUserDriver: NSObject, SPUUserDriver {
    private(set) var status: UpdateStatus = .idle {
        didSet {
            if status != oldValue { onStatusChange?(status) }
        }
    }

    var onStatusChange: ((UpdateStatus) -> Void)?

    /// Set when the user asked to install, so the next reply Sparkle requests
    /// (download, then relaunch) is answered with `.install` right away.
    private(set) var installWhenReady = false

    private var pendingFoundReply: ((SPUUserUpdateChoice) -> Void)?
    private var pendingFoundStage: SPUUserUpdateStage = .notDownloaded
    private var pendingReadyReply: ((SPUUserUpdateChoice) -> Void)?
    private var currentVersion: String?
    private var expectedContentLength: UInt64 = 0
    private var receivedContentLength: UInt64 = 0

    /// Answers whichever Sparkle reply is pending with `.install`.
    /// Returns false when Sparkle isn't waiting on anything.
    @discardableResult
    func requestInstall() -> Bool {
        if let reply = pendingReadyReply {
            pendingReadyReply = nil
            installWhenReady = true
            if let v = currentVersion { status = .installing(version: v) }
            reply(.install)
            return true
        }
        if let reply = pendingFoundReply {
            pendingFoundReply = nil
            installWhenReady = true
            if let v = currentVersion {
                status = pendingFoundStage == .notDownloaded
                    ? .downloading(version: v, progress: nil)
                    : .installing(version: v)
            }
            reply(.install)
            return true
        }
        return false
    }

    /// Makes the next update Sparkle finds install straight through.
    func armInstallWhenReady() {
        installWhenReady = true
    }

    // MARK: Plain-value entry points (the SPUUserDriver methods forward here; tests call these directly)

    func handleCheckStarted() {
        status = .checking
    }

    func handleUpdateFound(version: String, stage: SPUUserUpdateStage, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        currentVersion = version
        pendingFoundReply = nil
        pendingReadyReply = nil

        if installWhenReady {
            status = stage == .notDownloaded
                ? .downloading(version: version, progress: nil)
                : .installing(version: version)
            reply(.install)
            return
        }

        pendingFoundReply = reply
        pendingFoundStage = stage
        switch stage {
        case .notDownloaded:
            status = .available(version: version)
        case .downloaded, .installing:
            status = .readyToInstall(version: version)
        @unknown default:
            status = .available(version: version)
        }
    }

    func handleNotFound() {
        status = .upToDate
    }

    func handleError(_ error: Error) {
        status = .failed(message: error.localizedDescription)
    }

    func handleDownloadStarted() {
        expectedContentLength = 0
        receivedContentLength = 0
        status = .downloading(version: currentVersion ?? "", progress: nil)
    }

    func handleDownloadExpectedLength(_ length: UInt64) {
        expectedContentLength = length
        receivedContentLength = 0
    }

    func handleDownloadReceived(_ length: UInt64) {
        receivedContentLength += length
        guard expectedContentLength > 0 else { return }
        let progress = min(1, Double(receivedContentLength) / Double(expectedContentLength))
        status = .downloading(version: currentVersion ?? "", progress: progress)
    }

    func handleReadyToInstall(reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let version = currentVersion ?? ""
        if installWhenReady {
            status = .installing(version: version)
            reply(.install)
            return
        }
        pendingReadyReply = reply
        status = .readyToInstall(version: version)
    }

    func handleInstalling() {
        status = .installing(version: currentVersion ?? "")
    }

    func handleDismiss() {
        pendingFoundReply = nil
        pendingReadyReply = nil
        installWhenReady = false
        currentVersion = nil
        switch status {
        case .upToDate, .failed:
            break
        default:
            status = .idle
        }
    }

    // MARK: SPUUserDriver

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Update checks are opt-in (SUEnableAutomaticChecks is false in Info.plist), so Sparkle
        // shouldn't ask. If it does, decline quietly; the user turns checks on from the menu.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        handleCheckStarted()
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if appcastItem.isInformationOnlyUpdate {
            // Nothing to install; don't open a browser window behind the user's back.
            reply(.dismiss)
            return
        }
        handleUpdateFound(version: appcastItem.displayVersionString, stage: state.stage, reply: reply)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        handleNotFound()
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        handleError(error)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        handleDownloadStarted()
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        handleDownloadExpectedLength(expectedContentLength)
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        handleDownloadReceived(length)
    }

    func showDownloadDidStartExtractingUpdate() {}

    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        handleReadyToInstall(reply: reply)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        handleInstalling()
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {}

    func dismissUpdateInstallation() {
        handleDismiss()
    }
}

/// Catches Sparkle's silent background install path: with automatic downloads
/// on, Sparkle stages the update and asks whether we want to handle "install on
/// quit" ourselves. We say yes and keep the block for "Install & Restart".
@MainActor
final class QuietUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    var onWillInstallOnQuit: ((_ version: String, _ installNow: @escaping () -> Void) -> Void)?
    var onAbort: ((Error) -> Void)?

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        onWillInstallOnQuit?(item.displayVersionString, immediateInstallHandler)
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        onAbort?(error)
    }
}

@MainActor
final class Updater {
    var onStatusChange: ((UpdateStatus) -> Void)?

    private(set) var status: UpdateStatus = .idle {
        didSet {
            if status != oldValue {
                onStatusChange?(status)
            }
        }
    }
    /// False when Sparkle isn't available (unbundled `swift run`, missing feed URL or key, or start failed).
    private(set) var isRunning = false

    var hasUpdate: Bool { status.hasUpdate }
    var availableVersion: String? { status.version }
    /// True once `SPUUpdater` has been instantiated and started. Stays false at launch while
    /// automatic update checks are off so Sparkle doesn't allocate runtime state until needed.
    var isSparkleLoaded: Bool { sparkle != nil }

    private let driver: QuietUserDriver
    private let delegate: QuietUpdaterDelegate
    private let defaults: UserDefaults
    private let bundleSupportsSparkle: Bool
    private var sparkle: SPUUpdater?
    private var quitInstall: (version: String, installNow: () -> Void)?

    private enum Keys {
        static let automaticChecks = "SUEnableAutomaticChecks"
        static let automaticDownloads = "SUAutomaticallyUpdate"
    }

    /// - Parameter startSparkle: pass false in tests to exercise state handling without a bundle.
    init(
        driver: QuietUserDriver? = nil,
        delegate: QuietUpdaterDelegate? = nil,
        defaults: UserDefaults = .standard,
        startSparkle: Bool = true
    ) {
        let driver = driver ?? QuietUserDriver()
        let delegate = delegate ?? QuietUpdaterDelegate()
        self.driver = driver
        self.delegate = delegate
        self.defaults = defaults
        let supported = startSparkle && Self.mainBundleSupportsSparkle()
        self.bundleSupportsSparkle = supported
        self.isRunning = supported

        driver.onStatusChange = { [weak self] _ in self?.recomputeStatus() }
        delegate.onWillInstallOnQuit = { [weak self] version, installNow in
            self?.quitInstall = (version, installNow)
            self?.recomputeStatus()
        }
        delegate.onAbort = { [weak self] error in
            EventLog.shared.log("Updater aborted: \(error.localizedDescription)")
            self?.recomputeStatus()
        }

        if startSparkle && !supported {
            EventLog.shared.log("Updater disabled: not running from a bundle with SUFeedURL and SUPublicEDKey")
        }

        // Only start Sparkle eagerly when the user has opted into automatic background checks.
        if supported && defaults.bool(forKey: Keys.automaticChecks) {
            _ = ensureSparkleStarted()
        }
    }

    private static func mainBundleSupportsSparkle() -> Bool {
        let bundle = Bundle.main
        return bundle.bundleIdentifier != nil
            && bundle.object(forInfoDictionaryKey: "SUFeedURL") != nil
            && bundle.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
    }

    @discardableResult
    private func ensureSparkleStarted() -> SPUUpdater? {
        if let sparkle { return sparkle }
        guard bundleSupportsSparkle else { return nil }
        let bundle = Bundle.main
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: delegate)
        do {
            try updater.start()
            sparkle = updater
            isRunning = true
            return updater
        } catch {
            isRunning = false
            EventLog.shared.log("Updater failed to start: \(error.localizedDescription)")
            return nil
        }
    }

    var canCheckForUpdates: Bool {
        if let sparkle {
            return sparkle.canCheckForUpdates
        }
        return isRunning
    }

    /// Mirrors Sparkle's `automaticallyChecksForUpdates` (persisted by Sparkle as SUEnableAutomaticChecks).
    /// Off by default. Turning it off also turns off automatic installs.
    var checksAutomatically: Bool {
        get {
            if let sparkle { return sparkle.automaticallyChecksForUpdates }
            return isRunning && defaults.bool(forKey: Keys.automaticChecks)
        }
        set {
            guard isRunning else { return }
            if newValue {
                ensureSparkleStarted()?.automaticallyChecksForUpdates = true
            } else if let sparkle {
                sparkle.automaticallyChecksForUpdates = false
                sparkle.automaticallyDownloadsUpdates = false
            } else {
                defaults.set(false, forKey: Keys.automaticChecks)
                defaults.set(false, forKey: Keys.automaticDownloads)
            }
        }
    }

    /// Mirrors Sparkle's `automaticallyDownloadsUpdates` (persisted by Sparkle as SUAutomaticallyUpdate).
    /// Off by default. Turning it on also turns on automatic checks, which it depends on.
    var installsAutomatically: Bool {
        get {
            if let sparkle { return sparkle.automaticallyDownloadsUpdates }
            return isRunning && defaults.bool(forKey: Keys.automaticDownloads)
        }
        set {
            guard isRunning else { return }
            if newValue {
                if let sparkle = ensureSparkleStarted() {
                    sparkle.automaticallyChecksForUpdates = true
                    sparkle.automaticallyDownloadsUpdates = true
                }
            } else if let sparkle {
                sparkle.automaticallyDownloadsUpdates = false
            } else {
                defaults.set(false, forKey: Keys.automaticDownloads)
            }
        }
    }

    func checkForUpdates() {
        guard let sparkle = ensureSparkleStarted(), sparkle.canCheckForUpdates else { return }
        sparkle.checkForUpdates()
    }

    /// Installs whatever update is known about and relaunches. Never shows a window.
    func installAndRestart() {
        if let quitInstall {
            self.quitInstall = nil
            status = .installing(version: quitInstall.version)
            quitInstall.installNow()
            return
        }
        if driver.requestInstall() {
            return
        }
        // Nothing staged: run a check that installs straight through if it finds something.
        guard let sparkle = ensureSparkleStarted(), sparkle.canCheckForUpdates else { return }
        driver.armInstallWhenReady()
        sparkle.checkForUpdates()
    }

    private func recomputeStatus() {
        if let quitInstall, !driverIsAheadOfQuitInstall {
            status = .readyToInstall(version: quitInstall.version)
        } else {
            status = driver.status
        }
    }

    /// Once installation actually begins, the driver's state is the more accurate one.
    private var driverIsAheadOfQuitInstall: Bool {
        if case .installing = driver.status { return true }
        return false
    }
}
