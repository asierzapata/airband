import AppKit

@main
@MainActor
final class AirbandAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AirbandController?
    private var statusBarMenu: StatusBarMenuController?
    private var updater: Updater?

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
        statusBarMenu = StatusBarMenuController(controller: ctrl, updater: updater)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdownForTermination()
    }
}
