import AppKit

@main
struct LoomwallApp {
    @MainActor
    static func main() {
        CLI.runIfRequested() // exits if a command-line command was given

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
        app.run()
    }
}
