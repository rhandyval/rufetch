import CLibproc
import Foundation

public enum SocketError: Error, CustomStringConvertible {
    case pathTooLong
    case system(String, Int32)

    public var description: String {
        switch self {
        case .pathTooLong: return "socket path too long"
        case .system(let call, let code): return "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// `realpath` as a Swift string; nil if the path does not resolve.
public func realPath(_ path: String) -> String? {
    guard let r = realpath(path, nil) else { return nil }
    defer { free(r) }
    return String(cString: r)
}

private func makeAddress(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw SocketError.pathTooLong }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    return addr
}

private func newSocket() throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SocketError.system("socket", errno) }
    // Child processes (osascript, hdiutil, diskutil…) must not inherit it: a stray copy keeps the
    // connection open, so the other side never sees it close.
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

private func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        var done = 0
        while done < raw.count {
            let n = write(fd, raw.baseAddress! + done, raw.count - done)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }   // peer gone; nothing useful to do
            done += n
        }
    }
}

/// Darwin cmsghdr is 12 bytes (len, level, type); one 4-byte fd follows at offset 12.
private let rightsControlLength = 16

/// Sends `data` in a single sendmsg, optionally attaching `descriptor` as SCM_RIGHTS.
private func sendMessage(_ sock: Int32, _ data: Data, descriptor: Int32?) -> Bool {
    var bytes = [UInt8](data)
    var control = [UInt8](repeating: 0, count: rightsControlLength)
    return bytes.withUnsafeMutableBytes { payload -> Bool in
        var iov = iovec(iov_base: payload.baseAddress, iov_len: payload.count)
        return control.withUnsafeMutableBytes { ctl -> Bool in
            var msg = msghdr()
            if let descriptor {
                ctl.storeBytes(of: UInt32(rightsControlLength), toByteOffset: 0, as: UInt32.self)
                ctl.storeBytes(of: SOL_SOCKET, toByteOffset: 4, as: Int32.self)
                ctl.storeBytes(of: SCM_RIGHTS, toByteOffset: 8, as: Int32.self)
                ctl.storeBytes(of: descriptor, toByteOffset: 12, as: Int32.self)
                msg.msg_control = ctl.baseAddress
                msg.msg_controllen = socklen_t(rightsControlLength)
            }
            return withUnsafeMutablePointer(to: &iov) { iovp in
                msg.msg_iov = iovp
                msg.msg_iovlen = 1
                while true {
                    let n = sendmsg(sock, &msg, 0)
                    if n < 0 && errno == EINTR { continue }
                    return n == payload.count
                }
            }
        }
    }
}

/// Reads newline-delimited messages from `fd` until EOF, an oversized line, or too many bad lines.
private func readLoop<T: Decodable>(_ fd: Int32, _ type: T.Type, onMessage: (T) -> Void) {
    var framer = LineFramer()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var failures = 0
    while true {
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return }
        let lines = framer.append(Data(buffer[0..<n]))
        for line in lines {
            if let message = try? MessageCoding.decode(type, from: line) {
                failures = 0
                onMessage(message)
            } else {
                NSLog("RufEtch: ignoring malformed message: %@", String(decoding: line.prefix(200), as: UTF8.self))
                failures += 1
                if failures >= 10 { return }
            }
        }
        if framer.overflowed { return }
    }
}

/// App side: listens for the helper, receives events, sends commands.
public final class HelperServer {
    public let socketPath: String
    private let requiredPeerUID: uid_t
    private let listenFD: Int32
    private var connectionFD: Int32 = -1
    private let lock = NSLock()
    private var closed = false
    private var started = false
    private var listenerClosed = false

    /// A short per-user socket path (sun_path is limited to 104 bytes).
    public static func makeSocketPath() -> String {
        let id = UUID().uuidString.prefix(8).lowercased()
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("rf-\(id).sock")
    }

    /// `requiredPeerUID` is the uid the connecting helper must run as (root in production).
    public init(socketPath: String, requiredPeerUID: uid_t = 0) throws {
        self.socketPath = socketPath
        self.requiredPeerUID = requiredPeerUID
        unlink(socketPath)
        var addr = try makeAddress(socketPath)
        let fd = try newSocket()
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { let e = errno; Darwin.close(fd); throw SocketError.system("bind", e) }
        chmod(socketPath, 0o600)
        guard listen(fd, 1) == 0 else { let e = errno; Darwin.close(fd); throw SocketError.system("listen", e) }
        listenFD = fd
    }

    deinit { closeListener() }

    /// Accepts one connection on a background thread and delivers its events.
    /// `onClose` runs when the helper disconnects (not when `close()` is called first).
    /// If `greeting` is given it is sent first (with `descriptor` attached as SCM_RIGHTS), before any event is read.
    ///
    /// Ownership: this call takes ownership of `descriptor`. The server closes it right after the
    /// greeting is sent, or when it closes (or fails) without sending it. The caller must not close it.
    public func start(greeting: AppCommand? = nil, passing descriptor: Int32? = nil,
                      onEvent: @escaping (HelperEvent) -> Void, onClose: @escaping () -> Void) {
        lock.lock(); started = true; lock.unlock()
        Thread.detachNewThread { [self] in
            defer { closeListener() }
            var owned = descriptor
            func releaseDescriptor() { if let d = owned { Darwin.close(d); owned = nil } }
            defer { releaseDescriptor() }
            guard let fd = acceptHelper() else { return }
            lock.lock()
            if closed { lock.unlock(); Darwin.close(fd); return }
            connectionFD = fd
            lock.unlock()
            if let greeting {
                let sent = (try? MessageCoding.encode(greeting)).map { sendMessage(fd, $0, descriptor: descriptor) } ?? false
                releaseDescriptor()
                guard sent else {
                    lock.lock(); connectionFD = -1; let wasClosed = closed; lock.unlock()
                    Darwin.close(fd)
                    if !wasClosed { onClose() }
                    return
                }
            }
            readLoop(fd, HelperEvent.self, onMessage: onEvent)
            lock.lock(); connectionFD = -1; let wasClosed = closed; lock.unlock()
            Darwin.close(fd)
            if !wasClosed { onClose() }
        }
    }

