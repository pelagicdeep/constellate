import Foundation
import AppKit
import SceneKit
import Metal
import simd
import ConstellateCore

/// Headless end-to-end verification: import the real cowork export, link it,
/// render offscreen snapshots of the galaxy layout, the mid-layout transition,
/// and the axes layout, benchmark a 10k-node universe, and write a JSON report.
/// Drives the exact same GraphSceneController the window uses.
/// Tiny mutex box for the folder-sync check.
final class Locked<T>: @unchecked Sendable {
    private var storage: T
    private let lock = NSLock()
    init(_ value: T) { storage = value }
    var value: T {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
    func mutate(_ body: (inout T) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&storage)
    }
}

enum VerifyRunner {
    static func run(outputDir: URL, importFile: String?) {
        var report: [String: Any] = [:]
        var failures: [String] = []
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // 1 — import
        let path = importFile ?? defaultCoworkPath()
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            fail("could not read \(path)")
            return
        }
        let convs = parseUniversal(json)
        report["importedConversations"] = convs.count
        report["conversationIds"] = convs.map(\.id)
        if convs.count != 12 { failures.append("expected 12 conversations, got \(convs.count)") }

        // 2 — link + axes
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let (clusters, byConv) = buildClusters(convCount: convs.count, edges: link.edges, vecs: link.vecs)
        let pca = pcaProject(link.vecs)
        guard let axes = computeAxesLayout(convs: convs, pca: pca) else {
            fail("axes layout unavailable")
            return
        }
        report["edges"] = link.edges.map { [$0.a, $0.b, $0.w] }
        report["clusters"] = clusters.map { ["label": $0.label, "size": $0.members.count] }
        report["ax1"] = ["pos": pca.ax1.pos, "neg": pca.ax1.neg]
        report["ax2"] = ["pos": pca.ax2.pos, "neg": pca.ax2.neg]
        if Set(pca.ax1.pos).isSubset(of: Set(pca.ax1.neg)) { failures.append("degenerate PCA poles") }

        // 3 — scene
        guard let device = MTLCreateSystemDefaultDevice() else {
            fail("no Metal device")
            return
        }
        let controller = GraphSceneController()
        controller.attachOffscreen(device: device)
        controller.scene.background.contents = NSColor(hexRGB: 0x0a0a0c)
        controller.updateViewport(size: CGSize(width: 1280, height: 800))
        var state = makeState(convs: convs, edges: link.edges, byConv: byConv, axes: axes)
        state.layoutMode = .galaxy
        controller.apply(state: state)

        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = controller.scene
        renderer.pointOfView = controller.cameraNode
        renderer.autoenablesDefaultLighting = false
        let size = CGSize(width: 1280, height: 800)

