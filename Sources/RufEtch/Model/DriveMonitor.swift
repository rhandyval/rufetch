import DiskArbitration
import Foundation
import RufEtchCore

/// Live list of whole disks, updated as drives come and go.
@MainActor
final class DriveMonitor: ObservableObject {
    @Published private(set) var drives: [DriveInfo] = []
    private var byName: [String: DriveInfo] = [:]
    private let session: DASession

    init() {
        session = DASessionCreate(kCFAllocatorDefault)!
        let context = Unmanaged.passUnretained(self).toOpaque()
        let match = [kDADiskDescriptionMediaWholeKey as String: true] as CFDictionary
        DARegisterDiskAppearedCallback(session, match, diskAppeared, context)
        DARegisterDiskDisappearedCallback(session, match, diskDisappeared, context)
        DARegisterDiskDescriptionChangedCallback(session, match, nil, diskChanged, context)
        DASessionSetDispatchQueue(session, .main)
    }

    fileprivate func update(_ disk: DADisk) {
        guard let desc = DADiskCopyDescription(disk) as? [String: Any],
              let drive = DriveInfo(description: desc) else { return }
        byName[drive.bsdName] = drive
        publish()
    }

    fileprivate func remove(_ disk: DADisk) {
        guard let name = DADiskGetBSDName(disk) else { return }
        byName[String(cString: name)] = nil
        publish()
    }

    private func publish() {
        drives = byName.values.sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
    }
}

// DiskArbitration delivers these on the main queue (see DASessionSetDispatchQueue above).
private let diskAppeared: DADiskAppearedCallback = { disk, context in
    let monitor = Unmanaged<DriveMonitor>.fromOpaque(context!).takeUnretainedValue()
    MainActor.assumeIsolated { monitor.update(disk) }
}

private let diskDisappeared: DADiskDisappearedCallback = { disk, context in
    let monitor = Unmanaged<DriveMonitor>.fromOpaque(context!).takeUnretainedValue()
    MainActor.assumeIsolated { monitor.remove(disk) }
}

private let diskChanged: DADiskDescriptionChangedCallback = { disk, _, context in
    let monitor = Unmanaged<DriveMonitor>.fromOpaque(context!).takeUnretainedValue()
    MainActor.assumeIsolated { monitor.update(disk) }
}
