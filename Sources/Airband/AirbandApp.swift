import AppKit
import Darwin

@main
@MainActor
final class AirbandAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AirbandController?
    private var statusBarMenu: StatusBarMenuController?
    private var updater: Updater?
    private var onboardingWindow: OnboardingWindowController?

    static func main() {
        let app = NSApplication.shared
        let delegate = AirbandAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let ctrl = AirbandController()
        controller = ctrl
        let updater = Updater()
        self.updater = updater
        let menu = StatusBarMenuController(controller: ctrl, updater: updater)
        menu.onOpenOnboarding = { [weak self] in
            self?.presentOnboarding()
        }
        statusBarMenu = menu

        let forceOnboarding = CommandLine.arguments.contains("--onboarding")
        if forceOnboarding || ctrl.shouldShowOnboardingOnLaunch {
            presentOnboarding()
        }
    }

    private func presentOnboarding() {
        if let existing = onboardingWindow {
            existing.present()
            return
        }
        guard let controller else { return }
        let onboarding = OnboardingWindowController(controller: controller) { [weak self] in
            self?.onboardingWindow = nil
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        onboardingWindow = onboarding
        onboarding.present()
    }

    func applicationWillTerminate(_ notification: Notification) {
        onboardingWindow?.close()
        onboardingWindow = nil
        controller?.shutdownForTermination()
    }
}
