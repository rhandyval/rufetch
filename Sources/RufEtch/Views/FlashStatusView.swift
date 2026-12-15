import RufEtchCore
import SwiftUI

/// Progress, success and failure screens that replace the step cards.
struct FlashStatusView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 18) {
            switch model.stage {
            case .flashing: flashing
            case .done(let summary): done(summary)
            case .failed(let message): failed(message)
            case .ready: EmptyView()
            }
        }
        .frame(maxWidth: 560)
        .padding(32)
        .card()
    }

    private var flashing: some View {
        let p = model.progress
        return VStack(spacing: 18) {
            ProgressRing(fraction: p?.fraction ?? 0).frame(width: 150, height: 150)
            Text(phaseTitle(p?.phase)).font(.title2.bold())
            if let detail = p?.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            HStack(spacing: 28) {
                stat("Speed", p.flatMap { $0.bytesPerSecond > 0 ? "\(formatBytes(UInt64($0.bytesPerSecond)))/s" : nil } ?? "—")
                stat("Remaining", p?.secondsRemaining.map(formatDuration) ?? "—")
                stat("Done", p.flatMap { $0.bytesDone > 0 ? formatBytes($0.bytesDone) : nil } ?? "—")
            }
            failures(model.failedTargets)
            Button("Cancel", role: .cancel) { model.cancel() }.buttonStyle(.bordered).controlSize(.large)
        }
    }

    private func done(_ s: AppModel.Summary) -> some View {
        VStack(spacing: 14) {
            Image(systemName: s.failed.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(s.failed.isEmpty ? Theme.success : .orange)
            Text(s.failed.isEmpty ? doneTitle(s) : "Finished with problems")
                .font(.title.bold())
            Text(doneMessage(s))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if s.verificationCancelled {
                Text("Verification was cancelled: the files were written but not checked, and the drive was not ejected.")
                    .font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            if s.needsManualEject {
                Text("RufEtch could not eject the drive. The files are written; eject it in Disk Utility before unplugging it.")
                    .font(.callout.bold()).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            failures(s.failed)
            if let sha256 = s.sha256 {
                VStack(spacing: 4) {
                    Text("SHA-256 of written data").font(.caption.bold()).foregroundStyle(.secondary)
                    Text(sha256).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .multilineTextAlignment(.center)
                }
            }
            Button("Flash another") { model.reset() }.buttonStyle(PrimaryButtonStyle())
        }
    }

    private func doneTitle(_ s: AppModel.Summary) -> String {
        switch s.kind {
        case .image: return "Flash complete!"
        case .windows: return "Windows USB ready!"
        case .linuxISO: return "Linux USB ready!"
        case .format: return "Drive formatted!"
        }
    }

    private func doneMessage(_ s: AppModel.Summary) -> String {
        let checked = s.verified ? " and verified" : ""
        switch s.kind {
        case .image:
            return "\(formatBytes(s.bytesWritten)) written to \(s.succeeded.count) drive\(s.succeeded.count == 1 ? "" : "s")\(checked)."
        case .windows:
            return "\(formatBytes(s.bytesWritten)) copied\(checked). Start the PC from this drive to install Windows."
        case .linuxISO:
            let persistence = s.persistenceBytes > 0
                ? " Changes you make in the live system are kept in \(formatBytes(s.persistenceBytes)) of persistent storage." : ""
            return "\(formatBytes(s.bytesWritten)) copied\(checked). Start a UEFI PC from this drive.\(persistence)"
        case .format:
            return (s.volumeDescription.map { "\($0). " } ?? "") + (s.verified ? "The new volume checked out." : "")
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 14) {
            let cancelled = message.hasPrefix("Cancelled")
            Image(systemName: cancelled ? "xmark.circle" : "xmark.octagon.fill").font(.system(size: 64))
                .foregroundStyle(cancelled ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.danger))
            Text(cancelled ? "Flashing cancelled" : "Flashing failed").font(.title.bold())
            ScrollView {
                Text(message).multilineTextAlignment(.center).textSelection(.enabled).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }.frame(maxHeight: 160)
            if !cancelled && model.sawWritePhase {
                Text("The drive may be incomplete. Flash it again or format it before use.")
                    .font(.callout.bold()).foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            if !model.log.isEmpty {
                DisclosureGroup("Details") {
                    ScrollView {
                        Text(model.log.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 160)
                }
            }
            if message.contains("Full Disk Access") {
                Button("Open Full Disk Access Settings") { ThisMac.openFullDiskAccessSettings() }.buttonStyle(.bordered)
            }
            Button("Back") { model.reset() }.buttonStyle(PrimaryButtonStyle())
        }
    }

    @ViewBuilder
    private func failures(_ items: [String: String]) -> some View {
        ForEach(items.sorted { $0.key < $1.key }, id: \.key) { name, reason in
            // Device errors already start with the BSD name; others (e.g. a verify mismatch) don't.
            Label(reason.hasPrefix("\(name):") ? reason : "\(name): \(reason)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func phaseTitle(_ phase: FlashPhase?) -> String {
        switch phase {
        case nil: return "Waiting for permission…"
        case .preparing: return "Preparing…"
        case .formatting: return "Formatting the drive…"
        case .writing: return "Flashing…"
        case .copying: return "Copying files…"
        case .verifying: return "Verifying…"
        case .finishing: return "Finishing…"
        }
    }
}

struct ProgressRing: View {
    var fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.08), lineWidth: 12)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.4), value: fraction)
            Text("\(Int(fraction * 100))%")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
    }
}
