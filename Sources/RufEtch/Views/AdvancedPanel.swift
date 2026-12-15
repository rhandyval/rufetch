import RufEtchCore
import SwiftUI

/// Slide-over with options. Later stages add Rufus sections here.
struct AdvancedPanel: View {
    @EnvironmentObject private var model: AppModel
    @Binding var isPresented: Bool

    var body: some View {
        // Scrolls: with the Linux or format sections the panel can be taller than the window.
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Advanced").font(.title2.bold())
                    Spacer()
                    Button { isPresented = false } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                if let media = model.windowsMedia { windowsSection(media) }
                if let media = model.linuxMedia { linuxSection(media) }
                if model.formatOnly { formatSection }
                section("Write Options") {
                    Toggle("Verify after writing", isOn: $model.verify)
                    Toggle(model.formatOnly ? "Eject when finished (otherwise show it in Finder)" : "Eject when finished",
                           isOn: $model.ejectOnSuccess)
                }
                section("Drive Properties") {
                    Toggle("List USB hard drives", isOn: $model.listHardDrives)
                }
            }
            .padding(24)
        }
        .toggleStyle(.switch)
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .background(.ultraThickMaterial)
        // A Divider outside a stack is horizontal; this is the panel's vertical left edge.
        .overlay(alignment: .leading) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
    }

    private func windowsSection(_ media: WindowsMedia) -> some View {
        section("Windows Setup") {
            Picker("Partition scheme", selection: $model.partitionScheme) {
                if media.hasUEFIBoot {   // no UEFI loader on the image: GPT would not boot
                    Text("GPT — UEFI (most PCs from 2012 on)").tag(PartitionScheme.gpt)
                }
                Text(media.architecture.supportsBIOS ? "MBR — BIOS or UEFI (older PCs)" : "MBR — UEFI")
                    .tag(PartitionScheme.mbr)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            labelField(written: FAT32.label(from: model.volumeLabel))
            Text("FAT32" + (media.needsSplit ? " · install.wim is split into parts under 4 GB" : ""))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func linuxSection(_ media: LinuxMedia) -> some View {
        section("Linux ISO") {
            Picker("Write mode", selection: $model.isoMode) {
                Text(model.isoInfo?.isHybrid == true ? "DD image — write the ISO as is (recommended)"
                                                     : "DD image — write the ISO as is").tag(false)
                Text("ISO mode — copy its files to FAT32").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(media.isoModeBlocker != nil)
            if let blocker = media.isoModeBlocker {
                Text(blocker).font(.caption).foregroundStyle(.orange)
            } else if model.mode == .linuxISO {
                Picker("Partition scheme", selection: $model.partitionScheme) {
                    Text("MBR — UEFI").tag(PartitionScheme.mbr)
                    Text("GPT — UEFI").tag(PartitionScheme.gpt)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                labelField(written: FAT32.label(from: model.volumeLabel, fallback: "LINUX"))
                Text("Starts on UEFI PCs. Starting older BIOS PCs in ISO mode arrives in a later version.")
                    .font(.caption).foregroundStyle(.secondary)
                if let style = media.persistence { persistenceControls(style) }
            }
        }
    }

    @ViewBuilder
    private func persistenceControls(_ style: PersistencePlan.Style) -> some View {
        Toggle("Persistent storage", isOn: Binding(get: { model.persistenceRequest > 0 },
                                                   set: { model.persistenceRequest = $0 ? 4 << 30 : 0 }))
            .disabled(model.persistenceRange == nil)
        if let range = model.persistenceRange {
            if model.persistenceRequest > 0 {
                if range.lowerBound < range.upperBound {
                    Slider(value: Binding(get: { Double(model.persistenceBytes >> 30) },
                                          set: { model.persistenceRequest = UInt64($0.rounded()) << 30 }),
                           in: Double(range.lowerBound >> 30)...Double(range.upperBound >> 30), step: 1)
                }
                Text("\(formatBytes(model.persistenceBytes)) for files and settings, kept between restarts "
                     + "(ext4 partition “\(PersistencePlan(style: style, bytes: 0).label)”).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text(model.selectedDrives.isEmpty ? "Select a drive to choose a size." : "This drive has no room left for persistence.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var formatSection: some View {
        section("Format Options") {
            Picker("File system", selection: $model.formatFileSystem) {
                ForEach(VolumeFormat.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Picker("Partition scheme", selection: $model.partitionScheme) {
                Text("MBR (works almost everywhere)").tag(PartitionScheme.mbr)
                Text("GPT").tag(PartitionScheme.gpt)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            labelField(written: model.formatFileSystem == .fat32 ? FAT32.label(from: model.volumeLabel, fallback: "USB")
                                                                 : ExFAT.label(from: model.volumeLabel))
            Text(model.formatFileSystem == .fat32
                 ? "FAT32 works with nearly every computer, TV and car stereo; files must be under 4 GB."
                 : "exFAT holds files over 4 GB; Macs and Windows PCs read it, some older devices do not.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func labelField(written: String) -> some View {
        LabeledContent("Volume label") {
            TextField("", text: $model.volumeLabel).frame(width: 140)
        }
        if written != model.volumeLabel {
            Text("Will be written as “\(written)”").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption.bold()).foregroundStyle(.secondary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.04)))
    }
}
