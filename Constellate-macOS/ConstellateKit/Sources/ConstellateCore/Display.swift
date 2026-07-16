import Foundation

/// Bound the cost of rendering pathological text in the reader. SwiftUI `Text`
/// typesets synchronously on the main thread, so a multi-hundred-kilobyte
/// message — or a kilometer-long single line of minified code or base64 —
/// freezes the app for seconds to minutes (one CoreText typesetter pass over
/// the whole string, with font-fallback cascades). Storage, linking, snapshot
/// export, and Copy as Markdown always keep the full text; only the inspector
/// clamps what it hands to `Text`.
///
/// - `maxLength`: total character budget; excess characters are dropped.
/// - `maxLineLength`: optional per-line cap for non-wrapping (code) panels,
///   which otherwise get an intrinsic width of the longest line. A clamped
///   line ends in " …".
/// Returns the clamped text and how many characters were dropped.
public func clampForDisplay(_ text: String, maxLength: Int, maxLineLength: Int? = nil) -> (text: String, dropped: Int) {
    if text.count <= maxLength && maxLineLength == nil { return (text, 0) }
    var out = String()
    out.reserveCapacity(min(text.count, maxLength) + 16)
    var total = 0
    var dropped = 0
    var lineLength = 0
    var lineClamped = false
    for ch in text {
        if ch == "\n" {
            lineLength = 0
            lineClamped = false
            if total < maxLength {
                out.append(ch)
                total += 1
            } else {
                dropped += 1
            }
            continue
        }
        if total >= maxLength {
            dropped += 1
            continue
        }
        if let m = maxLineLength, lineLength >= m {
            if !lineClamped {
                out += " …"
                lineClamped = true
            }
            dropped += 1
            continue
        }
        out.append(ch)
        total += 1
        lineLength += 1
    }
    return (out, dropped)
}
