import DiskArbitration
import Foundation
import RufEtchCore

enum GuardError: Error, CustomStringConvertible {
    case missing(String)
    case changed(String)
    case refused(String, TargetVerdict)
    case diskArbitration(String, String)
    case unsupportedBlockSize(String, Int)

    var description: String {
        switch self {
        case .missing(let bsd): return "\(bsd): the drive is no longer connected."
        case .changed(let bsd):
            return "\(bsd): the drive changed since it was selected (unplugged or swapped?). Select it again."
        case .refused(let bsd, let verdict): return "\(bsd): refusing to write (\(verdict.label))."
        case .diskArbitration(let bsd, let message): return "\(bsd): \(message)"
        case .unsupportedBlockSize(let bsd, let size):
            return "\(bsd): refusing to write (unsupported block size of \(size) bytes)."
        }
    }
}

/// DiskArbitration access for the helper: identity re-checks, unmount,
/// blocking auto-mount while writing, and eject.
final class DiskGuard {
    static let unmountTimeout: TimeInterval = 60

    private let session: DASession
    private let queue = DispatchQueue(label: "rufetch.diskguard")
    private let lock = NSLock()
    private var blocked = MountBlocklist()
    private var approvalRegistered = false
    /// When each BSD name's mount was last refused.
    private var lastRefusal: [String: Date] = [:]
    private let refusalCondition = NSCondition()

    init() {
        session = DASessionCreate(kCFAllocatorDefault)!
        DASessionSetDispatchQueue(session, queue)
    }

    /// Re-reads the drive and refuses if it changed or is unsafe to write.
    func check(_ target: DriveIdentity, imageSize: UInt64?, systemDisks: Set<String>,
               sourceDisks: Set<String>, policy: SafetyPolicy) throws -> DriveInfo {
        var found = DiskArbitrationReader.drive(bsdName: target.bsdName)
        // DiskArbitration can answer empty for a moment on a busy Mac; a drive that is really gone stays gone.
        for _ in 0..<10 where found == nil {
            Thread.sleep(forTimeInterval: 0.2)
            found = DiskArbitrationReader.drive(bsdName: target.bsdName)
        }
        guard let drive = found else { throw GuardError.missing(target.bsdName) }
        guard drive.identity == target else { throw GuardError.changed(target.bsdName) }
        let verdict = DriveSafety.verdict(for: drive, imageSize: imageSize, systemDisks: systemDisks,
                                          sourceDisks: sourceDisks, policy: policy)
        guard verdict.isSelectable else { throw GuardError.refused(target.bsdName, verdict) }
        // FlashEngine writes in fixed chunks that must be a whole number of blocks.
        guard FlashEngine.isValidSectorSize(drive.blockSize) else {
            throw GuardError.unsupportedBlockSize(target.bsdName, drive.blockSize)
        }
        return drive
    }

