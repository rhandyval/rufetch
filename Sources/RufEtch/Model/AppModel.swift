import AppKit
import Combine
import Foundation
import IOKit.pwr_mgt
import RufEtchCore

@MainActor
final class AppModel: ObservableObject {
    enum Stage: Equatable {
        case ready
        case flashing
        case done(Summary)
        case failed(String)
    }

    /// What a job makes: an image written as is, an installer copied file by file, or an empty volume.
    enum Mode: Equatable {
        case image, windows, linuxISO, format
    }

    struct Summary: Equatable {
        /// SHA-256 of the written image; nil when files were copied or the drive was only formatted.
        var sha256: String?
        var bytesWritten: UInt64
        var succeeded: [String]
        var failed: [String: String]
        /// Read-back verification ran and passed (comes from the helper, not the current setting).
        var verified: Bool
        var kind: Mode = .image
        /// Size of the Linux persistence partition, 0 when there is none.
        var persistenceBytes: UInt64 = 0
        /// For format only, e.g. "USB · exFAT · MBR".
        var volumeDescription: String?
        /// Eject was requested but failed: the user must eject before unplugging.
        var needsManualEject = false
        /// Verification was requested but cancelled: the files were written and not checked.
        var verificationCancelled = false
    }

    @Published private(set) var imageURL: URL?
    @Published private(set) var imageFormat: ImageFormat?
    /// Size of the image as it would be written in DD mode, when known.
    @Published private(set) var imageSize: UInt64?
    /// Set for ISO files; `isHybrid` tells whether writing the file as-is can boot.
    @Published private(set) var isoInfo: IsoInfo?
    /// Set when the image is a Windows installer: the drive is then partitioned and the files copied.
    @Published private(set) var windowsMedia: WindowsMedia?
    /// Set for any other ISO RufEtch could read: ISO mode copies its files.
    @Published private(set) var linuxMedia: LinuxMedia?
    /// Copy the ISO's files (ISO mode) instead of writing the image as is (DD mode).
    @Published var isoMode = false {
        didSet { if isoMode, selected.count > 1 { selected = [] } }   // ISO mode writes one drive
    }
    /// Requested size of the Linux persistence partition; 0 = none. Clamped to the drive by `persistenceBytes`.
    @Published var persistenceRequest: UInt64 = 0
    /// No image: erase the drive into one empty volume.
    @Published private(set) var formatOnly = false
    @Published var formatFileSystem: VolumeFormat = .fat32
    @Published private(set) var inspectError: String?
    @Published var partitionScheme: PartitionScheme = .gpt
    @Published var volumeLabel = ""
    @Published var customization = WindowsCustomization()
    @Published var selected: Set<String> = []
    @Published private(set) var stage: Stage = .ready
    @Published private(set) var progress: ProgressSnapshot?
    @Published private(set) var failedTargets: [String: String] = [:]
    @Published private(set) var log: [String] = []
    @Published var imageError: String?
    @Published private(set) var isLoadingImage = false

