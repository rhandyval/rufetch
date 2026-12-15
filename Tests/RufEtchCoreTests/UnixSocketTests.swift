import Foundation
import Testing
@testable import RufEtchCore

/// Serialized: the descriptor-leak test counts open sockets process-wide.
@Suite(.serialized) struct UnixSocketTests {
    @Test func eventsAndCommandsFlowBothWays() throws {
        let path = HelperServer.makeSocketPath()
        let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid())
        defer { server.close() }

        let lock = NSLock()
        var events: [HelperEvent] = []
        let gotEvents = DispatchSemaphore(value: 0)
        let closed = DispatchSemaphore(value: 0)
        server.start(onEvent: { e in
            lock.lock(); events.append(e); let n = events.count; lock.unlock()
            if n == 2 { gotEvents.signal() }
        }, onClose: { closed.signal() })

        let client = try HelperClient(socketPath: path)
        let gotCancel = DispatchSemaphore(value: 0)
        client.startReceiving { if $0 == .cancel { gotCancel.signal() } }

        client.send(.log("hello"))
        client.send(.failed(message: "x"))
        #expect(gotEvents.wait(timeout: .now() + 5) == .success)
        #expect(events == [.log("hello"), .failed(message: "x")])

        server.send(.cancel)
        #expect(gotCancel.wait(timeout: .now() + 5) == .success)

        client.close()
        #expect(closed.wait(timeout: .now() + 5) == .success)
    }

    @Test func greetingCarriesJobAndDescriptor() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rf-greet-\(UUID()).bin")
        try Data("hello-fd".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let opened = open(file.path, O_RDONLY)
        #expect(opened >= 0)
        // A high descriptor number, so the received copy cannot reuse it once the server closes it.
        let src = fcntl(opened, F_DUPFD, 700)
        Darwin.close(opened)
        #expect(src >= 700)
        let job = JobSpec(operation: .flashImage(path: "/x.img"),
                          targets: [DriveIdentity(bsdName: "disk9", devicePath: "/dev/disk9", mediaName: "m", size: 1, appearanceTime: 1)],
                          verify: true, ejectOnSuccess: false, allowVirtualTargets: false)

        let path = HelperServer.makeSocketPath()
        let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid())
        defer { server.close() }
        server.start(greeting: .start(job), passing: src, onEvent: { _ in }, onClose: {})
        let client = try HelperClient(socketPath: path)
        defer { client.close() }
        #expect(client.peerUID == geteuid())
        let (command, fd) = try client.receiveGreeting(timeout: 5)
        #expect(command == .start(job))
        let received = try #require(fd)
        defer { Darwin.close(received) }
        var buf = [UInt8](repeating: 0, count: 5)
        let n = pread(received, &buf, 5, 0)
        #expect(n == 5)
        #expect(String(decoding: buf, as: UTF8.self) == "hello")
        // The server took ownership of the descriptor and closed it after sending the greeting.
        // (The server thread closes right after sendmsg returns, so allow it a moment.)
        var closedByServer = false
        for _ in 0..<200 {
            if fcntl(src, F_GETFD) == -1 && errno == EBADF { closedByServer = true; break }
            usleep(10_000)
        }
        #expect(closedByServer)
    }

    @Test func peerProcessPathIsThisExecutable() throws {
        let path = HelperServer.makeSocketPath()
        let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid())
        defer { server.close() }
        server.start(onEvent: { _ in }, onClose: {})
        let client = try HelperClient(socketPath: path)
        defer { client.close() }
        let mine = try #require(realPath(Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]))
        #expect(client.peerProcessPath == mine)
    }

    @Test func greetingTimesOutWithoutServer() throws {
        let path = HelperServer.makeSocketPath()
        let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid())
        defer { server.close() }
        server.start(onEvent: { _ in }, onClose: {})
        let client = try HelperClient(socketPath: path)
        defer { client.close() }
        #expect(throws: SocketError.self) { try client.receiveGreeting(timeout: 0.3) }
    }

    @Test func socketPathFitsSunPath() {
        #expect(HelperServer.makeSocketPath().utf8.count < 104)
    }

    @Test func connectingToMissingSocketThrows() {
        #expect(throws: SocketError.self) { try HelperClient(socketPath: "/tmp/rufetch-missing-\(UUID()).sock") }
    }

    @Test func rejectsUnexpectedPeer() throws {
        let path = HelperServer.makeSocketPath()
        let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid() &+ 1)
        defer { server.close() }
        let got = DispatchSemaphore(value: 0)
        server.start(onEvent: { _ in got.signal() }, onClose: {})
        let client = try HelperClient(socketPath: path)
        defer { client.close() }
        client.send(.log("x"))
        #expect(got.wait(timeout: .now() + 1) == .timedOut)
    }

    @Test func noFileDescriptorLeak() throws {
        // Counts open socket descriptors only, so unrelated tests running in parallel
        // (files, pipes) cannot perturb the result.
        func fdCount() -> Int {
            (0..<1024).filter { var st = stat(); return fstat(Int32($0), &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK }.count
        }
        // Other suites in this process open sockets meanwhile, so allow some noise: a real leak
        // here costs at least one descriptor per round, i.e. 20.
        let start = fdCount()
        for _ in 0..<20 {
            let path = HelperServer.makeSocketPath()
            let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid())
            let got = DispatchSemaphore(value: 0)
            let closed = DispatchSemaphore(value: 0)
            server.start(onEvent: { _ in got.signal() }, onClose: { closed.signal() })
            let client = try HelperClient(socketPath: path)
            client.send(.log("x"))
            #expect(got.wait(timeout: .now() + 5) == .success)
            client.close()
            // Generous: parallel integration suites can keep every worker thread busy for a while.
            #expect(closed.wait(timeout: .now() + 15) == .success)
            server.close()
        }
        // Other suites' sockets come and go; a leak stays. The quietest of a few samples filters the noise.
        let after = (0..<5).map { _ -> Int in Thread.sleep(forTimeInterval: 0.2); return fdCount() }.min()!
        #expect(after <= start + 10)
    }

    @Test func clientSendAfterCloseWritesNothing() throws {
        let path = HelperServer.makeSocketPath()
        let server = try HelperServer(socketPath: path, requiredPeerUID: geteuid())
        defer { server.close() }
        server.start(onEvent: { _ in }, onClose: {})
        let client = try HelperClient(socketPath: path)
        client.close()
        let file = NSTemporaryDirectory() + "rf-leak-\(UUID().uuidString)"
        let fd = open(file, O_RDWR | O_CREAT, 0o600)
        defer { Darwin.close(fd); unlink(file) }
        client.send(.log("LEAK"))
        #expect(lseek(fd, 0, SEEK_END) == 0)
    }

}
