import AppKit
import SwiftUI

/// Explains why RufEtch needs Full Disk Access, opens the right page in System Settings, and watches
/// for the switch to be turned on. macOS does not let an app grant this to itself.
struct FullDiskAccessSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// Runs after the user continues with access granted.
    var onGranted: () -> Void = {}

    @State private var granted = ThisMac.hasFullDiskAccess
    @State private var openedSettings = false
    private let poll = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: granted ? "checkmark.shield.fill" : "lock.shield")
                .font(.system(size: 50))
                .foregroundStyle(granted ? AnyShapeStyle(Theme.success) : AnyShapeStyle(Theme.accent))
            Text(granted ? "Full Disk Access is on" : "Allow RufEtch to write to USB drives")
                .font(.title2.bold())
            Text("macOS only lets apps with Full Disk Access write directly to a USB drive. RufEtch uses it only for the drive you choose; it does not read your files.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !granted {
                VStack(alignment: .leading, spacing: 10) {
                    step(1, "Click **Open System Settings**.")
                    step(2, "Turn on **RufEtch**. If it is not in the list, drag the icon below into it.")
                    step(3, "When macOS asks, click **Quit & Reopen**.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 14) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                        .resizable()
                        .frame(width: 56, height: 56)
                        .onDrag { NSItemProvider(object: Bundle.main.bundleURL as NSURL) }
                        .help("Drag RufEtch into the Full Disk Access list")
                    Text("Drag RufEtch into the\nFull Disk Access list").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                if granted {
                    Button("Continue") {
                        dismiss()
                        onGranted()
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Not Now") { dismiss() }.keyboardShortcut(.cancelAction)
                    if openedSettings {
                        // Some macOS versions only apply the change after RufEtch starts again.
                        Button("Relaunch RufEtch") { ThisMac.relaunch() }
                    }
                    Button("Open System Settings") {
                        openedSettings = true
                        ThisMac.openFullDiskAccessSettings()
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28)
        .frame(width: 500)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: granted)
        .onReceive(poll) { _ in
            if !granted { granted = ThisMac.hasFullDiskAccess }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(Theme.accent))
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