        func snapshot(_ name: String) {
            let image = renderer.snapshot(atTime: CACurrentMediaTime(), with: size, antialiasingMode: .multisampling4X)
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                failures.append("snapshot \(name) failed")
                return
            }
            try? png.write(to: outputDir.appendingPathComponent("\(name).png"))
        }

        // galaxy: settle the force layout, then shoot
        for _ in 0..<300 { controller.renderTick(time: CACurrentMediaTime()) }
        controller.fitView()
        controller.renderTick(time: CACurrentMediaTime())
        let galaxyPositions = controller.displayPositions
        report["galaxySpread"] = spread(galaxyPositions)
        snapshot("galaxy")

        // transition: flip to axes, capture mid-tween (~0.35 s of the 0.7 s ease)
        state.layoutMode = .axes
        controller.apply(state: state)
        let flip = CACurrentMediaTime()
        while CACurrentMediaTime() - flip < 0.35 {
            controller.renderTick(time: CACurrentMediaTime())
        }
        let midPositions = controller.displayPositions
        snapshot("transition")

        // axes: let the tween finish, then frame the axes tripod
        while CACurrentMediaTime() - flip < 0.9 {
            controller.renderTick(time: CACurrentMediaTime())
        }
        controller.orbit.target = SIMD3(0, 0, 0)
        controller.orbit.r = 1250
        controller.orbit.phi = 1.25
        controller.orbit.theta = 0.45
        controller.renderTick(time: CACurrentMediaTime())
        let axesPositions = controller.displayPositions
        snapshot("axes")

        // the tween must actually move through space, and land on the targets
        let moved = zip(galaxyPositions, axesPositions).contains { simd_distance($0, $1) > 1 }
        if !moved { failures.append("layout transition did not move nodes") }
        var maxLandingError: Float = 0
        for (p, t) in zip(axesPositions, axes.targets) {
            maxLandingError = max(maxLandingError, simd_distance(p, t))
        }
        report["axesLandingError"] = Double(maxLandingError)
        if maxLandingError > 0.5 { failures.append("axes layout landed \(maxLandingError) units off target") }

        // 3a½ — index-staleness regression: hiding a batch of conversations
        // must leave NO derived state pointing past the new bounds, and the
        // view-facing accessor must return nil for stale indices, never trap.
        verifyIndexSafety(failures: &failures, report: &report)

        // 3b — orbit ORTHOGONALITY probes, on the RAW camera angles. The old
        // probe projected a scene point to the screen and checked follow
        // direction — a transposed or rolled mapping can pass that, which is
        // exactly how the crossed-axes bug survived two rounds. The contract,
        // asserted by construction: horizontal cursor delta drives AZIMUTH
        // only; vertical drives ELEVATION only; the horizon stays level
        // through a full azimuth revolution; and the signs match the web
        // reference (theta -= dx, phi -= dy: a downward drag RAISES the
        // camera toward top-down).
        let savedOrbit = controller.orbit
        var probeState = state
        probeState.invertOrbitX = false
        probeState.invertOrbitY = false
        controller.apply(state: probeState)

        // purely horizontal drag: azimuth moves, elevation does NOT
        controller.orbit = savedOrbit
        controller.orbitBy(dxCSS: 200, dyCSS: 0)
        let hTheta = controller.orbit.theta - savedOrbit.theta
        let hPhi = controller.orbit.phi - savedOrbit.phi
        if abs(hTheta) < 1e-4 { failures.append("horizontal drag produced no azimuth change") }
        if abs(hPhi) > 1e-6 { failures.append("horizontal drag leaked into elevation (Δphi=\(hPhi))") }
        if hTheta >= 0 { failures.append("rightward drag moved azimuth the wrong way (web: theta -= dx)") }

        // purely vertical drag: elevation moves, azimuth does NOT; dragging
        // down (dyCSS > 0) must RAISE the camera (phi decreases)
        controller.orbit = savedOrbit
        controller.orbitBy(dxCSS: 0, dyCSS: 150)
        let vTheta = controller.orbit.theta - savedOrbit.theta
        let vPhi = controller.orbit.phi - savedOrbit.phi
        if abs(vPhi) < 1e-4 { failures.append("vertical drag produced no elevation change") }
        if abs(vTheta) > 1e-6 { failures.append("vertical drag leaked into azimuth (Δtheta=\(vTheta))") }
        if vPhi >= 0 { failures.append("downward drag lowered the camera; it must rise toward top-down") }

        // the horizon must stay LEVEL through 360° of azimuth: the camera's
        // world right vector keeps zero Y (roll-free). This is the assertion
        // that catches an unlocked up-vector — the true cause of the
        // transposed-feeling axes.
        controller.orbit = savedOrbit
        var maxHorizonTilt: Float = 0
        for _ in 0..<64 {
            controller.orbitBy(dxCSS: Float(2 * Float.pi / 0.0044 / 64), dyCSS: 0)
            let right = controller.cameraNode.simdWorldRight
            maxHorizonTilt = max(maxHorizonTilt, abs(right.y))
        }
        if maxHorizonTilt > 1e-3 {
            failures.append("horizon rolls during azimuth sweep (max right.y = \(maxHorizonTilt)) — up-vector not locked to world-up")
        }

        // true top-down must be reachable: a long downward drag pins phi at
        // the clamp, fractionally short of the exact pole — and the gesture
        // must not stick there (a following upward drag moves immediately)
        controller.orbit = savedOrbit
        controller.orbitBy(dxCSS: 0, dyCSS: 4000)
        let phiFloor = controller.orbit.phi
        if phiFloor > 0.011 { failures.append("top-down unreachable: phi clamps at \(phiFloor)") }
        let downness = cos(phiFloor)
        if downness < 0.9999 { failures.append("top-down view not vertical enough (cos phi = \(downness))") }
        controller.orbitBy(dxCSS: 0, dyCSS: -50)
        if controller.orbit.phi <= phiFloor { failures.append("gesture sticks at the top-down limit") }
        // and the bottom-up limit symmetrically
        controller.orbit = savedOrbit
        controller.orbitBy(dxCSS: 0, dyCSS: -4000)
        let phiCeil = controller.orbit.phi
        if phiCeil < Float.pi - 0.011 { failures.append("bottom-up unreachable: phi clamps at \(phiCeil)") }

        // invert toggles flip exactly one axis each, still on raw angles
        controller.orbit = savedOrbit
        probeState.invertOrbitX = true
        controller.apply(state: probeState)
        controller.orbitBy(dxCSS: 200, dyCSS: 0)
        if (controller.orbit.theta - savedOrbit.theta) * hTheta >= 0 {
            failures.append("invert horizontal did not flip azimuth")
        }
        controller.orbit = savedOrbit
        probeState.invertOrbitX = false
        probeState.invertOrbitY = true
        controller.apply(state: probeState)
        controller.orbitBy(dxCSS: 0, dyCSS: 150)
        if (controller.orbit.phi - savedOrbit.phi) * vPhi >= 0 {
            failures.append("invert vertical did not flip elevation")
        }
        controller.orbit = savedOrbit
        controller.apply(state: state)

        // pan + zoom keep their screen-space follow checks
        func projected(_ world: SIMD3<Float>) -> CGPoint {
            _ = renderer.snapshot(atTime: CACurrentMediaTime(), with: size, antialiasingMode: .none)
            let p = renderer.projectPoint(SCNVector3(world.x, world.y, world.z))
            return CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        }
        let camNow = controller.cameraNode.position
        let toCamera = simd_normalize(SIMD3<Float>(Float(camNow.x), Float(camNow.y), Float(camNow.z)) - controller.orbit.target)
        let frontPoint = controller.orbit.target + toCamera * 300
        let p0 = projected(frontPoint)
        controller.panBy(dxCSS: 150, dyCSS: 0)
        let pPan = projected(frontPoint)
        controller.orbit = savedOrbit
        controller.zoomBy(deltaY: -200)
        let zoomedR = controller.orbit.r
        controller.orbit = savedOrbit

        report["orbitProbe"] = [
            "horizontal": ["dTheta": Double(hTheta), "dPhi": Double(hPhi)],
            "vertical": ["dTheta": Double(vTheta), "dPhi": Double(vPhi)],
            "maxHorizonTilt": Double(maxHorizonTilt),
            "phiFloor": Double(phiFloor),
            "phiCeil": Double(phiCeil),
            "phiRange": [Double(GraphSceneController.phiMin), Double(GraphSceneController.phiMax)],
        ]
        report["controlProbe"] = [
            "panRightDx": Double(pPan.x - p0.x),
            "zoomInDr": Double(zoomedR - savedOrbit.r),
        ]
        if pPan.x <= p0.x { failures.append("pan inverted: drag right moved scene left") }
        if zoomedR >= savedOrbit.r { failures.append("zoom inverted: negative deltaY should zoom in") }
        let midMatchesEither = zip(midPositions, axes.targets).allSatisfy { simd_distance($0, $1) < 0.5 }
            || zip(midPositions, galaxyPositions).allSatisfy { simd_distance($0, $1) < 0.5 }
        if midMatchesEither { failures.append("transition snapshot shows no intermediate state") }

        // 4 — folder watching: drop the export into a watched dir, expect an
        // import callback and a constellate-snapshot.json write-back
        report["folderSync"] = verifyFolderSync(exportData: data, convs: convs, failures: &failures)

        // 5 — 10k-node performance: sim tick + offscreen frame time
        report["benchmark10k"] = benchmark10k(device: device)

        report["failures"] = failures
        report["ok"] = failures.isEmpty
        let out = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try? out?.write(to: outputDir.appendingPathComponent("report.json"))
        print(failures.isEmpty ? "VERIFY OK" : "VERIFY FAILED: \(failures.joined(separator: "; "))")
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data("VERIFY FAILED: \(message)\n".utf8))
        exit(1)
    }

    // MARK: - corpus stats / full-scale render (headless diagnostics)

    private static func loadCorpus(_ path: String) -> ([Conversation], LinkResult, [Cluster], [Int])? {
        // the app's real import walker: files, folders and archives all work,
        // and failures print their specific reasons instead of vanishing
        let batch = importURL(URL(fileURLWithPath: path))
        for e in batch.errors { print("import error: \(e)") }
        let convs = mergeConversations(existing: [], incoming: batch.results.flatMap(\.result.convs)).merged
        guard !convs.isEmpty else { return nil }
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let (clusters, byConv) = buildClusters(convCount: convs.count, edges: link.edges, vecs: link.vecs)
        return (convs, link, clusters, byConv)
    }

    static func stats(path: String) {
        guard let (convs, link, clusters, _) = loadCorpus(path) else { fail("could not parse \(path)"); return }
        // Cross-engine note: at fixture scale Swift output is bit-identical to
        // the JS reference. At thousands of nodes, near-tied candidate scores
        // can order differently between engines because Math.log (V8) and
        // log (Apple libm) differ by an ULP on some inputs; counts and weights
        // still agree, only which of interchangeable tied partners wins.
        if let dump = ProcessInfo.processInfo.environment["CONSTELLATE_DUMP_EDGES"] {
            let lines = link.edges
                .sorted { $0.a != $1.a ? $0.a < $1.a : $0.b < $1.b }
                .map { "\($0.a) \($0.b) \(String(format: "%.9f", $0.w))" }
            try? (lines.joined(separator: "\n") + "\n").write(toFile: dump, atomically: true, encoding: .utf8)
        }
        print("conversations:", convs.count)
        print("edges:", link.edges.count)
        print("clusters:", clusters.count)
        let sizes = clusters.map(\.members.count)
        print("largest:", sizes.prefix(5).map { "\($0) (\(String(format: "%.1f", 100 * Double($0) / Double(convs.count)))%)" }.joined(separator: ", "))
        for c in clusters.prefix(6) { print("  \(c.label) (\(c.members.count))") }
    }

    static func renderGalaxy(path: String, out: URL) {
        guard let (convs, link, clusters, byConv) = loadCorpus(path) else { fail("could not parse \(path)"); return }
        guard let device = MTLCreateSystemDefaultDevice() else { fail("no Metal device"); return }
        let pca = pcaProject(link.vecs)
        guard let axes = computeAxesLayout(convs: convs, pca: pca) else { fail("no axes"); return }
        let controller = GraphSceneController()
        controller.attachOffscreen(device: device)
        controller.scene.background.contents = NSColor(hexRGB: 0x0a0a0c)
        controller.updateViewport(size: CGSize(width: 1600, height: 1000))
        var state = makeState(convs: convs, edges: link.edges, byConv: byConv, axes: axes)
        state.layoutMode = .galaxy
        // cluster coloring, like the sidebar's color-by-cluster
        state.colors = (0..<convs.count).map { i in
            let ci = byConv[i]
            let ns = (ci >= 0 ? clusterPalette[clusterColorIndex(clusters[ci].label)]
                              : NSColor(hexRGB: 0x48484a)).usingColorSpace(.sRGB)!
            return SIMD4(Float(ns.redComponent), Float(ns.greenComponent), Float(ns.blueComponent), 1)
        }
        controller.apply(state: state)
        for _ in 0..<600 { controller.renderTick(time: CACurrentMediaTime()) }
        controller.fitView()
        controller.renderTick(time: CACurrentMediaTime())
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = controller.scene
        renderer.pointOfView = controller.cameraNode
        let image = renderer.snapshot(atTime: CACurrentMediaTime(), with: CGSize(width: 1600, height: 1000), antialiasingMode: .multisampling4X)
        if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: out)
            print("rendered \(convs.count) nodes, \(link.edges.count) edges → \(out.path)")
            print("spread:", spread(controller.displayPositions).map { String(format: "%.0f", $0) }.joined(separator: " × "))
        }
        if ProcessInfo.processInfo.environment["CONSTELLATE_DIM_TEST"] == "1" {
            state.dimOthers = true
            state.dimEdges = true
            state.emphasized = (0..<convs.count).map { $0 < 20 }
            state.bridge = (0, 1)
            controller.apply(state: state)
            controller.renderTick(time: CACurrentMediaTime())
            let dimImage = renderer.snapshot(atTime: CACurrentMediaTime(), with: CGSize(width: 1600, height: 1000), antialiasingMode: .multisampling4X)
            if let t = dimImage.tiffRepresentation, let r = NSBitmapImageRep(data: t),
               let p = r.representation(using: .png, properties: [:]) {
                let dimOut = out.deletingPathExtension().appendingPathExtension("dim.png")
                try? p.write(to: dimOut)
                print("dim-test render → \(dimOut.path)")
            }
        }
    }

    // MARK: - memory soak

    private static func currentRSSMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }

    /// Headless reproduction of the app's steady-state frame loop, printing RSS
    /// once per second so leaks show up as a monotone series. Env bisection:
    /// SOAK_APPLY=0 skips the per-frame apply(state:) (SwiftUI churn),
    /// SOAK_RENDER=0 skips the offscreen render, SOAK_REHEAT=1 keeps the sim hot.
    static func soak(seconds: Double) {
        let env = ProcessInfo.processInfo.environment
        let doApply = env["SOAK_APPLY"] != "0"
        let doRender = env["SOAK_RENDER"] != "0"
        let keepHot = env["SOAK_REHEAT"] == "1"
        let churnRebuild = env["SOAK_REBUILD"] == "1"   // full universe rebuild every 60 frames

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: defaultCoworkPath())),
              let json = try? JSONSerialization.jsonObject(with: data) else { fail("no cowork file"); return }
        let convs = parseUniversal(json)
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        let (_, byConv) = buildClusters(convCount: convs.count, edges: link.edges, vecs: link.vecs)
        let pca = pcaProject(link.vecs)
        guard let axes = computeAxesLayout(convs: convs, pca: pca),
              let device = MTLCreateSystemDefaultDevice() else { fail("soak setup failed"); return }

        let controller = GraphSceneController()
        controller.attachOffscreen(device: device)
        controller.updateViewport(size: CGSize(width: 1280, height: 800))
        var state = makeState(convs: convs, edges: link.edges, byConv: byConv, axes: axes)
        state.layoutMode = .galaxy
        controller.apply(state: state)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = controller.scene
        renderer.pointOfView = controller.cameraNode
        let size = CGSize(width: 1280, height: 800)

        print("soak: \(Int(seconds))s apply=\(doApply) render=\(doRender) reheat=\(keepHot)")
        print("t=0s rss=\(String(format: "%.1f", currentRSSMB()))MB")
        let start = CACurrentMediaTime()
        var lastReport = start
        var frames = 0
        while CACurrentMediaTime() - start < seconds {
            if doApply {
                state.hovered = frames % 2 == 0 ? frames % max(1, convs.count) : -1   // mimic hover churn
                if churnRebuild, frames % 60 == 0 { state.universeGeneration += 1 }
                controller.apply(state: state)
            }
            controller.renderTick(time: CACurrentMediaTime())
            if doRender {
                _ = renderer.snapshot(atTime: CACurrentMediaTime(), with: size, antialiasingMode: .none)
            }
            if keepHot, frames % 30 == 0 { controller.reheat(1) }
            frames += 1
            let now = CACurrentMediaTime()
            if now - lastReport >= 1 {
                lastReport = now
                print("t=\(Int(now - start))s rss=\(String(format: "%.1f", currentRSSMB()))MB frames=\(frames) simRunning=\(controller.simulationIsRunning)")
            }
            usleep(16_000)  // ~60/s, like the view's preferredFramesPerSecond
        }
        print("soak done: frames=\(frames) rss=\(String(format: "%.1f", currentRSSMB()))MB")
    }

    /// Repeats the full import cycle (parse → merge → sqlite upsert →
    /// rebuildAll → snapshot write) the way the folder watcher does on every
    /// rescan, printing RSS so retained-per-import growth is visible.
    @MainActor
    static func soakImport(iterations: Int) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("constellate-soak-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let model = AppModel(storePath: tmp.appendingPathComponent("soak.db").path)
        let cowork = URL(fileURLWithPath: defaultCoworkPath())
        print("import soak: \(iterations) cycles, rss0=\(String(format: "%.1f", currentRSSMB()))MB")
        for i in 1...iterations {
            var finished = false
            Task { @MainActor in
                await model.importFiles(urls: [cowork], origin: "soak")
                finished = true
            }
            while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            if i % 5 == 0 || i == iterations {
                print("import #\(i) rss=\(String(format: "%.1f", currentRSSMB()))MB convs=\(model.conversations.count)")
            }
        }
    }

    private static func defaultCoworkPath() -> String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()      // Constellate
            .deletingLastPathComponent()      // Constellate-macOS
            .appendingPathComponent("ConstellateKit/Tests/ConstellateCoreTests/Fixtures/cowork-synthetic.json")
            .path
    }

    private static func makeState(convs: [Conversation], edges: [Edge], byConv: [Int], axes: AxesLayout) -> GraphRenderState {
        var s = GraphRenderState()
        s.universeGeneration = 1
        s.titles = convs.map(\.title)
        s.radii = convs.map { nodeRadius(words: $0.words) }
        s.colors = convs.map { c in
            let ns = providerColor(c.provider).usingColorSpace(.sRGB)!
            return SIMD4(Float(ns.redComponent), Float(ns.greenComponent), Float(ns.blueComponent), 1)
        }
        s.visible = Array(repeating: true, count: convs.count)
        s.emphasized = Array(repeating: false, count: convs.count)
        s.edges = edges
        s.axes = axes
        s.communities = byConv
        s.reduceMotion = false
        return s
    }

    private static func spread(_ positions: [SIMD3<Float>]) -> [Double] {
        guard !positions.isEmpty else { return [] }
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        let d = hi - lo
        return [Double(d.x), Double(d.y), Double(d.z)]
    }

    /// `--stress-render [n]`: hammer the renderer's snapshot path — a
    /// background serial queue ticks frames (SceneKit's render-queue model)
    /// while this thread swaps shrinking/growing universes, moves the camera,
    /// resizes the viewport, reads positions and queues reheats. The pre-fix
    /// code traps within a few shrink cycles (stale edges × new positions);
    /// run under TSan to prove data-race freedom.
    static func stressRender(iterations: Int) {
        guard let device = MTLCreateSystemDefaultDevice() else { fail("no Metal device"); return }
        let controller = GraphSceneController()
        controller.attachOffscreen(device: device)
        controller.updateViewport(size: CGSize(width: 1280, height: 800))
        func makeUniverse(_ n: Int, gen: Int) -> GraphRenderState {
            var rng = JSRandom(seed: 11)
            var s = GraphRenderState()
            s.universeGeneration = gen
            s.layoutMode = .galaxy
            s.titles = (0..<n).map { "n\($0)" }
            s.radii = (0..<n).map { _ in Float(4 + rng.next() * 10) }
            s.colors = (0..<n).map { _ in SIMD4<Float>(0.8, 0.7, 0.6, 1) }
            s.visible = [Bool](repeating: true, count: n)
            s.emphasized = [Bool](repeating: false, count: n)
            // every node linked, including the last — stale-index tripwires
            s.edges = (0..<n).map { Edge(a: $0, b: ($0 * 7 + n - 1) % n, w: 0.4) }
            s.communities = [Int](repeating: 0, count: n)
            s.drawKey = "stress-\(gen)"
            return s
        }
        let stop = Locked<Bool>(false)
        let ticks = Locked<Int>(0)
        let renderQueue = DispatchQueue(label: "constellate.stress.render")
        renderQueue.async {
            while !stop.value {
                controller.renderTick(time: CACurrentMediaTime())
                ticks.mutate { $0 += 1 }
            }
        }
        for i in 0..<iterations {
            let n = i % 2 == 0 ? 800 : 173
            controller.apply(state: makeUniverse(n, gen: i + 1))
            controller.orbitBy(dxCSS: 15, dyCSS: -9)
            controller.zoomBy(deltaY: i % 3 == 0 ? 40 : -40)
            controller.updateViewport(size: CGSize(width: 1000 + Double(i % 7) * 40, height: 700), scale: 2)
            _ = controller.displayPositions
            controller.fitView()
            controller.reheat(0.4)
            if i % 500 == 0 { print("stress \(i)/\(iterations) frames=\(ticks.value)") }
            usleep(300)
        }
        stop.mutate { $0 = true }
        Thread.sleep(forTimeInterval: 0.3)
        print("stress-render done: \(iterations) universe swaps, \(ticks.value) frames, no trap, no torn reads")
    }

    /// Regression for the "Index out of range in bridgeButton" crash class:
    /// build a model, compute derived state, hide a large subset, and assert
    /// that nothing index-bearing survives pointing past the new bounds.
    private static func verifyIndexSafety(failures: inout [String], report: inout [String: Any]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("constellate-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = Locked<[String]>([])
        let done = Locked<Bool>(false)
        MainActor.assumeIsolated {
            let model = AppModel(storePath: dir.appendingPathComponent("t.db").path)
            model.linkEngine = .lexical          // keep the check fast: no embedding pass
            Task { @MainActor in
                defer { done.mutate { $0 = true } }
                await model.loadDemoUniverse()
                model.runSearch("project")       // populate index-bearing search state
                let before = model.conversations.count
                guard before > 4 else {
                    bad.mutate { $0.append("demo universe too small (\(before))") }
                    return
                }
                let toHide = Array((before / 2)..<before)
                model.multiSelection = Set(toHide)
                await model.hideConversations(toHide)
                let n = model.conversations.count
                var problems: [String] = []
                if n != before / 2 { problems.append("hide left \(n) of \(before)") }
                if model.conversation(before - 1) != nil { problems.append("accessor non-nil for stale index") }
                if model.conversation(-1) != nil { problems.append("accessor accepts -1") }
                for g in model.insightGaps {
                    if let b = g.bridge, b.a >= n || b.b >= n { problems.append("gap bridge stale") }
                    if g.communityA >= model.clusters.count || g.communityB >= model.clusters.count {
                        problems.append("gap community stale")
                    }
                }
                if model.recurrence.contains(where: { $0.members.contains { $0 >= n } }) { problems.append("recurrence stale") }
                if model.duplicateGroups.contains(where: { $0.members.contains { $0 >= n } }) { problems.append("duplicates stale") }
                if model.lifecycles.contains(where: { $0.cluster >= model.clusters.count }) { problems.append("lifecycles stale") }
                if model.searchSet?.contains(where: { $0 >= n }) == true { problems.append("searchSet stale") }
                if model.searchResults.contains(where: { $0.index >= n }) { problems.append("searchResults stale") }
                if model.multiSelection.contains(where: { $0 >= n }) { problems.append("multiSelection stale") }
                if model.packMembers.contains(where: { $0 >= n }) { problems.append("packMembers stale") }
                if model.selected >= n { problems.append("selected stale") }
                if model.edges.contains(where: { $0.a >= n || $0.b >= n }) { problems.append("edges stale") }
                if model.byConv.count > n { problems.append("byConv stale") }
                // re-import of a full export (including the hidden half) must
                // merge without duplicating and must NOT resurrect tombstones
                let hiddenBefore = model.store?.hiddenIds() ?? []
                if hiddenBefore.isEmpty { problems.append("no tombstones after hide") }
                let full = demoConvs()
                if let snapData = try? snapshotJSON(full) {
                    let snapURL = dir.appendingPathComponent("reimport.json")
                    try? snapData.write(to: snapURL)
                    await model.importFiles(urls: [snapURL])
                    let after = Set(model.conversations.map(\.id))
                    if !after.isDisjoint(with: hiddenBefore) { problems.append("re-import resurrected hidden conversations") }
                    if model.conversations.count != Set(model.conversations.map(\.id)).count { problems.append("re-import duplicated ids") }
                    if model.conversations.count != full.count - hiddenBefore.count {
                        problems.append("re-import merge count off: \(model.conversations.count) vs \(full.count - hiddenBefore.count)")
                    }
                }
                bad.mutate { $0.append(contentsOf: problems) }
            }
        }
        let deadline = Date().addingTimeInterval(120)
        while !done.value && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        if !done.value { failures.append("index-safety check timed out") }
        failures.append(contentsOf: bad.value.map { "index safety: \($0)" })
        report["indexSafety"] = bad.value.isEmpty && done.value
    }

    /// Exercise FolderWatcher end to end with the synthetic export fixture.
    private static func verifyFolderSync(exportData: Data, convs: [Conversation], failures: inout [String]) -> [String: Any] {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("constellate-verify-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let watcher = FolderWatcher()
        let imported = Locked<[URL]>([])
        // callbacks arrive on the main queue; pump the run loop instead of blocking
        watcher.onFilesChanged = { urls in
            imported.mutate { $0.append(contentsOf: urls) }
        }
        watcher.connect(url: dir)
        // drop an export in, as a user (or a sync job) would — along with the
        // app docs that must be IGNORED, not ingested as conversations
        try? Data("# Constellate\nApp readme, not a chat.".utf8).write(to: dir.appendingPathComponent("README.md"))
        try? Data("prompt text".utf8).write(to: dir.appendingPathComponent("CLAUDE-CODE-PROMPT.txt"))
        try? Data("# Notes".utf8).write(to: dir.appendingPathComponent("visualization-tools-research.md"))
        try? Data("# Setup".utf8).write(to: dir.appendingPathComponent("setup-notes.md"))
        try? exportData.write(to: dir.appendingPathComponent("cowork-synthetic.json"))
        let deadline = Date().addingTimeInterval(10)
        while imported.value.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let gotImport = !imported.value.isEmpty
        if !gotImport { failures.append("folder watcher never reported the new export") }
        let junkImported = imported.value.map(\.lastPathComponent).filter { $0 != "cowork-synthetic.json" && $0 != "broken.zip" }
        if !junkImported.isEmpty { failures.append("watcher ingested app docs: \(junkImported)") }

        // Retry semantics: a file whose import fails must be offered again on
        // the next scan; a file whose import succeeded must not be.
        let brokenURL = dir.appendingPathComponent("broken.zip")
        try? Data("garbage, definitely not a zip archive".utf8).write(to: brokenURL)
        let brokenDeadline = Date().addingTimeInterval(10)
        while !imported.value.contains(where: { $0.lastPathComponent == "broken.zip" }) && Date() < brokenDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let brokenOffered = imported.value.contains { $0.lastPathComponent == "broken.zip" }
        if !brokenOffered { failures.append("watcher never offered broken.zip") }
        watcher.recordOutcome(url: brokenURL, convCount: 0)                                   // import failed
        watcher.recordOutcome(url: dir.appendingPathComponent("cowork-synthetic.json"),
                              convCount: convs.count)                                          // import succeeded
        Thread.sleep(forTimeInterval: 0.5)                                                     // let the queue land
        imported.mutate { $0 = [] }
        try? Data("scan trigger".utf8).write(to: dir.appendingPathComponent("tick.txt"))       // force a rescan
        let retryDeadline = Date().addingTimeInterval(10)
        while !imported.value.contains(where: { $0.lastPathComponent == "broken.zip" }) && Date() < retryDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        let retriedAfterFailure = imported.value.contains { $0.lastPathComponent == "broken.zip" }
        let reofferedAfterSuccess = imported.value.contains { $0.lastPathComponent == "cowork-synthetic.json" }
        if !retriedAfterFailure { failures.append("failed import was not retried on the next scan") }
        if reofferedAfterSuccess { failures.append("successfully imported file was offered again") }

        watcher.writeSnapshot(convs)
        Thread.sleep(forTimeInterval: 1.0)
        let snapshotPath = dir.appendingPathComponent("constellate-snapshot.json")
        let snapshotWritten = FileManager.default.fileExists(atPath: snapshotPath.path)
        if !snapshotWritten { failures.append("snapshot write-back missing") }
        var roundTrip = false
        if snapshotWritten, let snapData = try? Data(contentsOf: snapshotPath),
           let json = try? JSONSerialization.jsonObject(with: snapData) {
            roundTrip = parseUniversal(json).map(\.id) == convs.map(\.id)
            if !roundTrip { failures.append("snapshot round-trip lost conversations") }
        }
        watcher.disconnect()
        return [
            "importDetected": gotImport,
            "importedFiles": imported.value.map(\.lastPathComponent),
            "retryAfterFailure": retriedAfterFailure,
            "noReofferAfterSuccess": !reofferedAfterSuccess,
            "snapshotWritten": snapshotWritten,
            "snapshotRoundTrips": roundTrip
        ]
    }

    /// 10,000 nodes, ~3 edges each: measure sim tick and offscreen frame cost.
    private static func benchmark10k(device: MTLDevice) -> [String: Any] {
        let n = 10_000
        var rng = JSRandom(seed: 7)
        let radii = (0..<n).map { _ in Float(4 + rng.next() * 13) }
        var edges: [Edge] = []
        edges.reserveCapacity(n * 3)
        for i in 0..<n {
            for _ in 0..<3 {
                let j = Int(rng.next() * Double(n - 1))
                if j != i { edges.append(Edge(a: min(i, j), b: max(i, j), w: 0.3)) }
            }
        }
        let controller = GraphSceneController()
        controller.attachOffscreen(device: device)
        var s = GraphRenderState()
        s.universeGeneration = 1
        s.titles = Array(repeating: "", count: n)
        s.radii = radii
        s.colors = (0..<n).map { _ in SIMD4<Float>(0.5, 0.7, 0.9, 1) }
        s.visible = Array(repeating: true, count: n)
        s.emphasized = Array(repeating: false, count: n)
        s.edges = edges
        controller.apply(state: s)
        controller.renderTick(time: CACurrentMediaTime())     // builds geometry + sim

        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = controller.scene
        renderer.pointOfView = controller.cameraNode
        controller.orbit.r = 3000

        // simulation cost: the per-frame CPU work the render thread does
        var simFrames = 0
        let simStart = CACurrentMediaTime()
        while simFrames < 120 {
            controller.reheat(0.3)     // keep the sim hot for a worst-case measure
            controller.renderTick(time: CACurrentMediaTime())
            simFrames += 1
        }
        let simMs = (CACurrentMediaTime() - simStart) / Double(simFrames) * 1000

        // GPU + encode cost via offscreen snapshots (includes CPU readback that
        // the on-screen path doesn't pay, so this over-counts render time)
        var renderFrames = 0
        let renderStart = CACurrentMediaTime()
        while renderFrames < 30 {
            _ = renderer.snapshot(atTime: CACurrentMediaTime(),
                                  with: CGSize(width: 1280, height: 800),
                                  antialiasingMode: .none)
            renderFrames += 1
        }
        let renderMs = (CACurrentMediaTime() - renderStart) / Double(renderFrames) * 1000
        return [
            "nodes": n,
            "edges": edges.count,
            "simMsPerTick": simMs,
            "snapshotMsPerFrame": renderMs,
            "estimatedFPSHotSim": 1000 / (simMs + renderMs)
        ]
    }
}

// MARK: - engine head-to-head + insights findings (headless, real corpus)

extension VerifyRunner {
    static func evaluate(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        print("corpus: \(sorted.count) conversations")

        // TF-IDF (needed by every engine for labels/explanations)
        let t0 = Date()
        let link = buildLinks(sorted, k: 4, threshold: 0.03)
        print(String(format: "tfidf link build: %.1fs", -t0.timeIntervalSince(Date()) * -1))

        // embedding pass, cached in this db copy
        let embedder = SemanticEmbedder()
        print("sentence embedding available:", embedder.isAvailable, "dim:", embedder.dimension)
        let t1 = Date()
        var lastPct = -1
        let vectors = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        }, progress: { done, total in
            let pct = done * 100 / max(1, total)
            if pct / 10 != lastPct / 10 { print("  embedding \(done)/\(total) (\(pct)%)"); lastPct = pct }
        })
        let embedSecs = Date().timeIntervalSince(t1)
        print(String(format: "conversation embedding pass: %.1fs (%d vectors)", embedSecs, vectors.compactMap { $0 }.count))

        // engines with an equal edge budget
        let alpha = 0.2
        let lexAll = edgesFrom(link.cands, k: 4, threshold: 0.03)
        let lexEdges = disparityFilter(lexAll, convCount: sorted.count, alpha: alpha)
        let budget = lexEdges.count
        print("edge budget (lexical @ alpha \(alpha)): \(budget)")

        func topBudget(_ cands: [[(j: Int, s: Double)]]) -> [Edge] {
            let all = edgesFrom(cands, k: 4, threshold: 0.0)
                .sorted { $0.w != $1.w ? $0.w > $1.w : ($0.a, $0.b) < ($1.a, $1.b) }
            return Array(all.prefix(budget))
        }
        let semCands = semanticCands(vectors)
        let blendCandsList = blendedCands(tfidf: link.cands, vecs: link.vecs, vectors: vectors)
        let engines: [(name: String, edges: [Edge], sim: (Int, Int) -> Double)] = [
            ("lexical", Array(lexEdges.sorted { $0.w > $1.w }.prefix(budget)),
             { a, b in dot(link.vecs[a], link.vecs[b]) }),
            ("semantic", topBudget(semCands),
             { a, b in
                 guard let va = vectors[a], let vb = vectors[b] else { return 0 }
                 return semanticSimilarity(va, vb)
             }),
            ("blended", topBudget(blendCandsList),
             { a, b in
                 let lex = dot(link.vecs[a], link.vecs[b])
                 guard let va = vectors[a], let vb = vectors[b] else { return lex }
                 return (lex + semanticSimilarity(va, vb)) / 2
             }),
        ]

        // measures for scoring any partition — a fair comparison scores every
        // engine's partition under BOTH measures (own-measure ratios reward
        // sparsity: TF-IDF inter-pair similarity is ~0 for most pairs)
        let lexSim: (Int, Int) -> Double = { a, b in dot(link.vecs[a], link.vecs[b]) }
        let embSim: (Int, Int) -> Double = { a, b in
            guard let va = vectors[a], let vb = vectors[b] else { return 0 }
            return embeddingCosine(va, vb)
        }
        func separation(_ byConv: [Int], _ sim: (Int, Int) -> Double) -> Double {
            var intra = 0.0, inter = 0.0
            var nIntra = 0, nInter = 0
            let clustered = (0..<sorted.count).filter { byConv[$0] >= 0 }
            guard clustered.count > 2 else { return 0 }
            var rng = JSRandom(seed: 7)
            for _ in 0..<200_000 {
                let a = clustered[Int(rng.next() * Double(clustered.count)) % clustered.count]
                let b = clustered[Int(rng.next() * Double(clustered.count)) % clustered.count]
                if a == b { continue }
                let s = sim(a, b)
                if byConv[a] == byConv[b] { intra += s; nIntra += 1 } else { inter += s; nInter += 1 }
            }
            return (intra / Double(max(1, nIntra))) / max(1e-9, inter / Double(max(1, nInter)))
        }
        for engine in engines {
            let (clusters, byConv) = buildClusters(convCount: sorted.count, edges: engine.edges, vecs: link.vecs)
            let weakest = engine.edges.min { $0.w < $1.w }
            print("\n== \(engine.name): edges=\(engine.edges.count) communities=\(clusters.count) largest=\(clusters.first?.members.count ?? 0)")
            print(String(format: "   separation under lexical sim: %.2f   under embedding sim: %.2f",
                         separation(byConv, lexSim), separation(byConv, embSim)))
            if let e = weakest {
                let terms = sharedTopTerms(link.vecs[e.a], link.vecs[e.b], 4)
                print(String(format: "   weakest admitted link (w=%.3f):", e.w))
                print("     A: \(sorted[e.a].title.prefix(70))")
                print("     B: \(sorted[e.b].title.prefix(70))")
                print("     why: \(terms.isEmpty ? "no shared vocabulary — semantic only" : "shares " + terms.joined(separator: " · "))")
            }
        }

        // ---- significance sweep for preset calibration (blended engine) ----
        print("\n== alpha sweep (blended, K=4 cap)")
        let blendAll = edgesFrom(blendCandsList, k: 4, threshold: 0.0)
        for a in [0.05, 0.1, 0.2, 0.3, 0.4, 0.5] {
            let kept = disparityFilter(blendAll, convCount: sorted.count, alpha: a)
            var degree = [Int](repeating: 0, count: sorted.count)
            for e in kept { degree[e.a] += 1; degree[e.b] += 1 }
            let unlinked = degree.filter { $0 == 0 }.count * 100 / sorted.count
            print(String(format: "   alpha %.2f: %d edges, %d%% unlinked", a, kept.count, unlinked))
        }

        // ---- insights findings on the blended engine ----
        let insightEdges = topBudget(blendCandsList)
        let (clusters, byConv) = buildClusters(convCount: sorted.count, edges: insightEdges, vecs: link.vecs)
        _ = byConv
        let centroids = communityCentroids(clusters: clusters, vectors: vectors)
        let gaps = structuralGaps(
            clusters: clusters, edges: insightEdges,
            centroidSimilarity: { a, b in
                guard let ca = centroids[a], let cb = centroids[b] else { return 0 }
                return embeddingCosine(ca, cb)
            },
            pairSimilarity: { a, b in
                guard let va = vectors[a], let vb = vectors[b] else { return 0 }
                return embeddingCosine(va, vb)
            },
            minMembers: 3, minCentroidSimilarity: 0.5, top: 5)
        print("\n== structural gaps (top 5)")
        for g in gaps {
            print(String(format: "  [%.2f sim, %d observed vs %.1f expected] %@  ×  %@",
                         g.centroidSimilarity, g.observedEdges, g.expectedEdges,
                         clusters[g.communityA].label, clusters[g.communityB].label))
            if let br = g.bridge {
                print(String(format: "     bridge (%.2f): %@  ↔  %@", br.similarity,
                             String(sorted[br.a].title.prefix(56)), String(sorted[br.b].title.prefix(56))))
            }
        }

        // ---- recurrence: question vectors + cutoff sweep ----
        let t2 = Date()
        let qVectors = ensureEmbeddings(convs: sorted, cachePrefix: "q:", store: store, embed: { c in
            openingQuestion(c).flatMap { embedder.embedPassage($0) }
        })
        print(String(format: "\nquestion embedding pass: %.1fs (%d vectors)",
                     Date().timeIntervalSince(t2), qVectors.compactMap { $0 }.count))
        for cutoff in [0.97, 0.94, 0.90] {
            let groups = recurrenceGroups(convs: sorted, questionVectors: qVectors, cutoff: cutoff)
            print("\n== recurrence at cutoff \(cutoff): \(groups.count) groups")
            let fmt = DateFormatter()
            fmt.dateFormat = "MMM yyyy"
            for g in groups.prefix(5) {
                let span = "\(fmt.string(from: Date(timeIntervalSince1970: g.firstTs / 1000)))–\(fmt.string(from: Date(timeIntervalSince1970: g.lastTs / 1000)))"
                print("  \(g.members.count)× across \(g.providers.joined(separator: ", ")) \(span): \(g.question.prefix(80))")
                for m in g.members.prefix(3) { print("      · \(sorted[m].title.prefix(64))") }
            }
        }
    }
}

