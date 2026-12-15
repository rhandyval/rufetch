import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel? { didSet { openPendingImage() } }
    /// An image opened before the window (and so the model) existed.
    private var pendingImage: URL?

    /// Finder "Open With", drops on the Dock icon, `open -a RufEtch.app image.iso`.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.isFileURL }) else { return }
        pendingImage = url
        openPendingImage()
    }

    private func openPendingImage() {
        guard let model, let url = pendingImage else { return }
        pendingImage = nil
        guard model.stage != .flashing else { NSSound.beep(); return }
        model.selectImage(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        // Needed when started outside an .app bundle (e.g. `swift run RufEtch`).
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { model?.stage != .flashing }

    func applicationWillTerminate(_ notification: Notification) {
        model?.detachImage(waiting: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if model.stage != .flashing {
            guard model.isLoadingImage else { return .terminateNow }
            // Let the load finish so its mount is released before quitting.
            var replied = false
            let reply = {
                guard !replied else { return }
                replied = true
                model.onLoadFinished = nil
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            model.onLoadFinished = reply
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { reply() }
            return .terminateLater
        }
        let alert = NSAlert()
        alert.messageText = "Flashing is in progress"
        alert.informativeText = "Quitting now could leave the drive unusable. Wait for the flash to finish, or cancel it first."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return .terminateCancel
    }
}

@main
struct RufEtchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("RufEtch", id: "main") {
            MainView()
                .environmentObject(model)
                .onAppear { delegate.model = model }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Image…") { model.chooseImage() }.keyboardShortcut("o").disabled(model.stage == .flashing)
            }
        }
    }
}
