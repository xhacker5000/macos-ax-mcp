import Darwin
import Foundation

// MARK: - Transports

/// A line of CDP JSON in, a line of CDP JSON out.
protocol CDPTransport: AnyObject {
    func start(onMessage: @escaping (String) -> Void, onClose: @escaping (String) -> Void)
    func send(_ text: String, completion: @escaping (String?) -> Void)
    func close()
}

/// Direct WebSocket to Chrome (each process needs its own approval).
final class WebSocketTransport: CDPTransport, @unchecked Sendable {
    private let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionWebSocketTask
    private var closed = false

    init(url: URL) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 256 << 20
    }

    func start(onMessage: @escaping (String) -> Void, onClose: @escaping (String) -> Void) {
        task.resume()
        func loop() {
            task.receive { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    if !self.closed { onClose(error.localizedDescription) }
                case .success(let m):
                    switch m {
                    case .string(let s): onMessage(s)
                    case .data(let d): if let s = String(data: d, encoding: .utf8) { onMessage(s) }
                    @unknown default: break
                    }
                    loop()
                }
            }
        }
        loop()
    }

    func send(_ text: String, completion: @escaping (String?) -> Void) {
        task.send(.string(text)) { error in completion(error?.localizedDescription) }
    }

    func close() {
        closed = true
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

/// Newline-delimited JSON over a Unix domain socket to the keeper.
final class UnixLineTransport: CDPTransport, @unchecked Sendable {
    let fd: Int32
    private let queue = DispatchQueue(label: "macos-ax-mcp.keeper-client")
    private var source: DispatchSourceRead?
    private let writeLock = NSLock()
    private var buffer = Data()
    private var closed = false

    init(fd: Int32) { self.fd = fd }

    func start(onMessage: @escaping (String) -> Void, onClose: @escaping (String) -> Void) {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            let n = read(self.fd, &chunk, chunk.count)
            if n <= 0 {
                src.cancel()
                if !self.closed { onClose(n == 0 ? "keeper closed the connection" : "read error \(errno)") }
                return
            }
            self.buffer.append(contentsOf: chunk[0..<n])
            while let nl = self.buffer.firstIndex(of: 0x0A) {
                let line = self.buffer[self.buffer.startIndex..<nl]
                self.buffer.removeSubrange(self.buffer.startIndex...nl)
                if let s = String(data: line, encoding: .utf8), !s.isEmpty { onMessage(s) }
            }
        }
        source = src
        src.resume()
    }

    func send(_ text: String, completion: @escaping (String?) -> Void) {
        writeLock.lock()
        let ok = UnixSocket.writeLine(fd, text)
        writeLock.unlock()
        completion(ok ? nil : "write to keeper failed")
    }

    func close() {
        closed = true
        source?.cancel()
        Darwin.close(fd)
    }
}

// MARK: - Paths and sockets

enum KeeperPaths {
    static var dir: String { NSHomeDirectory() + "/Library/Application Support/macos-ax-mcp" }
    static var socket: String { dir + "/cdp.sock" }
    static var pidFile: String { dir + "/keeper.pid" }
    static var ownedTabs: String { dir + "/owned_tabs.json" }

    static func ensureDir() {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
    }
}

enum UnixSocket {
    private static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    static func connect(_ path: String) -> Int32? {
        guard var addr = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if rc != 0 { Darwin.close(fd); return nil }
        return fd
    }

    static func listen(_ path: String) -> Int32? {
        guard var addr = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let old = umask(0o177) // socket file created as 0600
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard rc == 0, Darwin.listen(fd, 16) == 0 else { Darwin.close(fd); return nil }
        chmod(path, 0o600)
        return fd
    }

    static func writeLine(_ fd: Int32, _ text: String) -> Bool {
        var bytes = Array(text.utf8)
        bytes.append(0x0A)
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR || errno == EAGAIN { usleep(1000); continue }; return false }
            off += n
        }
        return true
    }
}

// MARK: - Client side: find or start the keeper