extension VerifyRunner {
    /// Pre-compute conversation + question embedding caches for a store.
    static func warm(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let embedder = SemanticEmbedder()
        guard embedder.isAvailable else { fail("sentence embedding unavailable"); return }
        let t = Date()
        _ = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        }, progress: { done, total in
            if done % 200 == 0 { print("  \(done)/\(total)") }
        })
        _ = ensureEmbeddings(convs: sorted, cachePrefix: "q:", store: store, embed: { c in
            openingQuestion(c).flatMap { embedder.embedPassage($0) }
        })
        print(String(format: "warmed %d conversations in %.0fs", sorted.count, Date().timeIntervalSince(t)))
    }
}

extension VerifyRunner {
    /// Print the Insights findings exactly as the app computes them at its
    /// default settings (blended engine, significance 0.35, K=4), full titles.
    static func insights(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let link = buildLinks(sorted, k: 4, threshold: 0.03)
        let embedder = SemanticEmbedder()
        let vectors = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        })
        let cands = blendedCands(tfidf: link.cands, vecs: link.vecs, vectors: vectors)
        let all = edgesFrom(cands, k: 4, threshold: 0.03)
        let edges = disparityFilter(all, convCount: sorted.count, alpha: 0.35)
        let (clusters, _) = buildClusters(convCount: sorted.count, edges: edges, vecs: link.vecs)
        print("engine=blended alpha=0.35 edges=\(edges.count) communities=\(clusters.count)")
        let centroids = communityCentroids(clusters: clusters, vectors: vectors)
        let gaps = structuralGaps(
            clusters: clusters, edges: edges,
            centroidSimilarity: { a, b in
                guard let ca = centroids[a], let cb = centroids[b] else { return 0 }
                return embeddingCosine(ca, cb)
            },
            pairSimilarity: { a, b in
                guard let va = vectors[a], let vb = vectors[b] else { return 0 }
                return embeddingCosine(va, vb)
            },
            minMembers: 3, minCentroidSimilarity: 0.5, top: 5)
        print("\n== TOP GAPS")
        for (n, g) in gaps.enumerated() {
            print("\(n + 1). [\(String(format: "%.0f", g.centroidSimilarity * 100))% similar, \(g.observedEdges) of \(String(format: "%.1f", g.expectedEdges)) expected]")
            print("   A(\(clusters[g.communityA].members.count)): \(clusters[g.communityA].label)")
            print("   B(\(clusters[g.communityB].members.count)): \(clusters[g.communityB].label)")
            if let br = g.bridge {
                print("   bridge (\(String(format: "%.2f", br.similarity))):")
                print("     · \(sorted[br.a].title)")
                print("     · \(sorted[br.b].title)")
            }
        }
        let qVectors = ensureEmbeddings(convs: sorted, cachePrefix: "q:", store: store, embed: { c in
            openingQuestion(c).flatMap { embedder.embedPassage($0) }
        })
        let groups = recurrenceGroups(convs: sorted, questionVectors: qVectors, cutoff: 0.94, minCount: 3)
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM yyyy"
        print("\n== TOP RECURRING QUESTIONS")
        for (n, g) in groups.prefix(5).enumerated() {
            let span = "\(fmt.string(from: Date(timeIntervalSince1970: g.firstTs / 1000)))–\(fmt.string(from: Date(timeIntervalSince1970: g.lastTs / 1000)))"
            print("\(n + 1). asked \(g.members.count)× across \(g.providers.joined(separator: ", ")) · \(span)")
            print("   \(g.question.prefix(140))")
        }
    }
}

