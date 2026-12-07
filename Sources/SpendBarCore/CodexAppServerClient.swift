import Foundation

// MARK: - JSON-RPC framing (pure, testable)

public enum JSONRPCMessage: Equatable {
    case response(id: Int, result: Data)
    case error(id: Int?, code: Int?, message: String)
    /// Server → client notification (no id) or server request (has id and method). Both are skipped.
    case notification(method: String)
    case unparseable(String)

    /// Classifies one newline-delimited JSON line.
    public static func classify(_ line: Data) -> JSONRPCMessage {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return .unparseable(String(decoding: line.prefix(200), as: UTF8.self))
        }
        let id = obj["id"] as? Int
        if let err = obj["error"] as? [String: Any] {
            return .error(id: id, code: err["code"] as? Int, message: err["message"] as? String ?? "\(err)")
        }
        if let method = obj["method"] as? String {
            return .notification(method: method)
        }
        if let id, obj.keys.contains("result") {
            let result = obj["result"] ?? NSNull()
            let data = (try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])) ?? Data("null".utf8)
            return .response(id: id, result: data)
        }
        return .unparseable(String(decoding: line.prefix(200), as: UTF8.self))
    }
}

public enum CodexAppServerError: Error, CustomStringConvertible {
    case executableNotFound
    case launchFailed(String)
    case timeout(stage: String)
    case exited(status: Int32, stderr: String)
    case rpcError(method: String, code: Int?, message: String)
    case parse(Error)

    public var description: String {
        switch self {
        case .executableNotFound: return "codex executable not found"
        case .launchFailed(let m): return "could not launch codex app-server: \(m)"
        case .timeout(let stage): return "codex app-server timed out during \(stage)"
        case .exited(let status, let err): return "codex app-server exited \(status): \(err.prefix(300))"
        case .rpcError(let method, let code, let message): return "\(method) failed (\(code.map(String.init) ?? "-")): \(message)"
        case .parse(let e): return "parse: \(e)"
        }
    }
}

public struct CodexAccountInfo: Equatable {
    public let type: String?
    public let email: String?
    public let planType: String?
}

public struct CodexFetchResult {
    public let snapshot: CodexUsageSnapshot
    public let rawRateLimits: Data
    public let account: CodexAccountInfo?
}

/// Drives one dedicated `codex app-server` subprocess for one CODEX_HOME. Never shared across
/// accounts: the server is not profile-scoped, so a shared one would race on state.
///
/// Handshake (verified live against codex-cli 0.154.0):
///   initialize → initialized (notification) → ~500ms → account/rateLimits/read [→ account/read]
public struct CodexAppServerClient {
    public static let strippedEnvironment = ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN"]
    public static let clientInfo: [String: Any] = ["name": "SpendBar", "version": "0.1.0"]

    public let executable: String
    public let codexHome: String
    public let timeout: TimeInterval
    /// The app-server is reported to need a beat after `initialized` before it serves requests.
    public let settleDelay: TimeInterval

    public init(executable: String, codexHome: String, timeout: TimeInterval = 20, settleDelay: TimeInterval = 0.5) {
        self.executable = executable
        self.codexHome = codexHome
        self.timeout = timeout
        self.settleDelay = settleDelay
    }

    public static func locateExecutable(override: String? = nil, home: String = NSHomeDirectory(),
                                        environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        ExecutableLocator.locate(name: "codex", override: override, home: home, environment: environment)
    }