    /// Waits for a connection from the expected user; nil once the server is closed.
    private func acceptHelper() -> Int32? {
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        while !isClosed {
            let ready = poll(&pfd, 1, 250)
            if ready < 0 && errno != EINTR { return nil }
            guard ready > 0 else { continue }
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var uid: uid_t = 0
            var gid: gid_t = 0
            if getpeereid(fd, &uid, &gid) == 0 && uid == requiredPeerUID {
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                return fd
            }
            Darwin.close(fd)   // not our helper; keep waiting
        }
        return nil
    }

    private func closeListener() {
        lock.lock(); defer { lock.unlock() }
        guard !listenerClosed else { return }
        listenerClosed = true
        Darwin.close(listenFD)
    }

    public func send(_ command: AppCommand) {
        guard let data = try? MessageCoding.encode(command) else { return }
        lock.lock(); defer { lock.unlock() }
        if connectionFD >= 0 { writeAll(connectionFD, data) }
    }

    public func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let fd = connectionFD
        let wasStarted = started
        lock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        unlink(socketPath)
        if !wasStarted { closeListener() }
    }

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
}

/// Helper side: connects to the app, sends events, receives commands.
public final class HelperClient {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    public init(socketPath: String) throws {
        var addr = try makeAddress(socketPath)
        let s = try newSocket()
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { let e = errno; Darwin.close(s); throw SocketError.system("connect", e) }
        fd = s
    }

    deinit { Darwin.close(fd) }

    /// Thread-safe; silently drops the event if the app went away or the client is closed.
    public func send(_ event: HelperEvent) {
        guard let data = try? MessageCoding.encode(event) else { return }
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        writeAll(fd, data)
    }

    /// The uid of the process on the other end (the app).
    public var peerUID: uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    /// Resolved executable path of the process on the other end, if it can be determined.
    public var peerProcessPath: String? {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, 0 /* SOL_LOCAL */, 0x002 /* LOCAL_PEERPID */, &pid, &len) == 0, pid > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let path = String(cString: buf)
        return realPath(path) ?? path
    }

    /// Reads the first message byte by byte (so nothing is consumed past the newline) and
    /// captures a descriptor passed with it. The caller owns the returned descriptor.
    public func receiveGreeting(timeout: TimeInterval) throws -> (AppCommand, Int32?) {
        let deadline = Date().addingTimeInterval(timeout)
        var line = Data()
        var received: Int32?
        func fail(_ error: Error) -> Error { if let r = received { Darwin.close(r) }; return error }
        while true {
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, remaining)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 { throw fail(SocketError.system("poll", errno)) }
            if ready == 0 { throw fail(SocketError.system("receiveGreeting", ETIMEDOUT)) }
            var byte: UInt8 = 0
            var control = [UInt8](repeating: 0, count: 64)
            let n: Int = withUnsafeMutablePointer(to: &byte) { bp in
                var iov = iovec(iov_base: bp, iov_len: 1)
                return control.withUnsafeMutableBytes { ctl in
                    var msg = msghdr()
                    msg.msg_control = ctl.baseAddress
                    msg.msg_controllen = socklen_t(ctl.count)
                    let r = withUnsafeMutablePointer(to: &iov) { iovp -> Int in
                        msg.msg_iov = iovp
                        msg.msg_iovlen = 1
                        return recvmsg(fd, &msg, 0)
                    }
                    if r >= 0 && Int(msg.msg_controllen) >= 16 {
                        let len = Int(ctl.load(fromByteOffset: 0, as: UInt32.self))
                        let level = ctl.load(fromByteOffset: 4, as: Int32.self)
                        let type = ctl.load(fromByteOffset: 8, as: Int32.self)
                        if level == SOL_SOCKET && type == SCM_RIGHTS && len >= 16 {
                            var off = 12
                            while off + 4 <= min(len, ctl.count) {
                                let f = ctl.load(fromByteOffset: off, as: Int32.self)
                                if received == nil { _ = fcntl(f, F_SETFD, FD_CLOEXEC); received = f } else { Darwin.close(f) }
                                off += 4
                            }
                        }
                    }
                    return r
                }
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw fail(SocketError.system("recvmsg", errno)) }
            if n == 0 { throw fail(SocketError.system("receiveGreeting", ECONNRESET)) }
            if byte == UInt8(ascii: "\n") {
                do { return (try MessageCoding.decode(AppCommand.self, from: line), received) }
                catch { throw fail(error) }
            }
            line.append(byte)
            if line.count > 1 << 20 { throw fail(SocketError.system("receiveGreeting", EMSGSIZE)) }
        }
    }

    public func startReceiving(onCommand: @escaping (AppCommand) -> Void, onClose: @escaping () -> Void = {}) {
        Thread.detachNewThread { [self] in
            readLoop(fd, AppCommand.self, onMessage: onCommand)
            onClose()
        }
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        if closed { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }
}