extension VerifyRunner {
    /// `--search <db> <query…>`: the app's exact blended search path against a
    /// real store — FTS5 + query embedding + semantic ranking + blend — with
    /// per-stage latency over repeated runs, and the ranked top 10.
    static func search(dbPath: String, query: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        if store.ftsReindexIfNeeded(sorted) {
            print("fts: indexed \(store.ftsRowCount()) rows (first run on this store)")
        }
        var idIndex: [String: Int] = [:]
        for (i, c) in sorted.enumerated() where idIndex[c.id] == nil { idIndex[c.id] = i }
        let embedder = SemanticEmbedder()
        let vectors = embedder.isAvailable
            ? ensureEmbeddings(convs: sorted, store: store, embed: { c in
                  embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
              })
            : []

        var ranked: [SearchRanked] = []
        var totals: [Double] = [], fts: [Double] = [], sem: [Double] = []
        for _ in 0..<20 {
            let t0 = CFAbsoluteTimeGetCurrent()
            var lexical: [(index: Int, score: Double, snippet: String, matchCount: Int)] = []
            for hit in store.ftsSearch(query, limit: 60) {
                if let i = idIndex[hit.convId] { lexical.append((i, hit.score, hit.snippet, hit.matchCount)) }
            }
            let t1 = CFAbsoluteTimeGetCurrent()
            var semantic: [(index: Int, s: Double)] = []
            if embedder.isAvailable, let qv = embedder.embedPassage(query) {
                semantic = semanticSearchScores(queryVector: qv, vectors: vectors)
            }
            let t2 = CFAbsoluteTimeGetCurrent()
            ranked = blendSearchRanking(lexical: lexical, semantic: semantic)
            let t3 = CFAbsoluteTimeGetCurrent()
            totals.append((t3 - t0) * 1000)
            fts.append((t1 - t0) * 1000)
            sem.append((t2 - t1) * 1000)
        }
        func stats(_ xs: [Double]) -> String {
            let s = xs.sorted()
            return String(format: "median %.1fms worst %.1fms", s[s.count / 2], s.last ?? 0)
        }
        print("query: \(query)  (\(sorted.count) conversations)")
        print("latency total: \(stats(totals))  [fts \(stats(fts)) · semantic \(stats(sem))]")
        print("results: \(ranked.count)")
        for (n, r) in ranked.prefix(10).enumerated() {
            let engines = r.lexNorm > 0 && r.semantic > 0 ? "both"
                : r.lexNorm > 0 ? "match" : "meaning"
            let snippet = (r.snippet ?? "")
                .replacingOccurrences(of: "\u{1}", with: "[")
                .replacingOccurrences(of: "\u{2}", with: "]")
            print(String(format: "%2d. %.2f (%@ lex %.2f sem %.2f) %@", n + 1, r.score, engines,
                         r.lexNorm, r.semantic, String(sorted[r.index].title.prefix(64))))
            if !snippet.isEmpty { print("      \(snippet.prefix(110))") }
        }
    }