    @Published var verify = UserDefaults.standard.object(forKey: "verify") as? Bool ?? true {
        didSet { UserDefaults.standard.set(verify, forKey: "verify") }
    }
    @Published var ejectOnSuccess = UserDefaults.standard.object(forKey: "ejectOnSuccess") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ejectOnSuccess, forKey: "ejectOnSuccess") }
    }
    @Published var listHardDrives = UserDefaults.standard.bool(forKey: "listHardDrives") {
        didSet { UserDefaults.standard.set(listHardDrives, forKey: "listHardDrives") }
    }

    let monitor = DriveMonitor()
    /// Set when the system disk could not be identified; every drive is then hidden and flashing is off.
    @Published var driveScanError: String?
    @Published private(set) var sawWritePhase = false
    private var systemDisks: Set<String> = []
    static let driveScanErrorText = "RufEtch could not identify the system disk, so drive selection is disabled. Try restarting the app."
    private var sourceDisks: Set<String> = []
    private var session: HelperSession?
    private var isoMount: IsoMount?
    private var isoFileSystem: IsoFileSystem?
    private var jobControl: JobControl?
    private var pendingOutcome: Stage?
    private var loadGeneration = 0
    /// `loadGeneration` when Flash! was pressed, until `startFlash` uses it.
    private var confirmingGeneration: Int?
    private let detachQueue = DispatchQueue(label: "rufetch.detach")
    /// Set by the app delegate while a quit waits for an image load to finish.
    var onLoadFinished: (() -> Void)?
    private var flashTargets: [String] = []
    private var cancelRequested = false
    private var sleepAssertion: IOPMAssertionID = 0
    private var cancellables = Set<AnyCancellable>()

    private static var helperPath: String {
        Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("rufetch-helper").path
    }

    init() {
        do { systemDisks = try SystemDisks.current() } catch { driveScanError = Self.driveScanErrorText }
        monitor.$drives.sink { [weak self] drives in
            guard let self else { return }
            let names = Set(drives.map(\.bsdName))
            self.selected = self.selected.intersection(names)
            self.objectWillChange.send()
        }.store(in: &cancellables)
    }

    // MARK: Image

    func chooseImage() {
        guard stage != .flashing else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a disk image (.iso, .img, .zip, .gz, .xz, .bz2)"
        if panel.runModal() == .OK, let url = panel.url { selectImage(url) }
    }

    func selectImage(_ url: URL) {
        guard stage != .flashing else { return }
        isLoadingImage = true
        loadGeneration += 1
        let generation = loadGeneration
        Task.detached {
            let result = Result { try Self.inspect(url) }
            await MainActor.run {
                // A newer choice superseded this one, or a flash started meanwhile.
                guard self.loadGeneration == generation, self.stage != .flashing else {
                    if case .success(let selection) = result, let mount = selection.mount {
                        self.detachQueue.async { mount.detach() }
                    }
                    if self.loadGeneration == generation { self.isLoadingImage = false }
                    self.onLoadFinished?()
                    return
                }
                self.isLoadingImage = false
                switch result {
                case .success(let selection): self.apply(selection, url: url)
                case .failure(let error): self.imageError = Self.message(for: error)
                }
                self.onLoadFinished?()
            }
        }
    }

    private struct Selection: Sendable {
        var format: ImageFormat
        var size: UInt64?
        var sourceDisks: Set<String>
        var iso: IsoInfo?
        var windows: WindowsMedia?
        var mount: IsoMount?
        var linux: LinuxMedia?
        var isoFileSystem: IsoFileSystem?
        /// Why the ISO could not be looked into (it is then offered as a plain image).
        var inspectError: String?
    }

    /// Format and size. An ISO with UDF may be a Windows installer, whose files are only in UDF: it is
    /// mounted read-only. Any other ISO is read without mounting: macOS hides a hybrid ISO's file system
    /// behind its partition map, and its cd9660 driver can hang in the kernel on Rock Ridge links.
    nonisolated private static func inspect(_ url: URL) throws -> Selection {
        let format = try ImageOpener.format(ofFileAt: url.path)
        var selection = Selection(format: format, size: try ImageOpener.open(path: url.path).uncompressedSize,
                                  sourceDisks: SystemDisks.backingDisks(ofFileAt: url.path))
        guard format == .raw, let iso = try IsoImage.inspect(path: url.path) else { return selection }
        selection.iso = iso
        if iso.hasUDF {
            if let windows = try inspectWindows(url, into: &selection) { return windows }
        }
        do {
            let fileSystem = try IsoFileSystem(path: url.path)
            selection.linux = try LinuxMedia.inspect(fileSystem)
            selection.isoFileSystem = fileSystem
        } catch {
            if selection.inspectError == nil { selection.inspectError = String(describing: error) }
        }
        return selection
    }

    /// Mounts a UDF ISO and looks for a Windows installer; returns the finished selection when it is one.
    nonisolated private static func inspectWindows(_ url: URL, into selection: inout Selection) throws -> Selection? {
        let mount: IsoMount
        do { mount = try IsoMount(isoPath: url.path) } catch {
            selection.inspectError = String(describing: error)
            return nil
        }
        let found: WindowsMedia?
        do {
            found = try WindowsMedia.inspect(root: mount.root)
        } catch let error as WindowsMediaError {
            mount.detach()
            throw error   // a Windows ISO RufEtch cannot handle yet: say so instead of offering DD mode
        } catch {
            selection.inspectError = String(describing: error)
            found = nil
        }
        guard let media = found else {
            mount.detach()
            return nil
        }
        guard media.fitsOnFAT32 else {
            mount.detach()
            throw ImageError.unsupported("this Windows image has files over 4 GB that cannot be split ("
                + media.oversizedFiles.joined(separator: ", ") + "). NTFS drives arrive in a later version.")
        }
        var result = selection
        result.windows = media
        result.mount = mount
        return result
    }

    private func apply(_ selection: Selection, url: URL) {
        detachImage()
        imageFormat = selection.format
        sourceDisks = selection.sourceDisks
        isoInfo = selection.iso
        inspectError = selection.inspectError
        isoMount = selection.mount
        windowsMedia = selection.windows
        linuxMedia = selection.linux
        isoFileSystem = selection.isoFileSystem
        formatOnly = false
        imageURL = url
        imageSize = selection.size
        if let media = selection.windows {
            partitionScheme = !media.hasUEFIBoot ? .mbr
                : (media.family == .windows11 || !media.architecture.supportsBIOS || !media.hasBIOSBoot ? .gpt : .mbr)
            volumeLabel = FAT32.label(from: media.volumeName)
            customization = Self.defaultCustomization(for: media)
            if selected.count > 1 { selected = [] }   // a Windows installer goes to one drive
        } else if let media = selection.linux {
            // A hybrid ISO boots written as is (DD), as Rufus' users expect; ISO mode is offered in Advanced.
            isoMode = selection.iso?.isHybrid == false && media.isoModeBlocker == nil
            partitionScheme = .mbr
            volumeLabel = FAT32.label(from: media.volumeLabel, fallback: "LINUX")
            persistenceRequest = 0
        }
        if stage != .flashing { stage = .ready }
    }

    /// Releases the mounted ISO, if any: on a new selection and when quitting. `hdiutil detach` can
    /// take a while, so it runs off the main thread unless the app is about to quit.
    func detachImage(waiting: Bool = false) {
        let mount = isoMount
        isoMount = nil
        windowsMedia = nil
        linuxMedia = nil
        isoFileSystem = nil
        isoMode = false
        isoInfo = nil
        inspectError = nil
        guard let mount else { return }
        if waiting {
            _ = detachQueue.sync { mount.detach() }   // also waits for queued detaches
        } else {
            detachQueue.async { mount.detach() }
        }
    }

    private func biosBootable(_ media: WindowsMedia, blockSize: Int) -> Bool {
        partitionScheme == .mbr && media.architecture.supportsBIOS && media.hasBIOSBoot && blockSize == 512
    }

    /// RufEtch's own errors describe themselves; Foundation's would print as "Error Domain=… UserInfo={…}".
    nonisolated static func message(for error: Error) -> String {
        let ns = error as NSError
        if [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain].contains(ns.domain) { return ns.localizedDescription }
        return String(describing: error)
    }

    static func defaultCustomization(for media: WindowsMedia) -> WindowsCustomization {
        var options = WindowsCustomization()
        // Rufus' defaults: only the Windows 11 requirement and online-account bypasses are on.
        options.bypassRequirements = media.family == .windows11
        options.bypassOnlineAccount = media.family == .windows11
        return options
    }

    var mode: Mode {
        if formatOnly { return .format }
        if windowsMedia != nil { return .windows }
        if isoMode, let media = linuxMedia, media.isoModeBlocker == nil { return .linuxISO }
        return .image
    }

    /// Erase the drive into one empty volume instead of writing an image.
    func chooseFormatOnly() {
        guard stage != .flashing else { return }
        loadGeneration += 1   // a pending image load is no longer wanted
        isLoadingImage = false
        detachImage()
        imageURL = nil
        imageFormat = nil
        imageSize = nil
        sourceDisks = []   // no image, so no drive holds it
        formatOnly = true
        volumeLabel = "USB"
        partitionScheme = .mbr
        // Windows' own rule: FAT32 up to 32 GB, exFAT above.
        formatFileSystem = (selectedDrives.first?.size ?? 0) > 32_000_000_000 ? .exfat : .fat32
        if selected.count > 1 { selected = [] }
    }

    /// Shown under the image when writing it as is will probably not boot.
    var imageWarning: String? {
        guard windowsMedia == nil, mode != .linuxISO, let iso = isoInfo, !iso.isHybrid else { return nil }
        if let blocker = linuxMedia?.isoModeBlocker {
            return blocker + " Written as is, it will probably not boot either."
        }
        if linuxMedia != nil {
            return "This ISO is not a hybrid image, so written as is it will probably not boot. Turn on ISO mode in Advanced."
        }
        if let err = inspectError {
            return "RufEtch could not look inside this ISO (\(err)). Written as is, it will probably not boot."
        }
        return "This ISO is not a hybrid image, so written as is it will probably not boot."
    }

    /// Bytes the drive must hold in the current mode (persistence is sized to fit the drive).
    var requiredBytes: UInt64? {
        switch mode {
        case .windows: return windowsMedia?.requiredBytes
        case .linuxISO: return linuxMedia?.requiredBytes
        case .format: return 64 << 20
        case .image: return imageSize
        }
    }

    /// Sizes the persistence slider offers for the selected drive, in whole GiB; nil when none fits.
    var persistenceRange: ClosedRange<UInt64>? {
        guard mode == .linuxISO, let media = linuxMedia, media.persistence != nil,
              let drive = selectedDrives.first else { return nil }
        let reserved = media.requiredBytes + (4 << 20)   // the files, plus alignment and GPT
        guard drive.size > reserved else { return nil }
        let most = (drive.size - reserved) / (1 << 30) * (1 << 30)
        return most >= 1 << 30 ? (1 << 30)...most : nil
    }

    /// The persistence partition that will be made: the request clamped to the drive; 0 = none.
    var persistenceBytes: UInt64 {
        guard persistenceRequest > 0, let range = persistenceRange else { return 0 }
        return min(max(persistenceRequest, range.lowerBound), range.upperBound)
    }

    /// The line under the step cards.
    var modeSummary: [String] {
        let tail = [verify ? "Verify on" : "Verify off", ejectOnSuccess ? "Eject when done" : "Keep drive attached"]
        switch mode {
        case .windows:
            guard let media = windowsMedia else { return tail }
            let bios = biosBootable(media, blockSize: selectedDrives.first?.blockSize ?? 512)
            let scheme = partitionScheme == .gpt ? "GPT · UEFI" : (bios ? "MBR · BIOS or UEFI" : "MBR · UEFI")
            return ["Windows Setup", scheme, "FAT32"] + (media.needsSplit ? ["split WIM"] : []) + tail
        case .linuxISO:
            let persistence = persistenceBytes > 0 ? ["persistence \(formatBytes(persistenceBytes))"] : []
            return ["ISO mode", partitionScheme == .gpt ? "GPT · UEFI" : "MBR · UEFI", "FAT32"] + persistence + tail
        case .format:
            return ["Format only", formatFileSystem.displayName, partitionScheme == .gpt ? "GPT" : "MBR",
                    ejectOnSuccess ? "Eject when done" : "Show in Finder when done"]
        case .image:
            return ["DD image mode"] + tail
        }
    }

    var imageName: String? { imageURL?.lastPathComponent }

    var imageFileSize: UInt64? {
        guard let path = imageURL?.path,
              let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber else { return nil }
        return size.uint64Value
    }

    // MARK: Drives

    var policy: SafetyPolicy { SafetyPolicy(allowFixedExternalDrives: listHardDrives) }

    func verdict(for drive: DriveInfo) -> TargetVerdict {
        DriveSafety.verdict(for: drive, imageSize: requiredBytes, systemDisks: systemDisks,
                            sourceDisks: sourceDisks, policy: policy)
    }

    /// Drives worth showing: system, synthesized (APFS container), internal, virtual and hidden
    /// hard drives never appear.
    var visibleDrives: [DriveInfo] {
        guard driveScanError == nil else { return [] }
        return monitor.drives.filter {
            ![.systemDisk, .synthesized, .internalDisk, .virtualDisk, .notRemovable].contains(verdict(for: $0))
        }
    }

    var selectedDrives: [DriveInfo] { visibleDrives.filter { selected.contains($0.bsdName) } }

    func toggle(_ drive: DriveInfo) {
        guard verdict(for: drive).isSelectable else { return }
        if selected.contains(drive.bsdName) {
            selected.remove(drive.bsdName)
        } else if mode != .image {
            selected = [drive.bsdName]   // installers and formatting work on one drive
        } else {
            selected.insert(drive.bsdName)
        }
    }

    var canFlash: Bool {
        driveScanError == nil && (imageURL != nil || formatOnly) && !isLoadingImage && !selectedDrives.isEmpty
            && selectedDrives.allSatisfy { verdict(for: $0).isSelectable }
            && (mode == .image || selectedDrives.count == 1)
            && stage != .flashing
    }

    var needsLargeDriveConfirmation: Bool { selectedDrives.contains { verdict(for: $0) == .large } }

    // MARK: Flashing

    /// Flash! was pressed: the dialogs that follow describe the current selection.
    func beginConfirmation() { confirmingGeneration = loadGeneration }

    func startFlash() {
        // An image opened while the dialogs were up (Open With from Finder) is not what the user confirmed:
        // stay ready and show it, so the user reviews it and presses Flash! again.
        let confirmed = confirmingGeneration
        confirmingGeneration = nil
        guard canFlash, confirmed == loadGeneration else { return }
        switch mode {
        case .windows: if let imageURL { startWindowsInstall(imagePath: imageURL.path) }
        case .linuxISO: if let imageURL { startLinuxInstall(imagePath: imageURL.path) }
        case .format: startFormat()
        case .image: if let imageURL { startImageFlash(imageURL) }
        }
    }

    private func startImageFlash(_ imageURL: URL) {
        let job = JobSpec(operation: .flashImage(path: imageURL.path), targets: selectedDrives.map(\.identity),
                          verify: verify, ejectOnSuccess: ejectOnSuccess, allowVirtualTargets: false)
        beginJob(targets: selectedDrives.map(\.bsdName))
        guard helperIsPresent() else { return }
        beginPreventingSleep()
        do {
            session = try HelperSession(
                job: job, imagePath: imageURL.path, helperPath: Self.helperPath,
                onEvent: { [weak self] event in DispatchQueue.main.async { self?.handle(event) } },
                onExit: { [weak self] status, stderr in
                    DispatchQueue.main.async { self?.helperExited(status: status, stderr: stderr) }
                })
        } catch {
            finish(.failed("Could not start the helper: \(error)"))
        }
    }

    func cancel() {
        cancelRequested = true
        session?.cancel()
        jobControl?.cancel()
    }

    private func beginJob(targets: [String]) {
        stage = .flashing
        progress = nil
        failedTargets = [:]
        sawWritePhase = false
        log = []
        pendingOutcome = nil
        cancelRequested = false
        flashTargets = targets
    }

    private func helperIsPresent() -> Bool {
        guard FileManager.default.isExecutableFile(atPath: Self.helperPath) else {
            finish(.failed("RufEtch is incomplete: rufetch-helper is missing next to the app."))
            return false
        }
        return true
    }

    private func startWindowsInstall(imagePath: String) {
        guard let media = windowsMedia, let mount = isoMount, let drive = selectedDrives.first else { return }
        let bios = biosBootable(media, blockSize: drive.blockSize)
        let plan = DrivePlan(scheme: partitionScheme, biosBootable: bios, label: FAT32.label(from: volumeLabel),
                             requiredBytes: media.requiredBytes)
        var extraFiles: [String: Data] = [:]
        if let xml = UnattendBuilder.xml(customization, architecture: media.architecture, uiLanguage: media.defaultLanguage) {
            extraFiles["autounattend.xml"] = Data(xml.utf8)
        }
        let request = InstallRequest(
            target: drive.identity, drivePlan: plan,
            copyPlan: CopyPlan(sourceRoot: mount.root, installImage: media.installImage,
                               splitInstallImage: media.needsSplit, extraFiles: extraFiles),
            verify: verify, eject: ejectOnSuccess)
        let bsdName = drive.bsdName
        runPreparedJob(drive: drive, imagePath: imagePath) { hooks, prepare in
            let result = try InstallJob(isCancelled: hooks.isCancelled, onProgress: hooks.onProgress, onLog: hooks.onLog)
                .run(request, prepareDrive: prepare)
            return Summary(sha256: nil, bytesWritten: result.bytesWritten, succeeded: [bsdName], failed: [:],
                           verified: result.verified, kind: .windows, needsManualEject: result.ejectFailed,
                           verificationCancelled: request.verify && !result.verified)
        }
    }

    private func startLinuxInstall(imagePath: String) {
        guard let media = linuxMedia, let iso = isoFileSystem, let drive = selectedDrives.first else { return }
        let label = FAT32.label(from: volumeLabel, fallback: "LINUX")
        let persistence = media.persistence.flatMap { style in
            persistenceBytes > 0 ? PersistencePlan(style: style, bytes: persistenceBytes) : nil
        }
        let plan = DrivePlan(scheme: partitionScheme, biosBootable: false, label: label,
                             requiredBytes: media.requiredBytes + (persistence?.bytes ?? 0), persistence: persistence)
        let (verify, eject) = (self.verify, ejectOnSuccess)
        let bsdName = drive.bsdName
        runPreparedJob(drive: drive, imagePath: imagePath) { hooks, prepare in
            // Reads up to 16 MiB of boot menus from the ISO, so off the main thread.
            let extraFiles = try media.patchedConfigs(iso, usbLabel: label, persistence: persistence?.style)
            let request = InstallRequest(target: drive.identity, drivePlan: plan,
                                         copyPlan: CopyPlan(source: iso, extraFiles: extraFiles),
                                         verify: verify, eject: eject)
            if !media.skippedLinks.isEmpty {
                hooks.onLog("Links FAT32 cannot hold, not copied: " + media.skippedLinks.joined(separator: ", "))
            }
            let result = try InstallJob(isCancelled: hooks.isCancelled, onProgress: hooks.onProgress, onLog: hooks.onLog)
                .run(request, prepareDrive: prepare)
            return Summary(sha256: nil, bytesWritten: result.bytesWritten, succeeded: [bsdName], failed: [:],
                           verified: result.verified, kind: .linuxISO, persistenceBytes: persistence?.bytes ?? 0,
                           needsManualEject: result.ejectFailed,
                           verificationCancelled: request.verify && !result.verified)
        }
    }

    private func startFormat() {
        guard let drive = selectedDrives.first else { return }
        let label = formatFileSystem == .fat32 ? FAT32.label(from: volumeLabel, fallback: "USB") : ExFAT.label(from: volumeLabel)
        let plan = DrivePlan(scheme: partitionScheme, biosBootable: false, label: label, requiredBytes: 64 << 20,
                             fileSystem: formatFileSystem)
        let request = FormatRequest(target: drive.identity, drivePlan: plan, verify: verify, eject: ejectOnSuccess,
                                    mountWhenDone: !ejectOnSuccess)
        let description = [label, formatFileSystem.displayName, partitionScheme == .gpt ? "GPT" : "MBR"]
            .joined(separator: " · ")
        let bsdName = drive.bsdName
        // No image: /dev/null stands in for the descriptor the helper uses for its source-drive check.
        runPreparedJob(drive: drive, imagePath: "/dev/null") { hooks, prepare in
            let result = try FormatJob(isCancelled: hooks.isCancelled, onProgress: hooks.onProgress, onLog: hooks.onLog)
                .run(request, prepareDrive: prepare)
            return Summary(sha256: nil, bytesWritten: 0, succeeded: [bsdName], failed: [:], verified: result.verified,
                           kind: .format, volumeDescription: description, needsManualEject: result.ejectFailed)
        }
    }

    /// Callbacks for a job running off the main thread.
    private struct JobHooks {
        let isCancelled: () -> Bool
        let onProgress: (ProgressSnapshot) -> Void
        let onLog: (String) -> Void
    }

    /// Runs a job that starts with the helper's prepareDrive and continues as the user (installers, format).
    private func runPreparedJob(drive: DriveInfo, imagePath: String,
                                work: @escaping (JobHooks, @escaping InstallJob.PrepareDrive) throws -> Summary) {
        beginJob(targets: [drive.bsdName])
        guard helperIsPresent() else { return }
        beginPreventingSleep()
        let control = JobControl()
        jobControl = control
        let helperPath = Self.helperPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let hooks = JobHooks(isCancelled: { control.isCancelled },
                                 onProgress: { snapshot in DispatchQueue.main.async { self?.show(snapshot) } },
                                 onLog: { line in DispatchQueue.main.async { self?.log.append(line) } })
            let prepare: InstallJob.PrepareDrive = { plan, target in
                try HelperPreparation.run(plan: plan, target: target, imagePath: imagePath,
                                          helperPath: helperPath, control: control) { event in
                    DispatchQueue.main.async { self?.showHelperEvent(event) }
                }
            }
            let outcome: Stage
            do {
                outcome = .done(try work(hooks, prepare))
            } catch is PromptCancelled {
                outcome = .ready
            } catch FlashError.cancelled {
                outcome = .failed("Cancelled. The drive is incomplete and must be written again.")
            } catch {
                outcome = .failed(Self.message(for: error))
            }
            DispatchQueue.main.async {
                self?.jobControl = nil
                self?.finish(outcome)
            }
        }
    }

    private func show(_ snapshot: ProgressSnapshot) {
        progress = snapshot
        if [.writing, .formatting, .copying].contains(snapshot.phase) { sawWritePhase = true }
    }

    private func showHelperEvent(_ event: HelperEvent) {
        switch event {
        case .progress(let snapshot): show(snapshot)
        case .log(let line), .failed(let line): log.append(line)
        case .targetFailed, .done, .prepared: break
        }
    }

    func reset() {
        stage = .ready
        progress = nil
    }

    private func handle(_ event: HelperEvent) {
        switch event {
        case .progress(let snapshot):
            show(snapshot)
        case .log(let line):
            log.append(line)
        case .targetFailed(let bsd, let message):
            failedTargets[bsd] = message
            log.append(message)
        case .done(let sha, let bytes, let failed, let verified):
            let succeeded = flashTargets.filter { !failed.contains($0) }
            pendingOutcome = .done(Summary(sha256: sha, bytesWritten: bytes, succeeded: succeeded,
                                           failed: failedTargets, verified: verified))
        case .failed(let message):
            log.append(message)
            pendingOutcome = .failed(message)
        case .prepared:
            pendingOutcome = .failed("The helper reported an unexpected result.")
        }
    }

    private func helperExited(status: Int32, stderr: String) {
        if let outcome = pendingOutcome {
            finish(outcome)
        } else if cancelRequested || HelperSession.userCancelledPrompt(stderr) {
            finish(.ready)
        } else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            finish(.failed("The helper stopped unexpectedly (\(status))." + (detail.isEmpty ? "" : " \(detail)")))
        }
    }

    private func finish(_ outcome: Stage) {
        stage = outcome
        session = nil
        endPreventingSleep()
    }

    private func beginPreventingSleep() {
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "RufEtch is flashing a drive" as CFString, &sleepAssertion)
    }

    private func endPreventingSleep() {
        if sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }
}
