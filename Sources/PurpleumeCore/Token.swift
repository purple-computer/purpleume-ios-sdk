import Foundation

/// The claims the client reads. Nothing is verified here: only the server can.
public struct TokenClaims: Equatable, Sendable {
    public let region: String
    public let room: String?
    /// Expiry in ms since the epoch, when the token has one.
    public let expiresAtMs: Double?

    public init(region: String, room: String?, expiresAtMs: Double?) {
        self.region = region
        self.room = room
        self.expiresAtMs = expiresAtMs
    }
}

/// Reading connection tokens and deriving the server URL (protocol sections 1 and 2).
public enum Token {
    /// `^([a-z]{3}[0-9]?|global)$`
    public static func isRegionId(_ s: String) -> Bool {
        if s == "global" { return true }
        let scalars = Array(s.unicodeScalars)
        guard scalars.count == 3 || scalars.count == 4 else { return false }
        for i in 0..<3 {
            guard scalars[i].value >= 97, scalars[i].value <= 122 else { return false }
        }
        if scalars.count == 4 {
            guard scalars[3].value >= 48, scalars[3].value <= 57 else { return false }
        }
        return true
    }

    static func base64URLDecode(_ segment: String) -> Data? {
        var b64 = segment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: b64)
    }

    /// Read the claims of a connection token.
    /// - Throws: `invalidToken` when it is not a JWT or carries no valid region.
    public static func decode(_ token: String) throws -> TokenClaims {
        guard !token.isEmpty else {
            throw PurpleumeError(.invalidToken, "the connection token must be a non-empty string")
        }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty else {
            throw PurpleumeError(.invalidToken, "the connection token is not a JWT")
        }
        // Errors below never include the payload or the token itself.
        guard let data = base64URLDecode(String(parts[1])),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
            throw PurpleumeError(.invalidToken, "the connection token payload cannot be decoded")
        }
        guard let claims = json as? [String: Any] else {
            throw PurpleumeError(.invalidToken, "the connection token payload is not an object")
        }
        guard let region = claims["region"] as? String, isRegionId(region) else {
            throw PurpleumeError(.invalidToken, "the connection token carries no region")
        }
        var expiresAtMs: Double?
        // A JSON boolean must not be read as a number.
        if let exp = claims["exp"] as? NSNumber, !isJSONBoolean(exp), exp.doubleValue.isFinite {
            expiresAtMs = exp.doubleValue * 1000
        }
        return TokenClaims(region: region, room: claims["room"] as? String, expiresAtMs: expiresAtMs)
    }

    /// JSONSerialization returns booleans as NSNumber. On Apple platforms they are the
    /// CFBoolean singletons; elsewhere (swift-corelibs-foundation, used for the Linux check
    /// of this target) CoreFoundation's type functions are not exported, so compare the
    /// ObjC type encoding instead ("c" is BOOL/char).
    static func isJSONBoolean(_ n: NSNumber) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(n) == CFBooleanGetTypeID()
        #else
        return n === NSNumber(value: true) || n === NSNumber(value: false)
            || String(cString: n.objCType) == "c"
        #endif
    }

    /// Server URL for a region (protocol section 1).
    public static func regionURL(_ region: String) -> URL {
        // The region was validated to be [a-z]{3}[0-9]? or `global`, so this always parses.
        return URL(string: "wss://\(region).rtc.purpleume.com/rtc?v=1")!
    }

    /// Normalise an `rtcUrl` override: http(s) becomes ws(s), a bare origin gets the `/rtc`
    /// path, and the protocol version is always `v=1`.
    public static func overrideURL(_ rtcUrl: String) throws -> URL {
        guard var comps = URLComponents(string: rtcUrl), let scheme = comps.scheme?.lowercased(),
              let host = comps.host, !host.isEmpty else {
            throw PurpleumeError(.invalidRequest, "rtcUrl is not a valid URL")
        }
        switch scheme {
        case "http": comps.scheme = "ws"
        case "https": comps.scheme = "wss"
        case "ws", "wss": comps.scheme = scheme
        default: throw PurpleumeError(.invalidRequest, "rtcUrl must be a ws(s) or http(s) URL")
        }
        if comps.path.isEmpty || comps.path == "/" { comps.path = "/rtc" }
        var items = (comps.queryItems ?? []).filter { $0.name != "v" }
        items.append(URLQueryItem(name: "v", value: "1"))
        comps.queryItems = items
        comps.fragment = nil
        guard let url = comps.url else { throw PurpleumeError(.invalidRequest, "rtcUrl is not a valid URL") }
        return url
    }

    /// Where to connect for a token, honouring an override.
    public static func resolveURL(_ claims: TokenClaims, rtcUrl: String?) throws -> URL {
        if let rtcUrl = rtcUrl, !rtcUrl.isEmpty { return try overrideURL(rtcUrl) }
        return regionURL(claims.region)
    }

    /// True when the token is past its expiry by the local clock. The server allows 30 s of
    /// skew, so only a clearly expired token is reported.
    public static func isExpired(_ claims: TokenClaims, nowMs: Double) -> Bool {
        guard let exp = claims.expiresAtMs else { return false }
        return nowMs >= exp
    }
}