    /// `--pack <db>`: build a context pack from the top recurrence group at
    /// every budget, print stats for each and the Brief pack in full.
    static func pack(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let embedder = SemanticEmbedder()
        guard embedder.isAvailable else { fail("sentence embedding unavailable"); return }
        let qVectors = ensureEmbeddings(convs: sorted, cachePrefix: "q:", store: store, embed: { c in
            openingQuestion(c).flatMap { embedder.embedPassage($0) }
        })
        let groups = recurrenceGroups(convs: sorted, questionVectors: qVectors, cutoff: 0.94, minCount: 3)
        guard let top = groups.first else { fail("no recurrence groups"); return }
        print("top recurrence group: asked \(top.members.count)× across \(top.providers.joined(separator: ", "))")
        print("question: \(top.question.prefix(120))")
        let members = top.members.map { sorted[$0] }
        // same store-backed unit-vector cache the app's pack sheet uses
        let embed: (String) -> [Float]? = { text in
            let key = "u:" + hashId(text)
            if let cached = store.embeddingLoad(id: key) { return cached.vector }
            guard let v = embedder.embedPassage(text) else { return nil }
            store.embeddingSave(id: key, hash: "", vector: v)
            return v
        }
        var briefMarkdown = ""
        for budget in contextPackBudgets {
            let t0 = CFAbsoluteTimeGetCurrent()
            let pack = buildContextPack(convs: members, label: String(top.question.prefix(60)),
                                        budget: budget, embed: embed)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            print(String(format: "budget %6d → %6d chars ≈ %5d tokens · %d convs · %d duplicates collapsed · %.0fms",
                         budget, pack.chars, pack.approxTokens, pack.conversationCount,
                         pack.droppedDuplicates, ms))
            if budget == contextPackBudgets[0] { briefMarkdown = pack.markdown }
        }
        print("\n---- Brief pack, verbatim ----")
        print(briefMarkdown)
    }

