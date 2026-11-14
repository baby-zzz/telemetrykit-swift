import Foundation
import TelemetryKit

/// Decides what is sent as a tap's `element_id`, from the element's accessibility identifier (never from its text).
///
/// - `.automatic` (default): an id is sent when it looks like a constant: starts with a letter, then letters, digits and
///   `_ . : -`, at most 64 characters, no run of four or more digits, no `@`, and unchanged by the core's `TelemetryScrub`.
///   Anything else is sent as `[masked]`; no id is sent as an empty string, so gaps show up in the data.
/// - `.allowList`: an id in `literals` is sent as is; one matching a template (`monitor-tile-*`, `*` matches any text) is
///   sent as the template; every other id is `[masked]`. Recommended when identifiers can embed user data.
public enum TapIds: Sendable, Equatable {
    case automatic
    case allowList(literals: Set<String>, templates: [String] = [])

    /// Sent for an id that is not allowed
    public static let masked = "[masked]"

    /// What to send as `element_id` for `id` (nil or empty: no id)
    public func resolve(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "" }
        switch self {
        case .automatic:
            return Self.looksConstant(id) ? id : Self.masked
        case .allowList(let literals, let templates):
            if literals.contains(id) { return id }
            return templates.first { Self.glob($0, matches: id) } ?? Self.masked
        }
    }

    static func looksConstant(_ id: String) -> Bool {
        let scalars = Array(id.unicodeScalars)
        guard (1...64).contains(scalars.count), let first = scalars.first, isLetter(first) else { return false }
        var digits = 0
        for scalar in scalars {
            guard isLetter(scalar) || isDigit(scalar) || "_.:-".unicodeScalars.contains(scalar) else { return false }
            digits = isDigit(scalar) ? digits + 1 : 0
            if digits >= 4 { return false }
        }
        return TelemetryScrub.default.text(id) == id
    }

    private static func isLetter(_ s: Unicode.Scalar) -> Bool { ("a"..."z").contains(s) || ("A"..."Z").contains(s) }
    private static func isDigit(_ s: Unicode.Scalar) -> Bool { ("0"..."9").contains(s) }

    /// `*` matches any run of characters (also none); everything else literally
    static func glob(_ pattern: String, matches text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "*" {
                star = pi
                mark = ti
                pi += 1
            } else if pi < p.count, p[pi] == t[ti] {
                pi += 1
                ti += 1
            } else if star >= 0 {
                pi = star + 1
                mark += 1
                ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}