enum KeeperClient {
    static var disabled: Bool { ProcessInfo.processInfo.environment["MACOS_AX_MCP_CDP_DIRECT"] == "1" }

    /// Connects to the running keeper, starting one in the background if needed.
    static func connect() throws -> UnixLineTransport {
        KeeperPaths.ensureDir()
        if let fd = UnixSocket.connect(KeeperPaths.socket) { return UnixLineTransport(fd: fd) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: HostProcess.executablePath())
        p.arguments = ["--cdp-keeper"] + (Log.verbose ? ["--verbose"] : [])
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            throw ToolError(code: ErrorCode.cdpDisconnected, detail: "Could not start the CDP keeper: \(error.localizedDescription)")
        }
        Log.info("cdp: started keeper pid \(p.processIdentifier)")
        guard let fd = Poll.until(timeoutMs: 3000, intervalMs: 50, { UnixSocket.connect(KeeperPaths.socket) }) else {
            throw ToolError(code: ErrorCode.cdpDisconnected, detail: "CDP keeper did not come up (see /tmp/macos-ax-mcp.log)")
        }
        return UnixLineTransport(fd: fd)
    }

    static func keeperPid() -> pid_t? {
        guard let s = try? String(contentsOfFile: KeeperPaths.pidFile, encoding: .utf8),
              let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0 else { return nil }
        return pid
    }
}

// MARK: - The keeper process

/// Long-lived background process holding ONE approved CDP connection to the user's Chrome and multiplexing it
/// for every MCP / CLI process: request ids are remapped, events are routed to the client that owns the
/// session. Lives until Chrome closes the connection (Chrome quit / restarted / debugging switched off).
final class CDPKeeper: @unchecked Sendable {
    private struct Client {
        let fd: Int32
        let source: DispatchSourceRead
        var buffer = Data()
        var sessions: Set<String> = []
    }

    private let queue = DispatchQueue(label: "macos-ax-mcp.keeper")
    private var transport: WebSocketTransport?
    private var clients: [Int32: Client] = [:]
    private var idMap: [Int: (fd: Int32, id: JSONValue)] = [:]
    private var attachRequests: [Int: Int32] = [:]
    private var sessionOwner: [String: Int32] = [:]
    private var nextID = 1
    private var acceptSource: DispatchSourceRead?
    private var termSource: DispatchSourceSignal?

    static func run() -> Int32 {
        setsid()                       // detach from the spawning session so closing Claude Code doesn't kill us
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        KeeperPaths.ensureDir()
        if let fd = UnixSocket.connect(KeeperPaths.socket) {
            Darwin.close(fd)
            Log.info("keeper: another keeper is already running, exiting")
            return 0
        }
        unlink(KeeperPaths.socket)      // stale socket from a crashed keeper
        guard let listenFD = UnixSocket.listen(KeeperPaths.socket) else {
            Log.error("keeper: cannot listen on \(KeeperPaths.socket)")
            return 1
        }
        guard let url = try? CDPClient.readEndpoint() else {
            Log.error("keeper: Chrome remote debugging not enabled")
            unlink(KeeperPaths.socket)
            return 1
        }
        try? String(getpid()).write(toFile: KeeperPaths.pidFile, atomically: true, encoding: .utf8)
        let keeper = CDPKeeper()
        keeper.start(url: url, listenFD: listenFD)
        dispatchMain()
    }

