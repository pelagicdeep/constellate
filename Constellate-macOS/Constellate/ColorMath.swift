import AppKit
import simd

// OKLab color math (Björn Ottosson's reference constants). Continuous data is
// rendered as a two-anchor ramp interpolated here rather than in raw RGB, so
// the ramp reads as ordered lightness/chroma instead of a hue accident, and
// the node-brightness slider scales perceived lightness (L), not channels.

private func srgbToLinear(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
private func linearToSrgb(_ c: Float) -> Float { c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }

func srgbToOKLab(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
    let r = srgbToLinear(rgb.x), g = srgbToLinear(rgb.y), b = srgbToLinear(rgb.z)
    let l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
    let m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
    let s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
    let l3 = cbrt(l), m3 = cbrt(m), s3 = cbrt(s)
    return SIMD3(0.2104542553 * l3 + 0.7936177850 * m3 - 0.0040720468 * s3,
                 1.9779984951 * l3 - 2.4285922050 * m3 + 0.4505937099 * s3,
                 0.0259040371 * l3 + 0.7827717662 * m3 - 0.8086757660 * s3)
}

func oklabToSrgb(_ lab: SIMD3<Float>) -> SIMD3<Float> {
    let l3 = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z
    let m3 = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z
    let s3 = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z
    let l = l3 * l3 * l3, m = m3 * m3 * m3, s = s3 * s3 * s3
    let r = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    let g = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    let b = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
    return SIMD3(min(1, max(0, linearToSrgb(r))),
                 min(1, max(0, linearToSrgb(g))),
                 min(1, max(0, linearToSrgb(b))))
}

/// Perceptually even mix of two sRGB anchors at position t ∈ [0, 1].
func oklabMix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
    oklabToSrgb(srgbToOKLab(a) * (1 - t) + srgbToOKLab(b) * t)
}

/// Scale perceived lightness — the node-brightness slider.
func oklabLumScaled(_ rgb: SIMD3<Float>, _ scale: Float) -> SIMD3<Float> {
    guard scale != 1 else { return rgb }
    var lab = srgbToOKLab(rgb)
    lab.x = min(1.5, lab.x * scale)
    return oklabToSrgb(lab)
}

extension NSColor {
    var srgbVector: SIMD3<Float> {
        let c = usingColorSpace(.sRGB) ?? self
        return SIMD3(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
    }

    var hexRGBString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02x%02x%02x",
                      Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }

    convenience init?(hexRGBString: String) {
        var s = hexRGBString.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = Int(s, radix: 16) else { return nil }
        self.init(hexRGB: v)
    }
}
