import Foundation

/// GET https://api.anthropic.com/api/oauth/usage with a Claude Code OAuth access token.
///
/// Headers matter: without a `claude-code/<version>` User-Agent the token lands in a heavily
/// rate-limited bucket (persistent 429s, no Retry-After). Rate limiting is per access token.
public struct ClaudeUsageClient: Sendable {
    public static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// Versioned and has rotated before. If this stops working the parser throws `unrecognizedShape`
    /// or the server returns 4xx; both surface loudly rather than as zeros.
    public static let betaHeader = "oauth-2025-04-20"

    public enum Failure: Error, CustomStringConvertible {
        /// 401: access token expired or revoked. Row should render "stale"; the CLI in that dir will refresh.
        case unauthorized(body: String)
        /// 403: token lacks the scope (e.g. a `claude setup-token` token).
        case forbidden(body: String)
        case rateLimited(retryAfter: TimeInterval?)
        case http(status: Int, body: String)
        case transport(Error)
        case parse(Error)

        public var description: String {
            switch self {
            case .unauthorized(let b): return "401 unauthorized (token stale?) \(b.prefix(200))"
            case .forbidden(let b): return "403 forbidden (scope?) \(b.prefix(200))"
            case .rateLimited(let r): return "429 rate limited, retry-after \(r.map { "\(Int($0))s" } ?? "unspecified")"
            case .http(let s, let b): return "HTTP \(s) \(b.prefix(200))"
            case .transport(let e): return "transport: \(e.localizedDescription)"
            case .parse(let e): return "parse: \(e)"
            }
        }
    }

    public let userAgent: String
    public let session: URLSession

    public init(claudeCodeVersion: String, session: URLSession = .shared) {
        self.userAgent = "claude-code/\(claudeCodeVersion)"
        self.session = session
    }

    public func makeRequest(accessToken: String) -> URLRequest {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        return request
    }

    /// Raw bytes + response, for fixtures and debugging. Throws on non-2xx.
    public func fetchRaw(accessToken: String) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: makeRequest(accessToken: accessToken))
        } catch {
            throw Failure.transport(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw Failure.http(status: -1, body: "non-HTTP response")
        }
        let body = String(decoding: data, as: UTF8.self)
        switch http.statusCode {
        case 200...299: return (data, http)
        case 401: throw Failure.unauthorized(body: body)
        case 403: throw Failure.forbidden(body: body)
        case 429: throw Failure.rateLimited(retryAfter: Self.retryAfter(from: http))
        default: throw Failure.http(status: http.statusCode, body: body)
        }
    }

    public func fetch(accessToken: String) async throws -> ClaudeUsageSnapshot {
        let (data, _) = try await fetchRaw(accessToken: accessToken)
        do {
            return try ClaudeUsageParser.parse(data)
        } catch {
            throw Failure.parse(error)
        }
    }

    static func retryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)) { return seconds }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = f.date(from: value) { return max(0, date.timeIntervalSinceNow) }
        return nil
    }
}

/// Finds the installed Claude Code version for the User-Agent. Falls back to a pinned known-good value.
public enum ClaudeCodeVersion {
    public static let fallback = "2.1.268"

    public static func detect(override: String? = nil, home: String = NSHomeDirectory(),
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let preferred = [home + "/.local/bin", home + "/.claude/local"]
        var paths = ExecutableLocator.candidates(name: "claude", preferred: preferred, home: home, environment: environment)
        if let first = ExecutableLocator.locate(name: "claude", override: override, preferred: preferred, home: home, environment: environment) {
            paths.insert(first, at: 0)
        }
        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            if let v = run(path) { return v }
        }
        return fallback
    }

    private static func run(_ path: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["--version"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard let range = text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        return String(text[range])
    }
}
