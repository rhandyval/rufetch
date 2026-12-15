import RufEtchCore
import SwiftUI

struct DrivePickerSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Select target drives").font(.title2.bold())
            if let scanError = model.driveScanError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                    Text(scanError).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else if model.visibleDrives.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.questionmark").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("No removable drives found. Plug in a USB drive or SD card.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(model.visibleDrives) { DriveRow(drive: $0) }
                    }
                }
                .frame(minHeight: 160, maxHeight: 300)
            }
            if model.mode != .image {
                Text(model.mode == .format ? "Formatting works on one drive at a time." : "An installer is written to one drive.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("List USB hard drives", isOn: $model.listHardDrives).toggleStyle(.switch)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

private struct DriveRow: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    var body: some View {
        let verdict = model.verdict(for: drive)
        let isOn = model.selected.contains(drive.bsdName)
        Button { model.toggle(drive) } label: {
            HStack(spacing: 12) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
                Image(systemName: drive.busProtocol == "Secure Digital" ? "sdcard" : "externaldrive")
                    .font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(drive.displayName).font(.headline)
                    Text("\(formatBytes(drive.size)) · \(drive.busProtocol) · /dev/\(drive.bsdName)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !verdict.label.isEmpty {
                    let color = verdict.isSelectable ? Color.orange : Theme.danger
                    Text(verdict.label)
                        .font(.caption.bold())
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(color.opacity(0.18)))
                        .foregroundStyle(color)
                }
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 14)
                .fill(isOn ? Theme.accent.opacity(0.10) : Color.primary.opacity(0.04)))
        }
        .buttonStyle(.plain)
        .disabled(!verdict.isSelectable)
        .opacity(verdict.isSelectable ? 1 : 0.55)
    }
}
