import Foundation
import RufEtchCore

// Usage: rufetch-helper --socket <path>
// Started by RufEtch.app through an admin prompt. The job and the open image
// descriptor arrive over the socket; progress is reported back over it.

func argument(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

guard let socketPath = argument("--socket") else {
    fail("usage: rufetch-helper --socket <path>", 64)
}

// Connect only to a real socket, never through a symlink planted at the path.
var socketStat = stat()
guard lstat(socketPath, &socketStat) == 0, socketStat.st_mode & S_IFMT == S_IFSOCK else {
    fail("rufetch-helper: \(socketPath) is not a socket", 69)
}

let client: HelperClient
do {
    client = try HelperClient(socketPath: socketPath)
} catch {
    fail("rufetch-helper: cannot reach RufEtch: \(error)", 69)
}

// Only the RufEtch app that ships next to this helper may give it work. Integration
// tests (which run an arbitrary test runner as the peer) opt out with RUFETCH_TEST_MODE=1,
// which is ignored when running as root.
if !HelperEnvironment.testMode {
    var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    var pathLen = UInt32(pathBuf.count)
    var expected: String?
    if _NSGetExecutablePath(&pathBuf, &pathLen) == 0, let own = realPath(String(cString: pathBuf)) {
        expected = realPath((own as NSString).deletingLastPathComponent + "/RufEtch")
    }
    if expected == nil || client.peerProcessPath != expected {
        client.close()   // tell an unknown peer nothing
        exit(77)
    }
}

let job: JobSpec
let imageFD: Int32
do {
    let (command, fd) = try client.receiveGreeting(timeout: 10)
    guard case .start(let spec) = command, let fd else {
        if let fd { close(fd) }
        client.send(.failed(message: "The helper did not receive a job and an image."))
        client.close()
        exit(64)
    }
    job = spec
    imageFD = fd
    client.send(.progress(ProgressSnapshot(phase: .preparing, bytesDone: 0, bytesTotal: nil, fraction: 0,
                                           bytesPerSecond: 0, secondsRemaining: nil)))
} catch {
    client.send(.failed(message: "The helper could not read its job: \(error)"))
    client.close()
    exit(64)
}

let cancelLock = NSLock()
var cancelled = false
func cancel() { cancelLock.lock(); cancelled = true; cancelLock.unlock() }
client.startReceiving(onCommand: { command in
    if command == .cancel { cancel() }
}, onClose: {
    cancel()   // the app is gone: stop writing
})

let status = JobRunner(client: client, isCancelled: {
    cancelLock.lock(); defer { cancelLock.unlock() }
    return cancelled
}).run(job: job, imageFD: imageFD)
client.close()
exit(status)
