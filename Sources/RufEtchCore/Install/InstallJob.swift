import Foundation

public enum InstallError: Error, Equatable, CustomStringConvertible {
    case driveChanged

    public var description: String {
        switch self {
        case .driveChanged:
            return "The drive changed while it was being prepared (unplugged or swapped?). No files were copied."
        }
    }
}

public struct InstallRequest: Sendable {
    public var target: DriveIdentity
    public var drivePlan: DrivePlan
    public var copyPlan: CopyPlan
    public var verify: Bool
    public var eject: Bool

    public init(target: DriveIdentity, drivePlan: DrivePlan, copyPlan: CopyPlan, verify: Bool, eject: Bool) {
        self.target = target
        self.drivePlan = drivePlan
        self.copyPlan = copyPlan
        self.verify = verify
        self.eject = eject
    }
}

public struct InstallResult: Equatable, Sendable {
    public var bytesWritten: UInt64
    public var fileCount: Int
    public var verified: Bool
    /// True only when ejecting was requested and succeeded.
    public var ejected: Bool
    /// True only when ejecting was attempted and failed.
    public var ejectFailed: Bool
}

/// An installer drive (Windows Setup, or a Linux ISO in ISO mode) after the user confirmed: the
/// privileged helper partitions and formats the drive (`prepareDrive`), then this process mounts the new
/// volume privately, copies the files, re-mounts to verify them from the drive, and ejects. Everything
/// after `prepareDrive` runs as the user.
public final class InstallJob {
    /// Runs the helper's `prepareDrive` job and returns the main partition, e.g. "disk4s1".
    public typealias PrepareDrive = (DrivePlan, DriveIdentity) throws -> String

    private let isCancelled: () -> Bool
    private let onProgress: (ProgressSnapshot) -> Void
    private let onLog: (String) -> Void

    public init(isCancelled: @escaping () -> Bool, onProgress: @escaping (ProgressSnapshot) -> Void,
                onLog: @escaping (String) -> Void) {
        self.isCancelled = isCancelled
        self.onProgress = onProgress
        self.onLog = onLog
    }

    public func run(_ request: InstallRequest, prepareDrive: PrepareDrive) throws -> InstallResult {
        let volume = try prepareDrive(request.drivePlan, request.target)
        if isCancelled() { throw FlashError.cancelled }
        try Self.checkPrepared(volume, request.target)
        let writer = MediaWriter(isCancelled: isCancelled, onProgress: onProgress)
        onLog("Mounting \(volume)")
        var mountPoint = try VolumeMounter.mountPrivately(volume)
        let files: [WrittenFile]
        do {
            files = try writer.write(request.copyPlan, to: mountPoint)
        } catch {
            try? VolumeMounter.unmountReliably(mountPoint, discarding: true)
            throw error
        }
        Self.finishing(onProgress, "Writing remaining data to the drive")
        try VolumeMounter.unmountReliably(mountPoint, discarding: false)
        var verified = false
        if request.verify {
            // A fresh read-only mount reads from the drive, not from what macOS still has cached.
            mountPoint = try VolumeMounter.mountPrivately(volume, readOnly: true)
            do {
                try writer.verify(files, in: mountPoint)
                verified = true
            } catch FlashError.cancelled {
                // Everything is already on the drive; only the check was cut short.
                onLog("Verification cancelled; the files were written but not checked")
            } catch {
                try? VolumeMounter.unmountReliably(mountPoint, discarding: true)
                throw error
            }
            try VolumeMounter.unmountReliably(mountPoint, discarding: false)
        }
        var ejected = false
        var ejectFailed = false
        if request.eject, verified || !request.verify {
            Self.finishing(onProgress, "Ejecting")
            (ejected, ejectFailed) = Self.ejectIfUnchanged(request.target, onLog: onLog)
        }
        return InstallResult(bytesWritten: files.reduce(0) { $0 + $1.size }, fileCount: files.count,
                             verified: verified, ejected: ejected, ejectFailed: ejectFailed)
    }

    /// The helper has exited: make sure this is still the drive the user picked before writing to it.
    static func checkPrepared(_ volume: String, _ target: DriveIdentity) throws {
        guard volume == target.bsdName + "s1",
              DiskArbitrationReader.drive(bsdName: target.bsdName)?.identity == target else {
            throw InstallError.driveChanged
        }
    }

    /// Ejects `target` if it is still the drive that was written.
    static func ejectIfUnchanged(_ target: DriveIdentity, onLog: (String) -> Void) -> (ejected: Bool, failed: Bool) {
        guard DiskArbitrationReader.drive(bsdName: target.bsdName)?.identity == target else {
            onLog("\(target.bsdName) is no longer the drive that was written; not ejecting")
            return (false, false)
        }
        do {
            try VolumeMounter.eject(target.bsdName)
            return (true, false)
        } catch {
            onLog("Could not eject \(target.bsdName): \(error)")
            return (false, true)
        }
    }

    static func finishing(_ onProgress: (ProgressSnapshot) -> Void, _ detail: String) {
        onProgress(ProgressSnapshot(phase: .finishing, bytesDone: 0, bytesTotal: nil, fraction: 1,
                                    bytesPerSecond: 0, secondsRemaining: nil, detail: detail))
    }
}