    /// `--profile <db>`: extract the persistent profile from a real corpus and
    /// print the full paste-ready block plus honest counts.
    static func profile(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let embedder = SemanticEmbedder()
        let embed: ((String) -> [Float]?)? = embedder.isAvailable ? { text in
            let key = "u:" + hashId(text)
            if let cached = store.embeddingLoad(id: key) { return cached.vector }
            guard let v = embedder.embedPassage(text) else { return nil }
            store.embeddingSave(id: key, hash: "", vector: v)
            return v
        } : nil
        let now = sorted.map(\.created).max() ?? 0
        let t = Date()
        let profile = buildProfile(convs: sorted, previous: nil, embed: embed, now: now)
        let inBlock = profile.facts.filter(\.inPasteBlock)
        let review = profile.facts.filter(\.needsReview)
        let quarantined = profile.facts.filter { $0.isQuarantined && !$0.deleted }
        let superseded = profile.facts.filter { $0.supersededBy != nil }
        let rejectedTotal = profile.rejected.values.reduce(0, +)
        print(String(format: "scanned %d conversations in %.1fs", sorted.count, Date().timeIntervalSince(t)))
        print("candidates accepted: \(profile.candidateCount)")
        print("distinct facts: \(profile.facts.count)")
        print("  in paste block (corroborated ≥2 convs): \(inBlock.count)")
        print("  needs review (single source, excluded until confirmed): \(review.count)")
        print("  quarantined (persona/proxy or consensus conflict): \(quarantined.count)")
        print("  superseded (kept visible, excluded): \(superseded.count)")
        print("quarantined conversations: \(profile.quarantinedConvs.count)")
        print("rejected sentences: \(rejectedTotal)")
        for (reason, n) in profile.rejected.sorted(by: { $0.value > $1.value }) {
            print("  \(reason): \(n)")
        }
        if !quarantined.isEmpty {
            print("\nquarantined (\"Probably not you\"):")
            for f in quarantined.prefix(12) {
                print("  · \(f.displayText.prefix(90))")
                print("    reason: \(f.quarantineReason ?? "?")")
            }
        }
        if !superseded.isEmpty {
            print("\nsuperseded:")
            for f in superseded.prefix(8) {
                let winner = profile.facts.first { $0.id == f.supersededBy }
                print("  · \(f.displayText.prefix(80))  →  \(winner?.displayText.prefix(80) ?? "?")")
            }
        }
        print("\npaste block per category (corroboration in parentheses):")
        for cat in ProfileCategory.allCases {
            let facts = inBlock.filter { $0.category == cat }
            guard !facts.isEmpty else { continue }
            print("  \(cat.label): \(facts.count)")
            for f in facts { print("    (\(f.sources.count)×) \(f.displayText.prefix(90))") }
        }
        print("\nneeds review (first 15):")
        for f in review.prefix(15) { print("  · \(f.displayText.prefix(90))") }
        if let lo = profile.dobLowerMs, let hi = profile.dobUpperMs {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd"
            fmt.timeZone = TimeZone(identifier: "UTC")
            let now = Date().timeIntervalSince1970 * 1000
            print(String(format: "\nDOB interval: (%@ … %@]  →  current age %d",
                         fmt.string(from: Date(timeIntervalSince1970: lo / 1000)),
                         fmt.string(from: Date(timeIntervalSince1970: hi / 1000)),
                         ageFromDOB(lower: lo, upper: hi, at: now)))
        }
        print("\n---- About me (4k budget), verbatim — corroborated facts only ----")
        print(profileMarkdown(profile, budget: 4000, now: Date().timeIntervalSince1970 * 1000))
    }

