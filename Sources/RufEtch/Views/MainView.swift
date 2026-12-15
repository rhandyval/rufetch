import RufEtchCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showDrives = false
    @State private var showAdvanced = false
    @State private var confirmErase = false
    @State private var showFullDiskAccess = false
    @State private var hasFullDiskAccess = ThisMac.hasFullDiskAccess
    @State private var showCustomization = false
    @State private var confirmLarge = false
    @State private var dropTargeted = false

    var body: some View {
        ZStack(alignment: .trailing) {
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            VStack(spacing: 26) {
                header
                if !hasFullDiskAccess && model.stage == .ready { accessBanner }
                Spacer(minLength: 0)
                if model.stage == .ready {
                    steps.transition(.opacity.combined(with: .scale(scale: 0.97)))
                } else {
                    FlashStatusView().transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                Spacer(minLength: 0)
                if model.stage == .ready { summary }
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 26)
            if showAdvanced {
                AdvancedPanel(isPresented: $showAdvanced)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(minWidth: 880, minHeight: 540)
        .tint(Theme.accent)
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.stage)
        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: showAdvanced)
        .onChange(of: model.stage) { stage in
            if stage == .flashing { showAdvanced = false }
        }
        .alert("Can't use this image", isPresented: Binding(
            get: { model.imageError != nil }, set: { if !$0 { model.imageError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.imageError ?? "")
        }
        .sheet(isPresented: $showDrives) { DrivePickerSheet().environmentObject(model) }
        .sheet(isPresented: $showFullDiskAccess, onDismiss: { hasFullDiskAccess = ThisMac.hasFullDiskAccess }) {
            FullDiskAccessSheet { DispatchQueue.main.async { beginFlash() } }
        }
        .onAppear {
            // Like other Mac apps that need it: ask up front rather than fail at the first flash.
            if !hasFullDiskAccess { showFullDiskAccess = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasFullDiskAccess = ThisMac.hasFullDiskAccess
        }
        .sheet(isPresented: $showCustomization) {
            WindowsCustomizationSheet { DispatchQueue.main.async { confirmErase = true } }
                .environmentObject(model)
        }
        .alert(eraseTitle, isPresented: $confirmErase) {
            Button(model.mode == .format ? "Erase and Format" : "Erase and Flash", role: .destructive) {
                if model.needsLargeDriveConfirmation {
                    DispatchQueue.main.async { confirmLarge = true }
                } else { model.startFlash() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All data on the selected \(model.selectedDrives.count > 1 ? "drives" : "drive") will be permanently erased.")
        }
        .alert("This is a large drive", isPresented: $confirmLarge) {
            Button("I'm sure, flash it", role: .destructive) { model.startFlash() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Drives larger than 128 GB are often backup or data disks. Make sure this is the drive you want to erase.")
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard model.stage != .flashing, let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { model.selectImage(url) } }
            }
            return true
        }
    }

    private var header: some View {
        HStack {
            HStack(spacing: 10) {
                LogoMarkView()
                    .padding(5)
                    .frame(width: 32, height: 32)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text("RufEtch").font(.system(size: 24, weight: .bold, design: .rounded))
            }
            Spacer()
            Button { showAdvanced.toggle() } label: { Label("Advanced", systemImage: "slider.horizontal.3") }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(model.stage != .ready)
        }
    }

    private var steps: some View {
        HStack(spacing: 18) {
            StepCard(number: 1, title: "Image", symbol: "opticaldisc", done: model.imageURL != nil || model.formatOnly) {
                if model.isLoadingImage {
                    ProgressView().controlSize(.small)
                } else if model.formatOnly {
                    Text("No image").font(.headline)
                    Text("Erase the drive into one empty \(model.formatFileSystem.displayName) volume")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Choose an image instead") { model.chooseImage() }.buttonStyle(.link)
                } else if let name = model.imageName {
                    Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(imageDetail).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).lineLimit(3)
                    if let warning = model.imageWarning {
                        Text(warning).font(.caption2).foregroundStyle(.orange)
                            .multilineTextAlignment(.center).lineLimit(4)
                    }
                    Button("Change") { model.chooseImage() }.buttonStyle(.link)
                } else {
                    Text("or drop an image here").font(.caption).foregroundStyle(.secondary)
                    Button("Select image") { model.chooseImage() }.buttonStyle(PrimaryButtonStyle())
                    Button("Format a drive without an image") { model.chooseFormatOnly() }
                        .buttonStyle(.link).font(.caption)
                }
            }
            arrow
            StepCard(number: 2, title: "Drive", symbol: "externaldrive", done: !model.selectedDrives.isEmpty) {
                let chosen = model.selectedDrives
                if let first = chosen.first {
                    Text(chosen.count == 1 ? first.displayName : "\(chosen.count) drives").font(.headline).lineLimit(1)
                    Text(chosen.count == 1 ? formatBytes(first.size) : chosen.map(\.bsdName).joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Change") { showDrives = true }.buttonStyle(.link)
                } else {
                    Text(model.driveScanError ?? (model.visibleDrives.isEmpty ? "Plug in a USB drive" : "\(model.visibleDrives.count) available"))
                        .font(.caption).foregroundStyle(model.driveScanError == nil ? Color.secondary : Color.orange)
                        .multilineTextAlignment(.center)
                    Button("Select drive") { showDrives = true }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(model.visibleDrives.isEmpty)
                }
            }
            arrow
            StepCard(number: 3, title: "Flash", symbol: "bolt.fill", done: false) {
                Text(model.canFlash ? (model.mode == .format ? "Ready to format" : "Ready to flash") : "Select an image and a drive")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(model.mode == .format ? "Format!" : "Flash!") {
                    hasFullDiskAccess = ThisMac.hasFullDiskAccess
                    if hasFullDiskAccess { beginFlash() } else { showFullDiskAccess = true }
                }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!model.canFlash)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 26)
                .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .padding(-10)
                .opacity(dropTargeted ? 1 : 0))
    }

    /// Flash! continues here once Full Disk Access is known to be on.
    private func beginFlash() {
        guard model.canFlash else { return }
        model.beginConfirmation()
        if model.windowsMedia != nil { showCustomization = true } else { confirmErase = true }
    }

    private var accessBanner: some View {
        Button { showFullDiskAccess = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield").foregroundStyle(.orange)
                Text("RufEtch needs Full Disk Access to write to USB drives.")
                Text("Set Up…").fontWeight(.semibold).foregroundStyle(Theme.accent)
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Capsule().fill(Color.orange.opacity(0.12)))
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.35)))
        }
        .buttonStyle(.plain)
    }

    private var arrow: some View {
        Image(systemName: "chevron.right").font(.system(size: 18, weight: .semibold)).foregroundStyle(.tertiary)
    }

    private var imageDetail: String {
        if let media = model.windowsMedia {
            let editions = media.editions.count == 1 ? "1 edition" : "\(media.editions.count) editions"
            return [media.displayName, media.architecture.rawValue, media.editions.isEmpty ? nil : editions,
                    formatBytes(media.totalBytes)].compactMap { $0 }.joined(separator: " · ")
        }
        if let media = model.linuxMedia {
            return [media.displayName, model.isoInfo?.isHybrid == true ? "hybrid ISO" : "ISO",
                    model.imageFileSize.map(formatBytes)].compactMap { $0 }.joined(separator: " · ")
        }
        return [model.imageFormat.map(formatLabel), model.imageFileSize.map(formatBytes)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var summary: some View {
        Button { showAdvanced = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                Text(model.modeSummary.joined(separator: " · "))
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private var eraseTitle: String {
        "Erase " + model.selectedDrives.map { "\($0.displayName) (\(formatBytes($0.size)))" }.joined(separator: ", ") + "?"
    }
}
