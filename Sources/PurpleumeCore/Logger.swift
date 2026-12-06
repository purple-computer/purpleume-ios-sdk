import Foundation

/// Removes secrets from anything that is about to be logged or put into an error.
///
/// Secrets are: the connection token (a JWT), the resume token (`rt_...`), SDP (it carries ICE
/// credentials and IP addresses), TURN credentials, and the ticket and payload of messages.
public enum Redactor {
    public static let placeholder = "[redacted]"

    /// Field names whose values are never printed.
    private static let secretKeys: Set<String> = [
        "token", "resumetoken", "sdp", "credential", "password", "secret", "authorization", "ticket", "payload",
    ]

    // JWT: three base64url segments, the first two being JSON objects ("eyJ...").
    private static let jwt = try! NSRegularExpression(
        pattern: "eyJ[A-Za-z0-9_-]{5,}\\.eyJ[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]*")
    private static let resumeToken = try! NSRegularExpression(pattern: "\\brt_[A-Za-z0-9_-]{8,}")

    private static let maxDepth = 6

    /// True when `key` names a secret field.
    public static func isSecretKey(_ key: String) -> Bool {
        secretKeys.contains(key.lowercased())
    }

    /// Redact tokens inside a string. A string that looks like SDP is dropped as a whole.
    public static func redact(string s: String) -> String {
        if s.hasPrefix("v=0") || s.contains("a=ice-pwd:") || s.contains("a=fingerprint:") || s.contains("a=ice-ufrag:") {
            return placeholder
        }
        var out = s
        for re in [jwt, resumeToken] {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: placeholder)
        }
        return out
    }

    /// Return a printable copy of `value` with no tokens, no SDP and no TURN credentials.
    /// Dictionaries, arrays, strings, numbers, booleans, errors and optionals are understood;
    /// anything else is described and then redacted as a string.
    public static func redact(_ value: Any?, depth: Int = 0) -> Any {
        guard let value = value else { return "nil" }
        if depth >= maxDepth { return "[object]" }
        if let s = value as? String { return redact(string: s) }
        if let e = value as? PurpleumeError {
            return ["code": e.code.rawValue, "message": redact(string: e.message)] as [String: Any]
        }
        if let d = value as? [String: Any?] {
            var out: [String: Any] = [:]
            for (k, v) in d {
                if isSecretKey(k), v != nil {
                    out[k] = placeholder
                } else {
                    out[k] = redact(v, depth: depth + 1)
                }
            }
            return out
        }
        if let a = value as? [Any?] { return a.map { redact($0, depth: depth + 1) } }
        if value is Bool || value is Int || value is Double || value is Int64 || value is UInt64 { return value }
        if let e = value as? Error { return redact(string: String(describing: e)) }
        return redact(string: String(describing: value))
    }

    /// One-line rendering of a redacted value, with dictionary keys sorted so that output is stable.
    public static func render(_ value: Any) -> String {
        if let d = value as? [String: Any] {
            let parts = d.keys.sorted().map { "\($0)=\(render(d[$0]!))" }
            return "{" + parts.joined(separator: " ") + "}"
        }
        if let a = value as? [Any] { return "[" + a.map { render($0) }.joined(separator: ", ") + "]" }
        return String(describing: value)
    }
}

/// Levelled logger. Messages and arguments are redacted before they reach the sink.
public final class PurpleumeLogger: @unchecked Sendable {
    /// Where log lines go: `(level, line)`. The default prints with `NSLog`-free `print`.
    public typealias Sink = @Sendable (LogLevel, String) -> Void

    public let level: LogLevel
    private let sink: Sink

    public init(level: LogLevel = .warn, sink: Sink? = nil) {
        self.level = level
        self.sink = sink ?? { _, line in print(line) }
    }

    public func debug(_ message: String, _ args: [String: Any?]? = nil) { log(.debug, message, args) }
    public func info(_ message: String, _ args: [String: Any?]? = nil) { log(.info, message, args) }
    public func warn(_ message: String, _ args: [String: Any?]? = nil) { log(.warn, message, args) }
    public func error(_ message: String, _ args: [String: Any?]? = nil) { log(.error, message, args) }

    private func log(_ at: LogLevel, _ message: String, _ args: [String: Any?]?) {
        guard at != .silent, at >= level else { return }
        var line = "[purpleume] " + Redactor.redact(string: message)
        if let args = args, !args.isEmpty {
            line += " " + Redactor.render(Redactor.redact(args))
        }
        sink(at, line)
    }
}
