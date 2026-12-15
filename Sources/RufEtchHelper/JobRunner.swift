import Foundation
import RufEtchCore

enum HelperEnvironment {
    /// `RUFETCH_TEST_MODE=1` (integration tests): skip the peer check and allow disk-image
    /// targets. Never honoured when running as root.
    static let testMode = TestMode.isEnabled(euid: geteuid(), environment: ProcessInfo.processInfo.environment)

    /// A tool shipped next to the helper (mke2fs), found through the helper's own path, never $PATH.
    static func tool(_ name: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var size = UInt32(buffer.count)
        guard _NSGetExecutablePath(&buffer, &size) == 0, let own = realPath(String(cString: buffer)) else {
            return "/nonexistent/" + name
        }
        return ((own as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
    }
}

struct ClaimedDrives {
    let drives: [DriveInfo]
    /// The same checks as before the writes, for long jobs that must notice a swapped drive.
    let recheck: (DriveIdentity) throws -> DriveInfo
}

/// Runs one JobSpec and reports everything to the app.
final class JobRunner {
    private let client: HelperClient
    private let isCancelled: () -> Bool

    init(client: HelperClient, isCancelled: @escaping () -> Bool) {
        self.client = client
        self.isCancelled = isCancelled
    }

    /// `imageFD` is the image, already opened by the app as the user; the helper never opens a
    /// user-supplied path itself. Returns the process exit status.
    func run(job: JobSpec, imageFD: Int32) -> Int32 {
        do {
            try execute(job, imageFD: imageFD)
            return 0
        } catch FlashError.cancelled {
            client.send(.failed(message: "Cancelled. The drive is incomplete and must be written again."))
            return 2
        } catch {
            client.send(.failed(message: String(describing: error)))
            return 1
        }
    }

    private func execute(_ job: JobSpec, imageFD: Int32) throws {
        switch job.operation {
        case .flashImage(let path): try flash(job, displayPath: path, imageFD: imageFD)
        case .prepareDrive(let plan): try prepare(job, plan: plan, imageFD: imageFD)
        }
    }

    private func flash(_ job: JobSpec, displayPath: String, imageFD: Int32) throws {
        // Opening /dev/fd/N duplicates the descriptor the app passed; the readers use pread.
        let image = try ImageOpener.open(path: "/dev/fd/\(imageFD)")
        client.send(.log("Image: \(displayPath)"))
        let diskGuard = DiskGuard()
        defer { diskGuard.unblockMounts() }
        let drives = try claim(job, requiredSize: image.uncompressedSize, imageFD: imageFD, diskGuard: diskGuard).drives

        var devices = try drives.map { try FileBlockDevice(path: "/dev/r\($0.bsdName)", name: $0.bsdName) }
        let engine = FlashEngine(
            isCancelled: isCancelled,
            onProgress: { [client] in client.send(.progress($0)) },
            onTargetFailed: { [client] in client.send(.targetFailed(bsdName: $0, message: $1)) })
        let result = try engine.run(image: image, devices: devices,
                                    sectorSize: drives.map(\.blockSize).max() ?? 512, verify: job.verify)
        devices.removeAll()   // close /dev/rdiskN so the disks can be ejected
        client.send(.progress(ProgressSnapshot(phase: .finishing, bytesDone: result.bytesWritten,
                                               bytesTotal: result.bytesWritten, fraction: 1,
                                               bytesPerSecond: 0, secondsRemaining: nil)))
        if job.ejectOnSuccess {
            diskGuard.unblockMounts()
            for drive in drives where result.failed[drive.bsdName] == nil {
                do {
                    try diskGuard.unmount(drive.bsdName)
                    try diskGuard.eject(drive.bsdName)
                } catch {
                    client.send(.log("Could not eject \(drive.bsdName): \(error)"))
                }
            }
        }
        client.send(.done(sha256: result.sha256, bytesWritten: result.bytesWritten,
                          failedTargets: result.failed.keys.sorted(), verified: result.verified))
    }

    /// Partitions and formats the target; the app then copies files onto it, or leaves it empty (format only).
    private func prepare(_ job: JobSpec, plan: DrivePlan, imageFD: Int32) throws {
        guard job.targets.count == 1 else { throw PrepareError.oneTargetOnly }
        // Checked before `claim`, which unmounts the user's volumes.
        if let message = plan.validationError() { throw PrepareError.invalidPlan(message) }
        let diskGuard = DiskGuard()
        defer { diskGuard.unblockMounts() }
        let context = try claim(job, requiredSize: plan.requiredBytes, imageFD: imageFD, diskGuard: diskGuard)
        let target = job.targets[0]
        let preparer = DrivePreparer(report: { [client] in client.send(.progress($0)) }, isCancelled: isCancelled,
                                     recheck: { _ = try context.recheck(target) },
                                     mke2fs: HelperEnvironment.tool("mke2fs"),
                                     blockMounts: { diskGuard.blockAlso($0) })
        // A request for the old diskNs1 (still auto-mounting when the job began) is not the one to wait for.
        diskGuard.forgetRefusals()
        let partition = try preparer.prepare(context.drives[0], plan: plan)
        // DiskArbitration probes the new volume and asks to mount it a moment after newfs, sometimes
        // twice. Keep the block on until it has asked and then gone quiet, or macOS mounts it publicly
        // after we exit. No request at all means it probed before newfs wrote anything and will not ask.
        if !diskGuard.waitForMountRequestsToSettle(of: partition, first: 5, quiet: 2, limit: 10) {
            client.send(.log("No mount request seen for \(partition)"))
        }
        client.send(.prepared(volume: partition))
    }

    /// Checks every target, blocks auto-mount, unmounts, and checks again right before writing.
    private func claim(_ job: JobSpec, requiredSize: UInt64?, imageFD: Int32, diskGuard: DiskGuard) throws -> ClaimedDrives {
        // Virtual targets are for integration tests only; a job cannot enable them by itself.
        let allowVirtual = job.allowVirtualTargets && HelperEnvironment.testMode
        // The app already asked about large drives and hard drives; the helper
        // enforces the rules that must never be broken.
        let policy = SafetyPolicy(largeDriveThreshold: .max, allowFixedExternalDrives: true,
                                  allowVirtualDrives: allowVirtual)
        let systemDisks = try SystemDisks.current()
        let sourceDisks = SystemDisks.backingDisks(ofDescriptor: imageFD)
        func check(_ target: DriveIdentity) throws -> DriveInfo {
            try diskGuard.check(target, imageSize: requiredSize, systemDisks: systemDisks,
                                sourceDisks: sourceDisks, policy: policy)
        }
        func checkAll() throws -> [DriveInfo] { try job.targets.map(check) }
        _ = try checkAll()
        diskGuard.blockMounts(job.targets)
        for target in job.targets {
            if isCancelled() { throw FlashError.cancelled }
            client.send(.log("Unmounting \(target.bsdName)"))
            try diskGuard.unmount(target.bsdName)
        }
        // Re-check after unmounting: closes the window between the first check and the writes.
        if isCancelled() { throw FlashError.cancelled }
        return ClaimedDrives(drives: try checkAll(), recheck: check)
    }
}
