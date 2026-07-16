import Foundation

// Helpers that reproduce the JavaScript semantics the web reference relies on.
// Conversation IDs must hash identically to index.html so snapshots interoperate,
// which is why these operate on UTF-16 code units like JS strings do.

/// djb2 over UTF-16 code units, mod 2^32, rendered base-36 — identical to `hashId` in index.html.
public func hashId(_ s: String) -> String {
    var h: UInt32 = 5381
    for u in s.utf16 {
        h = h &* 33 &+ UInt32(u)
    }
    return String(h, radix: 36)
}

/// JS `Math.round`: half-up toward +infinity.
@inline(__always)
func jsRound(_ x: Double) -> Double {
    (x + 0.5).rounded(.down)
}

/// The set JS `\s` matches (WhiteSpace + LineTerminator productions).
let jsWhitespaceScalars: Set<Unicode.Scalar> = {
    var s: Set<Unicode.Scalar> = [
        "\u{09}", "\u{0A}", "\u{0B}", "\u{0C}", "\u{0D}", " ",
        "\u{A0}", "\u{1680}", "\u{2028}", "\u{2029}", "\u{202F}", "\u{205F}", "\u{3000}", "\u{FEFF}"
    ]
    for v in 0x2000...0x200A { s.insert(Unicode.Scalar(v)!) }
    return s
}()

@inline(__always)
func isJSWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    jsWhitespaceScalars.contains(scalar)
}

/// JS `text.split(/\s+/).length` — n separator runs yield n+1 pieces, including
/// empty leading/trailing pieces ("" splits to [""], i.e. 1).
public func jsWordCount(_ text: String) -> Int {
    var runs = 0
    var inRun = false
    for scalar in text.unicodeScalars {
        if isJSWhitespace(scalar) {
            if !inRun { runs += 1; inRun = true }
        } else {
            inRun = false
        }
    }
    return runs + 1
}

/// JS `String.prototype.trim` trims the same \s set.
public func jsTrim(_ s: String) -> String {
    let scalars = Array(s.unicodeScalars)
    var start = 0
    var end = scalars.count
    while start < end, isJSWhitespace(scalars[start]) { start += 1 }
    while end > start, isJSWhitespace(scalars[end - 1]) { end -= 1 }
    if start == 0 && end == scalars.count { return s }
    var view = String.UnicodeScalarView()
    view.append(contentsOf: scalars[start..<end])
    return String(view)
}

/// JS `s.slice(0, end)` over UTF-16 code units.
public func jsSlicePrefix(_ s: String, _ end: Int) -> String {
    let units = Array(s.utf16)
    if units.count <= end { return s }
    return String(decoding: units.prefix(max(0, end)), as: UTF16.self)
}

/// JS `String.prototype.length` (UTF-16 code units).
public func jsLength(_ s: String) -> Int { s.utf16.count }

/// JS ToString for a number: integers < 1e21 print as plain decimals.
public func jsNumberString(_ d: Double) -> String {
    if d.rounded() == d && abs(d) < 1e15 {
        return String(Int64(d))
    }
    return "\(d)"
}

/// JS ToString for the loosely-typed values that appear in id hashes.
public func jsString(_ value: Any?) -> String {
    switch value {
    case nil: return ""
    case let s as String: return s
    case let b as Bool: return b ? "true" : "false"
    case let n as NSNumber: return jsNumberString(n.doubleValue)
    default: return ""
    }
}

/// JS truthiness for JSON values ("" and 0 are falsy).
public func jsTruthy(_ value: Any?) -> Bool {
    switch value {
    case nil: return false
    case let s as String: return !s.isEmpty
    case let b as Bool: return b
    case let n as NSNumber:
        let d = n.doubleValue
        return d != 0 && !d.isNaN
    case is NSNull: return false
    default: return true
    }
}

// MARK: - toMs

private let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private let isoPlain: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()
private func makeFormatter(_ format: String, utc: Bool) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = format
    if utc { f.timeZone = TimeZone(identifier: "UTC") }
    return f
}
// Date.parse treats a bare date as UTC and a date-time without zone as local time.
private let dateOnlyUTC = makeFormatter("yyyy-MM-dd", utc: true)
private let dateTimeLocal = makeFormatter("yyyy-MM-dd'T'HH:mm:ss", utc: false)
private let dateTimeFractionalLocal = makeFormatter("yyyy-MM-dd'T'HH:mm:ss.SSS", utc: false)
private let dateTimeSpaceLocal = makeFormatter("yyyy-MM-dd HH:mm:ss", utc: false)

/// Parses the date shapes that appear in provider exports, mirroring `Date.parse`.
public func parseDateMs(_ s: String) -> Double? {
    let t = s.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return nil }
    if let d = isoFractional.date(from: t) { return d.timeIntervalSince1970 * 1000 }
    if let d = isoPlain.date(from: t) { return d.timeIntervalSince1970 * 1000 }
    if let d = dateOnlyUTC.date(from: t) { return d.timeIntervalSince1970 * 1000 }
    if let d = dateTimeFractionalLocal.date(from: t) { return d.timeIntervalSince1970 * 1000 }
    if let d = dateTimeLocal.date(from: t) { return d.timeIntervalSince1970 * 1000 }
    if let d = dateTimeSpaceLocal.date(from: t) { return d.timeIntervalSince1970 * 1000 }
    return nil
}

/// Port of `toMs` in index.html: numbers > 3e10 are already ms, smaller numbers
/// are seconds; strings go through date parsing; anything else is 0.
public func toMs(_ value: Any?) -> Double {
    guard let value else { return 0 }
    if value is NSNull { return 0 }
    if let n = value as? NSNumber, !(value is Bool) {
        let t = n.doubleValue
        return t > 3e10 ? jsRound(t) : jsRound(t * 1000)
    }
    if let d = value as? Double {
        return d > 3e10 ? jsRound(d) : jsRound(d * 1000)
    }
    if let i = value as? Int {
        let t = Double(i)
        return t > 3e10 ? t : t * 1000
    }
    if let s = value as? String {
        return parseDateMs(s) ?? 0
    }
    return 0
}

/// `fmtDate` from index.html: ISO date or an em dash.
public func fmtDate(_ ms: Double) -> String {
    guard ms != 0 else { return "—" }
    let f = makeFormatter("yyyy-MM-dd", utc: true)
    return f.string(from: Date(timeIntervalSince1970: ms / 1000))
}

/// ISO-8601 with milliseconds (what `new Date().toISOString()` produces).
public func isoString(_ ms: Double) -> String {
    let f = makeFormatter("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", utc: true)
    return f.string(from: Date(timeIntervalSince1970: ms / 1000))
}