    /// `--lifecycles <db>`: top topic lifecycles by burst intensity.
    static func lifecycles(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let link = buildLinks(sorted, k: 4, threshold: 0.03)
        let embedder = SemanticEmbedder()
        let vectors = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        })
        let cands = blendedCands(tfidf: link.cands, vecs: link.vecs, vectors: vectors)
        let all = edgesFrom(cands, k: 4, threshold: 0.03)
        let edges = disparityFilter(all, convCount: sorted.count, alpha: 0.35)
        let (clusters, _) = buildClusters(convCount: sorted.count, edges: edges, vecs: link.vecs)
        let now = sorted.map(\.created).max() ?? 0
        let cycles = topicLifecycles(clusters: clusters, convs: sorted,
                                     vectors: vectors, vecs: link.vecs, now: now)
        let fmt = DateFormatter()
        fmt.dateFormat = "MMM yyyy"
        func d(_ ms: Double) -> String { fmt.string(from: Date(timeIntervalSince1970: ms / 1000)) }
        print("topics with lifecycles: \(cycles.count) of \(clusters.count) communities")
        print("\n== TOP 10 BY BURST INTENSITY")
        for c in cycles.sorted(by: { $0.burstIntensity > $1.burstIntensity }).prefix(10) {
            let cl = clusters[c.cluster]
            print("· \(cl.label) (\(cl.members.count) chats) — \(c.status.rawValue)")
            print("  window \(d(c.firstTs))–\(d(c.lastTs)), peak \(d(c.peakTs))"
                  + (c.burstIntensity > 0 ? ", burst \(d(c.burstStart))–\(d(c.burstEnd)) (strength \(String(format: "%.1f", c.burstIntensity)))" : ", no burst"))
            if c.drift > 0.05 {
                print("  drift \(String(format: "%.0f", c.drift * 100))%"
                      + (c.termsEntered.isEmpty ? "" : " · entered: \(c.termsEntered.joined(separator: ", "))")
                      + (c.termsLeft.isEmpty ? "" : " · left: \(c.termsLeft.joined(separator: ", "))"))
            }
        }
        print("\n== TOP 5 BY DRIFT")
        for c in cycles.filter({ $0.drift > 0 }).sorted(by: { $0.drift > $1.drift }).prefix(5) {
            print("· \(clusters[c.cluster].label) — \(String(format: "%.0f", c.drift * 100))% drift, \(c.status.rawValue)"
                  + (c.termsEntered.isEmpty ? "" : " · entered: \(c.termsEntered.joined(separator: ", "))")
                  + (c.termsLeft.isEmpty ? "" : " · left: \(c.termsLeft.joined(separator: ", "))"))
        }
    }

    /// `--ask <db> <question…>`: retrieval + on-device grounded answer, or the
    /// exact availability reason when Apple Intelligence is off (the app's
    /// degradation path, verified headlessly).
    static func ask(dbPath: String, question: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        _ = store.ftsReindexIfNeeded(sorted)
        var idIndex: [String: Int] = [:]
        for (i, c) in sorted.enumerated() where idIndex[c.id] == nil { idIndex[c.id] = i }
        let embedder = SemanticEmbedder()
        let vectors = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        })
        var lexical: [(index: Int, score: Double, snippet: String, matchCount: Int)] = []
        for hit in store.ftsSearch(question, limit: 60) {
            if let i = idIndex[hit.convId] { lexical.append((i, hit.score, hit.snippet, hit.matchCount)) }
        }
        var semantic: [(index: Int, s: Double)] = []
        if embedder.isAvailable, let qv = embedder.embedPassage(question) {
            semantic = semanticSearchScores(queryVector: qv, vectors: vectors)
        }
        let ranked = blendSearchRanking(lexical: lexical, semantic: semantic)
        let top = Array(ranked.prefix(8).map(\.index))
        let (ctx, included) = groundingContext(convs: sorted, indices: top, budget: 5200)
        print("question: \(question)")
        print("retrieved \(ranked.count) conversations; grounding on \(included.count):")
        for (n, i) in included.enumerated() { print("  [\(n + 1)] \(sorted[i].title.prefix(70))") }
        MainActor.assumeIsolated {
            let assistant = ArchiveAssistant()
            if let reason = assistant.unavailableReason {
                print("\non-device model unavailable — \(reason)")
                print("(the app shows ranked results and this notice instead of an answer)")
                return
            }
            var result: Result<String, Error>? = nil
            Task { @MainActor in
                do { result = .success(try await assistant.answer(question: question, context: ctx)) }
                catch { result = .failure(error) }
            }
            let deadline = Date().addingTimeInterval(60)
            while result == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
            switch result {
            case .success(let answer):
                print("\nanswer:\n\(answer)")
                let cites = citationIndices(in: answer, count: included.count)
                print("citations: \(cites.map { "[\($0)] \(sorted[included[$0 - 1]].title.prefix(50))" }.joined(separator: "  "))")
            case .failure(let error):
                print("\nmodel error: \(error)")
            case nil:
                print("\nmodel timed out after 60s")
            }
        }
    }

    /// `--explain-gaps <db>`: the model's one-sentence explanation for the top
    /// structural gaps, or the availability reason + statistical fallback.
    static func explainGaps(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let link = buildLinks(sorted, k: 4, threshold: 0.03)
        let embedder = SemanticEmbedder()
        let vectors = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        })
        let cands = blendedCands(tfidf: link.cands, vecs: link.vecs, vectors: vectors)
        let edges = disparityFilter(edgesFrom(cands, k: 4, threshold: 0.03), convCount: sorted.count, alpha: 0.35)
        let (clusters, _) = buildClusters(convCount: sorted.count, edges: edges, vecs: link.vecs)
        let centroids = communityCentroids(clusters: clusters, vectors: vectors)
        let gaps = structuralGaps(
            clusters: clusters, edges: edges,
            centroidSimilarity: { a, b in
                guard let ca = centroids[a], let cb = centroids[b] else { return 0 }
                return embeddingCosine(ca, cb)
            },
            pairSimilarity: { a, b in
                guard let va = vectors[a], let vb = vectors[b] else { return 0 }
                return embeddingCosine(va, vb)
            },
            minMembers: 3, minCentroidSimilarity: 0.5, top: 3)
        MainActor.assumeIsolated {
            let assistant = ArchiveAssistant()
            if let reason = assistant.unavailableReason {
                print("on-device model unavailable — \(reason)")
                print("(gap rows keep their statistical description, shown below)\n")
            }
            for (n, gap) in gaps.enumerated() {
                print("\(n + 1). \(clusters[gap.communityA].label)  ×  \(clusters[gap.communityB].label)")
                print("   \(Int((gap.centroidSimilarity * 100).rounded()))% similar · \(gap.observedEdges) of \(String(format: "%.1f", gap.expectedEdges)) expected links")
                guard assistant.isReady else { continue }
                let ctx = gapContext(convs: sorted,
                                     sideA: clusters[gap.communityA].members, sideB: clusters[gap.communityB].members,
                                     labelA: clusters[gap.communityA].label, labelB: clusters[gap.communityB].label,
                                     budget: 2600)
                var sentence: String? = nil
                var done = false
                Task { @MainActor in
                    sentence = try? await assistant.explainGap(context: ctx)
                    done = true
                }
                let deadline = Date().addingTimeInterval(60)
                while !done && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                }
                print("   → \(sentence ?? "(model gave no explanation)")")
            }
        }
    }

    /// `--purge-dateless <db>`: apply the timestamp invariant to an existing
    /// store — repair dateless conversations from message timestamps, remove
    /// the unrepairable, report each by title and provider.
    static func purgeDateless(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        var repaired: [Conversation] = []
        var removed: [Conversation] = []
        for var c in convs where c.created < minimumPlausibleTimestamp {
            if let t = c.messages.map(\.ts).filter({ $0 >= minimumPlausibleTimestamp }).min() {
                c.created = t
                if c.updated < minimumPlausibleTimestamp { c.updated = t }
                repaired.append(c)
            } else {
                removed.append(c)
            }
        }
        if !repaired.isEmpty { try? store.upsert(repaired) }
        if !removed.isEmpty { try? store.delete(ids: removed.map(\.id)) }
        print("dateless conversations: \(repaired.count + removed.count) of \(convs.count)")
        for c in repaired { print("  repaired from message ts: “\(c.title.prefix(60))” (\(c.provider))") }
        for c in removed { print("  REMOVED (no usable timestamp): “\(c.title.prefix(60))” (\(c.provider))") }
        let times = ((try? store.loadAll()) ?? []).map(\.created).filter { $0 > 0 }
        if let lo = times.min(), let hi = times.max() {
            print("archive time span now: \(fmtDate(lo)) → \(fmtDate(hi))")
        }
    }

    /// `--sources <db>`: the per-provider freshness table.
    static func sources(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        var newest: [String: Double] = [:]
        var counts: [String: Int] = [:]
        for c in convs {
            counts[c.provider, default: 0] += 1
            newest[c.provider] = max(newest[c.provider] ?? 0, max(c.created, c.updated))
        }
        let now = Date().timeIntervalSince1970 * 1000
        print("provider    chats   newest        staleness")
        for p in counts.keys.sorted(by: { counts[$0]! != counts[$1]! ? counts[$0]! > counts[$1]! : $0 < $1 }) {
            let days = max(0, Int((now - (newest[p] ?? 0)) / 86_400_000))
            let staleness = days <= 30 ? (days <= 1 ? "current" : "\(days) days old")
                : days < 60 ? "\(days) days stale — STALE" : "\(days / 30) months stale — STALE"
            print(String(format: "%-11@ %5d   %@    %@", p as NSString, counts[p]!,
                         fmtDate(newest[p] ?? 0), staleness))
        }
    }

    /// `--duplicates <db>`: what the dedup pass would group, without touching data.
    static func duplicates(dbPath: String) {
        guard let store = try? ConversationStore(path: dbPath),
              let convs = try? store.loadAll() else { fail("cannot open \(dbPath)"); return }
        let sorted = convs.sorted { $0.created != $1.created ? $0.created < $1.created : $0.id < $1.id }
        let embedder = SemanticEmbedder()
        let vectors = ensureEmbeddings(convs: sorted, store: store, embed: { c in
            embedder.embedConversation(title: c.title, messages: c.messages.map(\.text))
        })
        let groups = findDuplicateGroups(convs: sorted, vectors: vectors)
        let extra = groups.reduce(0) { $0 + $1.members.count - 1 }
        print("duplicate groups: \(groups.count)  ·  redundant conversations: \(extra)")
        for g in groups.prefix(20) {
            print("· ×\(g.members.count) \(g.exact ? "exact" : String(format: "%.1f%% similar", g.similarity * 100))  \(String(sorted[g.members[0]].title.prefix(70)))")
            for m in g.members {
                print("    \(sorted[m].id.prefix(40))  \(fmtDate(sorted[m].created))  \(sorted[m].msgCount) msgs")
            }
        }
    }
}
