import Foundation

/// Decides what leaves the device for an element identifier: a tap's `element_id` (`TapIds` is the same type) and a session
/// replay node's `data-tk-id` (`ReplayConfiguration.replayIds`). Never from the element's text.
///
/// - `.automatic`: an id is sent when it *looks like* a constant: starts with a letter, then letters, digits and
///   `_ . : -`, at most 64 characters, no run of four or more digits, no generated-looking segment (UUID, hash), no `@`, and
///   unchanged by the core's `TelemetryScrub`. It cannot tell `alert-cry-Nursery` from a constant: not safe for replay.
/// - `.none`: every id is `[masked]` (the default of session replay).
/// - `.allowList`: an id in `literals` is sent as is; one matching a template (`monitor-tile-*`, `*` matches any text) is
///   sent as the template; every other id is `[masked]`. Recommended when identifiers can embed user data.
public enum ElementIds: Sendable, Equatable {
    case automatic
    case none
    case allowList(literals: Set<String>, templates: [String] = [])

    /// Sent for an id that is not allowed
    public static let masked = "[masked]"

    /// What to send as `element_id` for `id` (nil or empty: no id)
    public func resolve(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "" }
        switch self {
        case .automatic:
            return Self.looksConstant(id) ? id : Self.masked
        case .none:
            return Self.masked
        case .allowList(let literals, let templates):
            if literals.contains(id) { return id }
            return templates.first { Self.glob($0, matches: id) } ?? Self.masked
        }
    }

    /// True when `id` is listed (`.allowList`: a literal or a template match). `.automatic` and `.none` list nothing, so they
    /// never match: used for allow-lists such as `ReplayConfiguration.unmaskedIdentifiers`.
    public func matches(_ id: String?) -> Bool {
        guard let id, !id.isEmpty, case .allowList(let literals, let templates) = self else { return false }
        return literals.contains(id) || templates.contains { Self.glob($0, matches: id) }
    }

    /// True for an id that looks like a constant (see `.automatic`)
    public static func looksConstant(_ id: String) -> Bool {
        let scalars = Array(id.unicodeScalars)
        guard (1...64).contains(scalars.count), let first = scalars.first, isLetter(first) else { return false }
        var digits = 0
        for scalar in scalars {
            guard isLetter(scalar) || isDigit(scalar) || "_.:-".unicodeScalars.contains(scalar) else { return false }
            digits = isDigit(scalar) ? digits + 1 : 0
            if digits >= 4 { return false }
        }
        guard !looksGenerated(scalars) else { return false }
        return TelemetryScrub.default.text(id) == id
    }

    /// A segment (between `_ . : -`) of six or more characters that mixes letters and digits, or of eight or more hex
    /// characters with a digit, is a generated id (UUID, hash, token), not a name.
    private static func looksGenerated(_ scalars: [Unicode.Scalar]) -> Bool {
        let separators = "_.:-".unicodeScalars
        for segment in scalars.split(whereSeparator: { separators.contains($0) }) {
            let hasDigit = segment.contains(where: isDigit)
            let hasLetter = segment.contains(where: isLetter)
            if segment.count >= 6, hasDigit, hasLetter { return true }
            if segment.count >= 8, hasDigit, segment.allSatisfy({ isDigit($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }) { return true }
        }
        return false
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

/// The name of this policy for taps; the same type as `ElementIds`.
public typealias TapIds = ElementIds
