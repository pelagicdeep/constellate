import Foundation
import Metal

// The graph shaders live in GraphShaders.metal (single source of truth).
// Xcode builds compile it into the app's default.metallib at build time; the
// CLT-only SPM dev harness has no Metal toolchain, so there the file ships as
// a bundle resource and compiles at runtime with makeLibrary(source:).
func makeGraphLibrary(device: MTLDevice) -> MTLLibrary? {
    if let lib = device.makeDefaultLibrary(), lib.functionNames.contains("starVertex") {
        RenderLog.trace("makeGraphLibrary: using precompiled default.metallib")
        return lib
    }
    #if SWIFT_PACKAGE
    guard let url = Bundle.module.url(forResource: "GraphShaders", withExtension: "metal"),
          let source = try? String(contentsOf: url, encoding: .utf8) else {
        RenderLog.error("makeGraphLibrary: GraphShaders.metal missing from bundle resources")
        return nil
    }
    do {
        let lib = try device.makeLibrary(source: source, options: nil)
        RenderLog.trace("makeGraphLibrary: runtime-compiled bundled source")
        return lib
    } catch {
        RenderLog.error("makeGraphLibrary: runtime shader compile FAILED: \(error)")
        return nil
    }
    #else
    RenderLog.error("makeGraphLibrary: no default.metallib with graph functions in the app bundle")
    return nil
    #endif
}
