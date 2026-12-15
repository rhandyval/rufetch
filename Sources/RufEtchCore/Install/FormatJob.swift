import Foundation

public enum FormatError: Error, Equatable, CustomStringConvertible {
    case checkFailed(String)

    public var description: String {
        switch self {
        case .checkFailed(let detail): return "The new volume did not check out (\(detail)). The drive may be faulty."
        }
    }
}

public struct FormatRequest: Sendable {
    public var target: DriveIdentity
    public var drivePlan: DrivePlan
    /// Mount the new volume read-only and check its file system and name.
    public var verify: Bool
    public var eject: Bool
    /// When not ejecting: mount the volume where Finder shows it.
    public var mountWhenDone: Bool

    public init(target: DriveIdentity, drivePlan: DrivePlan, verify: Bool, eject: Bool, mountWhenDone: Bool) {
        self.target = target
        self.drivePlan = drivePlan
        self.verify = verify
        self.eject = eject
        self.mountWhenDone = mountWhenDone
    }
}

public struct FormatResult: Equatable, Sendable {
    /// The new volume, e.g. "disk4s1".
    public var volume: String
    public var verified: Bool
    public var ejected: Bool
    public var ejectFailed: Bool
}

/// Format only: the helper's `prepareDrive` makes one empty volume; this process (as the user) checks
/// it, then ejects the drive or mounts the volume for Finder.
public final class FormatJob {
    private let isCancelled: () -> Bool
    private let onProgress: (ProgressSnapshot) -> Void
    private let onLog: (String) -> Void

    public init(isCancelled: @escaping () -> Bool, onProgress: @escaping (ProgressSnapshot) -> Void,
                onLog: @escaping (String) -> Void) {
        self.isCancelled = isCancelled
        self.onProgress = onProgress
        self.onLog = onLog
    }

    public func run(_ request: FormatRequest, prepareDrive: InstallJob.PrepareDrive) throws -> FormatResult {
        let volume = try prepareDrive(request.drivePlan, request.target)
        try InstallJob.checkPrepared(volume, request.target)
        var verified = false
        if request.verify && !isCancelled() {
            InstallJob.finishing(onProgress, "Checking the new volume")
            try check(volume, plan: request.drivePlan)
            verified = true
        }
        var ejected = false
        var ejectFailed = false
        if request.eject {
            InstallJob.finishing(onProgress, "Ejecting")
            (ejected, ejectFailed) = InstallJob.ejectIfUnchanged(request.target, onLog: onLog)
        } else if request.mountWhenDone {
            InstallJob.finishing(onProgress, "Mounting")
            do { try VolumeMounter.mountPublicly(volume) } catch { onLog("Could not mount \(volume): \(error)") }
        }
        return FormatResult(volume: volume, verified: verified, ejected: ejected, ejectFailed: ejectFailed)
    }

    /// macOS must mount the volume with the right file system and name (the helper's sanitised label).
    private func check(_ volume: String, plan: DrivePlan) throws {
        let mountPoint = try VolumeMounter.mountPrivately(volume, readOnly: true)
        let type = IsoMount.volumeInfo(mountPoint.path)?.fsType
        let name = try? mountPoint.resourceValues(forKeys: [.volumeNameKey]).volumeName
        try VolumeMounter.unmountReliably(mountPoint, discarding: false)
        let expectedType = plan.fileSystem == .fat32 ? "msdos" : "exfat"
        let expectedName = plan.fileSystem == .fat32 ? FAT32.label(from: plan.label) : ExFAT.label(from: plan.label)
        guard type == expectedType else {
            throw FormatError.checkFailed("macOS sees \(type ?? "no file system") instead of \(expectedType)")
        }
        guard name == expectedName else {
            throw FormatError.checkFailed("it is named \"\(name ?? "")\" instead of \"\(expectedName)\"")
        }
    }
}