    /// Unmounts every volume on the disk, including those of an APFS container synthesized from
    /// it: `DADiskUnmount(whole | force)` reports success but leaves those mounted, and opening
    /// `/dev/rdiskN` then fails with EBUSY. `diskutil unmountDisk` handles them.
    func unmount(_ bsdName: String) throws {
        let outcome: Subprocess.Outcome
        do {
            outcome = try Subprocess.run("/usr/sbin/diskutil", ["unmountDisk", "force", "/dev/\(bsdName)"],
                                         timeout: Self.unmountTimeout)
        } catch {
            throw GuardError.diskArbitration(bsdName, "could not run diskutil: \(error)")
        }
        switch outcome {
        case .exited(status: 0, _, _):
            return
        case .exited(let status, let stdout, let stderr):
            let text = Subprocess.combined(stdout: stdout, stderr: stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GuardError.diskArbitration(bsdName, text.isEmpty ? "diskutil could not unmount the drive (\(status))" : text)
        case .timedOut:
            throw GuardError.diskArbitration(bsdName, "timed out unmounting the drive")
        }
    }

    func eject(_ bsdName: String) throws {
        try perform(bsdName) { disk, context in
            DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), completionCallback, context)
        }
    }

    /// Denies auto-mount of anything on these drives' devices (their partitions and the volumes of
    /// containers synthesized from them) until `unblockMounts()`.
    func blockMounts(_ targets: [DriveIdentity]) {
        lock.lock()
        blocked = MountBlocklist(targets: targets)
        let register = !approvalRegistered
        approvalRegistered = true
        lock.unlock()
        if register {
            DARegisterDiskMountApprovalCallback(session, nil, mountApprovalCallback, approvalContext)
        }
    }

    func unblockMounts() {
        lock.lock()
        blocked = MountBlocklist()
        let unregister = approvalRegistered
        approvalRegistered = false
        lock.unlock()
        if unregister {
            DAUnregisterCallback(session, unsafeBitCast(mountApprovalCallback, to: UnsafeMutableRawPointer.self),
                                         approvalContext)
        }
    }

    /// Adds a disk to the blocked ones while the block is active.
    func blockAlso(_ bsdName: String) {
        lock.lock()
        blocked.add(wholeDisk: bsdName)
        lock.unlock()
    }

    private var approvalContext: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    fileprivate func isBlocked(_ description: [String: Any]) -> Bool {
        lock.lock()
        let result = blocked.blocks(description)
        lock.unlock()
        if result, let bsd = description[kDADiskDescriptionMediaBSDNameKey as String] as? String {
            refusalCondition.lock()
            lastRefusal[bsd] = Date()
            refusalCondition.broadcast()
            refusalCondition.unlock()
        }
        return result
    }

    /// Forgets refusals so far: requests for a drive's old volumes must not count as the new one's.
    func forgetRefusals() {
        refusalCondition.lock()
        lastRefusal.removeAll()
        refusalCondition.unlock()
    }

    /// Waits until DiskArbitration has asked to mount `bsdName` (and been refused), then until it has
    /// stayed quiet for `quiet` seconds: after a refusal it may probe the volume again and ask once more,
    /// and a request arriving after the helper exits is approved, mounting the volume publicly.
    /// Returns false when no request came within `first` seconds (it probed before newfs wrote anything).
    func waitForMountRequestsToSettle(of bsdName: String, first: TimeInterval, quiet: TimeInterval,
                                      limit: TimeInterval) -> Bool {
        let start = Date()
        refusalCondition.lock(); defer { refusalCondition.unlock() }
        while lastRefusal[bsdName] == nil {
            if !refusalCondition.wait(until: start.addingTimeInterval(first)) { return lastRefusal[bsdName] != nil }
        }
        while let last = lastRefusal[bsdName] {
            let until = min(last.addingTimeInterval(quiet), start.addingTimeInterval(limit))
            if Date() >= until { break }
            _ = refusalCondition.wait(until: until)
        }
        return true
    }

    private func perform(_ bsdName: String, _ action: (DADisk, UnsafeMutableRawPointer) -> Void) throws {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else {
            throw GuardError.missing(bsdName)
        }
        let completion = Completion()
        let context = Unmanaged.passRetained(completion).toOpaque()
        action(disk, context)
        guard completion.semaphore.wait(timeout: .now() + 60) == .success else {
            // Leak `completion` on purpose: the callback may still fire later.
            throw GuardError.diskArbitration(bsdName, "timed out waiting for macOS")
        }
        Unmanaged<Completion>.fromOpaque(context).release()
        if let error = completion.error { throw GuardError.diskArbitration(bsdName, error) }
    }
}

private final class Completion {
    let semaphore = DispatchSemaphore(value: 0)
    var error: String?
}

private let completionCallback: DADiskUnmountCallback = { _, dissenter, context in
    let completion = Unmanaged<Completion>.fromOpaque(context!).takeUnretainedValue()
    if let dissenter {
        let status = DADissenterGetStatus(dissenter)
        if status != Int32(truncatingIfNeeded: kDAReturnNotMounted) {
            let text = DADissenterGetStatusString(dissenter).map { $0 as String }
            completion.error = text ?? String(format: "macOS refused (0x%08x)", UInt32(bitPattern: status))
        }
    }
    completion.semaphore.signal()
}

private let mountApprovalCallback: DADiskMountApprovalCallback = { disk, context in
    let diskGuard = Unmanaged<DiskGuard>.fromOpaque(context!).takeUnretainedValue()
    guard let description = DADiskCopyDescription(disk) as? [String: Any],
          diskGuard.isBlocked(description) else { return nil }
    let dissenter = DADissenterCreate(kCFAllocatorDefault, Int32(truncatingIfNeeded: kDAReturnBusy),
                                      "RufEtch is writing to this drive" as CFString)
    return Unmanaged.passRetained(dissenter)
}