    private func start(url: URL, listenFD: Int32) {
        Log.info("keeper: pid \(getpid()) connecting \(url.absoluteString)")
        let ws = WebSocketTransport(url: url)
        transport = ws
        ws.start(onMessage: { [weak self] text in self?.queue.async { self?.fromChrome(text) } },
                 onClose: { reason in
                     Log.info("keeper: Chrome connection closed (\(reason)), exiting")
                     unlink(KeeperPaths.socket)
                     unlink(KeeperPaths.pidFile)
                     exit(0)
                 })
        let accept = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        accept.setEventHandler { [weak self] in
            let fd = Darwin.accept(listenFD, nil, nil)
            guard fd >= 0, let self else { return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                Log.error("keeper: rejected connection from uid \(uid)")
                Darwin.close(fd)
                return
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            self.addClient(fd)
        }
        accept.resume()
        acceptSource = accept
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        signal(SIGTERM, SIG_IGN)
        term.setEventHandler {
            Log.info("keeper: SIGTERM, exiting")
            unlink(KeeperPaths.socket)
            unlink(KeeperPaths.pidFile)
            exit(0)
        }
        term.resume()
        termSource = term
    }

    private func addClient(_ fd: Int32) {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { self.removeClient(fd); return }
            guard var c = self.clients[fd] else { return }
            c.buffer.append(contentsOf: chunk[0..<n])
            var lines: [String] = []
            while let nl = c.buffer.firstIndex(of: 0x0A) {
                let line = c.buffer[c.buffer.startIndex..<nl]
                c.buffer.removeSubrange(c.buffer.startIndex...nl)
                if let s = String(data: line, encoding: .utf8), !s.isEmpty { lines.append(s) }
            }
            self.clients[fd] = c
            for l in lines { self.fromClient(fd, l) }
        }
        clients[fd] = Client(fd: fd, source: src)
        src.resume()
        Log.info("keeper: client connected (\(clients.count) active)")
    }

    private func removeClient(_ fd: Int32) {
        guard let c = clients.removeValue(forKey: fd) else { return }
        c.source.cancel()
        Darwin.close(fd)
        idMap = idMap.filter { $0.value.fd != fd }
        attachRequests = attachRequests.filter { $0.value != fd }
        // Detach the debugger sessions this client opened; the tabs themselves stay open.
        for sid in c.sessions {
            sessionOwner[sid] = nil
            let id = nextID
            nextID += 1
            transport?.send(JSONValue.object(["id": .int(id), "method": "Target.detachFromTarget",
                                              "params": ["sessionId": .string(sid)]]).compactString()) { _ in }
        }
        Log.info("keeper: client disconnected (\(clients.count) active)")
    }

    private func fromClient(_ fd: Int32, _ text: String) {
        guard case .object(var msg) = (try? JSONValue.parse(text)) ?? .null else { return }
        if let clientID = msg["id"] {
            let id = nextID
            nextID += 1
            idMap[id] = (fd, clientID)
            if msg["method"]?.stringValue == "Target.attachToTarget" { attachRequests[id] = fd }
            msg["id"] = .int(id)
        }
        transport?.send(JSONValue.object(msg).compactString()) { err in
            if let err { Log.error("keeper: send to Chrome failed: \(err)") }
        }
    }

    private func fromChrome(_ text: String) {
        guard case .object(var msg) = (try? JSONValue.parse(text)) ?? .null else { return }
        if let id = msg["id"]?.intValue {
            guard let (fd, clientID) = idMap.removeValue(forKey: id) else { return } // e.g. our own detach calls
            if attachRequests.removeValue(forKey: id) != nil, let sid = msg["result"]?["sessionId"]?.stringValue {
                sessionOwner[sid] = fd
                clients[fd]?.sessions.insert(sid)
            }
            msg["id"] = clientID
            deliver(fd, JSONValue.object(msg).compactString())
            return
        }
        if msg["method"]?.stringValue == "Target.detachedFromTarget", let sid = msg["params"]?["sessionId"]?.stringValue,
           let owner = sessionOwner.removeValue(forKey: sid) {
            clients[owner]?.sessions.remove(sid)
            deliver(owner, text)
            return
        }
        if let sid = msg["sessionId"]?.stringValue {
            if let owner = sessionOwner[sid] { deliver(owner, text) }
            return
        }
        for fd in clients.keys { deliver(fd, text) }   // browser-level events
    }

    private func deliver(_ fd: Int32, _ text: String) {
        if !UnixSocket.writeLine(fd, text) { removeClient(fd) }
    }
}
