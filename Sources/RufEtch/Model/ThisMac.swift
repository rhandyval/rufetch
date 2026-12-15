import AppKit
import Carbon
import RufEtchCore

/// Facts about this Mac that the Windows customization options copy.
enum ThisMac {
    static func regionalSettings() -> WindowsRegionalSettings {
        WindowsRegionalSettings(
            timeZone: RegionalSettings.windowsTimeZone(ianaIdentifier: TimeZone.current.identifier),
            locale: RegionalSettings.windowsLocaleName(identifier: Locale.current.identifier),
            inputLocale: keyboardLayoutID().flatMap(RegionalSettings.inputLocale(forKeyboardLayout:)))
    }

    /// e.g. "com.apple.keylayout.ABC".
    static func keyboardLayoutID() -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }

    /// Writing to a USB drive's raw device needs Full Disk Access: macOS attributes the helper's access
    /// to RufEtch. Only a process with it can open the system TCC database, so that is the probe.
    static var hasFullDiskAccess: Bool {
        let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    static func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!)
    }

    /// Starts a fresh copy of RufEtch and quits this one, so a new Full Disk Access setting applies.
    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if error == nil { DispatchQueue.main.async { NSApp.terminate(nil) } }
        }
    }

    /// The short user name: the default name for a local Windows account.
    static var userName: String { NSUserName() }
}