    /// Spawns the server, performs the handshake, reads rate limits (and identity), and tears the process down.
    public func fetch(includeAccount: Bool = true) async throws -> CodexFetchResult {
        let client = self
        let handle = ProcessHandle()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                try client.runSession(includeAccount: includeAccount, handle: handle)
            }.value
        } onCancel: {
            handle.terminate()
        }
    }

    // MARK: - blocking session (runs off the main actor)

    private func runSession(includeAccount: Bool, handle: ProcessHandle) throws -> CodexFetchResult {
        var environment = ProcessInfo.processInfo.environment
        for key in Self.strippedEnvironment { environment.removeValue(forKey: key) }
        environment["CODEX_HOME"] = codexHome

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server"]
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: codexHome, isDirectory: true)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        // Drain stderr continuously into a bounded buffer so a chatty child can never block on a full pipe.
        let stderrBuffer = BoundedBuffer(limit: 16_384)
        stderr.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            if chunk.isEmpty { fh.readabilityHandler = nil } else { stderrBuffer.append(chunk) }
        }

        do {
            try process.run()
        } catch {
            stderr.fileHandleForReading.readabilityHandler = nil
            throw CodexAppServerError.launchFailed(error.localizedDescription)
        }
        handle.attach(process)
        defer {
            try? stdin.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            stderr.fileHandleForReading.readabilityHandler = nil
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }
        if handle.isCancelled { throw CodexAppServerError.timeout(stage: "cancelled") }

        let session = JSONRPCSession(process: process, input: stdin.fileHandleForWriting,
                                     output: stdout.fileHandleForReading, stderrText: { stderrBuffer.text },
                                     timeout: timeout)

        _ = try session.request("initialize", params: [
            "clientInfo": Self.clientInfo,
            "capabilities": ["experimentalApi": false, "optOutNotificationMethods": [String]()],
        ])
        try session.notify("initialized", params: [:])
        Thread.sleep(forTimeInterval: settleDelay)

        let rateLimits = try session.request("account/rateLimits/read", params: [:])
        let snapshot: CodexUsageSnapshot
        do {
            snapshot = try CodexUsageParser.parse(resultData: rateLimits)
        } catch {
            throw CodexAppServerError.parse(error)
        }

        var account: CodexAccountInfo?
        if includeAccount, let data = try? session.request("account/read", params: [:]),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let acct = obj["account"] as? [String: Any] {
            account = CodexAccountInfo(type: acct["type"] as? String, email: acct["email"] as? String,
                                       planType: acct["planType"] as? String)
        }
        return CodexFetchResult(snapshot: snapshot, rawRateLimits: rateLimits, account: account)
    }
}

/// Minimal newline-delimited JSON-RPC 2.0 over a child's stdio. Synchronous; one request in flight.
final class JSONRPCSession {
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let stderrText: () -> String
    private let timeout: TimeInterval
    private var buffer = Data()
    private var nextID = 1

    init(process: Process, input: FileHandle, output: FileHandle, stderrText: @escaping () -> String, timeout: TimeInterval) {
        self.process = process
        self.input = input
        self.output = output
        self.stderrText = stderrText
        self.timeout = timeout
    }

    func notify(_ method: String, params: [String: Any]) throws {
        try send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    /// Sends a request and blocks until the matching response arrives; notifications in between are skipped.
    func request(_ method: String, params: [String: Any]) throws -> Data {
        let id = nextID
        nextID += 1
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            guard let line = try readLine(deadline: deadline, stage: method) else {
                throw CodexAppServerError.exited(status: process.terminationStatus, stderr: readStderr())
            }
            switch JSONRPCMessage.classify(line) {
            case .response(let rid, let result) where rid == id:
                return result
            case .error(let eid, let code, let message) where eid == id || eid == nil:
                throw CodexAppServerError.rpcError(method: method, code: code, message: message)
            case .response, .error, .notification, .unparseable:
                continue
            }
        }
    }

    private func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        do { try input.write(contentsOf: data) } catch {
            throw CodexAppServerError.exited(status: process.terminationStatus, stderr: readStderr())
        }
    }

    /// Returns the next line without its newline, or nil on EOF. Throws on timeout.
    private func readLine(deadline: Date, stage: String) throws -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                if line.isEmpty { continue }
                return line
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw CodexAppServerError.timeout(stage: stage) }
            // Blocking read with a watchdog: terminating the process unblocks the read with EOF.
            let watchdog = DispatchWorkItem { [process] in if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + remaining, execute: watchdog)
            let chunk = output.availableData
            watchdog.cancel()
            if chunk.isEmpty {
                if deadline.timeIntervalSinceNow <= 0 { throw CodexAppServerError.timeout(stage: stage) }
                return nil
            }
            buffer.append(chunk)
        }
    }

    private func readStderr() -> String {
        stderrText().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Lets a cancellation handler reach the child process from outside the detached task.
final class ProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private(set) var isCancelled = false

    func attach(_ p: Process) {
        lock.lock(); defer { lock.unlock() }
        process = p
        if isCancelled, p.isRunning { p.terminate() }
    }

    func terminate() {
        lock.lock(); defer { lock.unlock() }
        isCancelled = true
        if let p = process, p.isRunning { p.terminate() }
    }
}

/// Thread-safe append-only byte buffer that keeps only the most recent `limit` bytes.
final class BoundedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit { data.removeFirst(data.count - limit) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
