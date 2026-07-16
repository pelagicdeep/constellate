import Foundation
import SceneKit
import Metal
import simd
import ConstellateCore

/// Immutable per-frame description of what the graph should show. Built on the
/// main actor from AppModel, consumed on the render thread.
struct GraphRenderState {
    var universeGeneration = -1
    var drawKey = ""
    var layoutMode: LayoutMode = .galaxy
    var reduceMotion = false

    var titles: [String] = []
    var radii: [Float] = []
    var colors: [SIMD4<Float>] = []          // rgb + base visibility alpha
    var visible: [Bool] = []
    var emphasized: [Bool] = []              // false when dimmed by hover/search
    var dimOthers = false
    var edges: [Edge] = []
    var selected = -1
    var hovered = -1
    var searchSet: Set<Int>? = nil
    var axes: AxesLayout? = nil
    var labelIndices: [Int] = []             // which conversations get floating titles
    var darkBackground = true

    // user view settings (persisted in the kv store)
    var communities: [Int] = []              // Louvain community per node, -1 = none
    var glowIntensity: Float = 0.9           // bloom intensity, 0 = off
    var showEdges = true
    var invertOrbitX = false
    var invertOrbitY = false
    /// Insight bridge: dashed line between two conversations (unmade link).
    var bridge: (a: Int, b: Int)? = nil
    /// Insight focus dims non-focused EDGES too (hover/search never do — web
    /// parity — but a gap view must isolate the two communities visually).
    var dimEdges = false
    var edgeLuminance: Float = 1.6           // multiplier on the web's weight-scaled edge brightness
    var edgeWidth: Float = 1.5               // pixels
    var nodeSizeScale: Float = 1
}

/// Owns the SceneKit scene: buffer-backed point cloud, similarity edges, axis
/// helpers, orbit camera, force simulation, layout tweening, picking, and the
/// floating-label overlay. All web-app semantics live here 1:1.
final class GraphSceneController: NSObject, SCNSceneRendererDelegate {
    let scene = SCNScene()
    let cameraNode = SCNNode()
    private let camera = SCNCamera()

    // orbit rig, same parameterization as the web app
    struct OrbitCamera {
        var target = SIMD3<Float>(0, 0, 0)
        var r: Float = 1600
        var phi: Float = 1.15
        var theta: Float = 0.55
    }
    /// The orbit rig is written from BOTH sides: main-thread gestures
    /// (orbitBy/panBy/zoomBy/focus) and the render thread (rebuildUniverse's
    /// fitView after a universe swap) — TSan caught the unguarded overlap
    /// under stress. Reads and writes go through stateLock.
    private var _orbit = OrbitCamera()          // guarded by stateLock
    var orbit: OrbitCamera {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _orbit
        }
        set {
            stateLock.lock()
            _orbit = newValue
            stateLock.unlock()
            applyCamera()
        }
    }

    private var device: MTLDevice?
    private var library: MTLLibrary?
    private var pointProgram: SCNProgram?
    private var lineProgram: SCNProgram?

    private var pointsNode: SCNNode?
    private var linesNode: SCNNode?
    private var axesNode: SCNNode?
    private var ringSelected: SCNNode?
    private var ringHovered: SCNNode?
    private var bridgeNode: SCNNode?
    private var bridgePair: (Int, Int)? = nil

    private var positionBuffer: MTLBuffer?
    private var colorBuffer: MTLBuffer?
    private var sizeAlphaBuffer: MTLBuffer?
    private var lineVertexBuffer: MTLBuffer?
    private var lineOtherBuffer: MTLBuffer?
    private var lineColorBuffer: MTLBuffer?
    private var lineSideBuffer: MTLBuffer?
    private var lineCapacity = 0

    private(set) var nodeCount = 0
    private var simulation: GalaxySimulation?
    /// Whether the force sim is still hot (diagnostics / soak instrumentation).
    var simulationIsRunning: Bool { simulation?.isRunning ?? false }
    private var galaxySnapshot: [SIMD3<Float>]?
    private var tween: (from: [SIMD3<Float>], to: [SIMD3<Float>], start: TimeInterval, duration: TimeInterval, thenSim: Bool)?
    /// Render-thread-only: the edge list currently baked into the line
    /// buffers, PAIRED with the node count it was built against. The pair is
    /// the consistency invariant — updateEdgePositions refuses to apply a
    /// position array of any other size (the "Merge all" crash was exactly
    /// this: a shrunk universe's positions applied to the previous
    /// universe's edges).
    private var shownEdges: [Edge] = []
    private var shownEdgesNodeCount = 0
    private var staleEdgeFrameLogged = false

    /// Read by the per-frame SCNProgram buffer-binding handler (render/encode
    /// thread) and written by updateViewport (main) and syncDrawState (render)
    /// — cross-thread by nature, so it lives behind stateLock as one value.
    private struct UniformInputs {
        var pointScale: Float = 600
        var nodeSizeScale: Float = 1
        var edgeWidthPx: Float = 1.5
        var viewportSize = SIMD2<Float>(1280, 800)
        var viewScale: Float = 1
    }
    private var uniformInputs = UniformInputs()   // guarded by stateLock
    /// Main-thread-only: orbit inversion preferences. Set directly in apply()
    /// on the caller's thread — NOT via the render pass, whose commit both
    /// raced the main-thread reads in orbitBy and could be deferred
    /// indefinitely by the idle-rendering pause.
    private var orbitInvertX = false
    private var orbitInvertY = false
    /// Surfaced to the UI when the render pipeline degrades (shader failure).
    var onRenderProblem: ((String) -> Void)?

    /// CPU layout of the shader's GraphUniforms (float2 aligns to 8: 24 bytes).
    private struct GraphUniformsCPU {
        var pointScale: Float
        var sizeScale: Float
        var edgeWidth: Float
        var pad0: Float = 0
        var viewportW: Float
        var viewportH: Float
    }

    let stateLock = NSLock()
    private var state = GraphRenderState()
    /// Bumped on every apply(); a frame whose derived work was built against
    /// a superseded snapshot skips its buffer writes instead of drawing them.
    private var stateSeq = 0
    private var pendingUniverseRebuild = false
    private var pendingDrawSync = false
    private var pendingLayoutMode: LayoutMode? = nil

    // Idle rendering pause: with rendersContinuously the view would render 60
    // fps forever (the web's requestAnimationFrame loop does too, but a Mac app
    // left open for hours shouldn't). When the sim is cold, no tween runs and
    // no state is pending, continuous rendering stops; any camera move, state
    // apply, or reheat wakes it. wakeStamp defeats the wake-vs-pause race.
    private weak var attachedView: SCNView?
    private var wakeStamp = 0            // guarded by stateLock
    private var pauseRequested = false   // guarded by stateLock
    private var applySeq = 0
    private var tickCount = 0

    func wakeRendering() {
        stateLock.lock()
        wakeStamp += 1
        pauseRequested = false
        stateLock.unlock()
        let apply = { [weak self] in
            guard let self else { return }
            guard let view = self.attachedView else {
                RenderLog.trace("wakeRendering: attachedView is nil (offscreen)")
                return
            }
            if !view.rendersContinuously {
                RenderLog.trace("wakeRendering: resuming continuous rendering")
                view.rendersContinuously = true
                view.needsDisplay = true
            }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    /// Called from the render thread when a frame ends with nothing in motion.
    private func pauseRenderingIfStillIdle() {
        stateLock.lock()
        let alreadyRequested = pauseRequested
        pauseRequested = true
        let stamp = wakeStamp
        stateLock.unlock()
        guard !alreadyRequested else { return }
        let tickNow = tickCount            // render-thread value, captured here
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = self.attachedView else { return }
            self.stateLock.lock()
            let stillIdle = stamp == self.wakeStamp
            self.stateLock.unlock()
            if stillIdle {
                RenderLog.trace("pauseRendering: idle, stopping continuous rendering at tick #\(tickNow)")
                view.rendersContinuously = false
            }
        }
    }

    /// Positions mirrored for main-thread picking/labels (guarded by stateLock).
    private var _displayPositions: [SIMD3<Float>] = []
    var displayPositions: [SIMD3<Float>] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _displayPositions
    }

    // MARK: - setup

    func attach(to view: SCNView) {
        attachOffscreen(device: view.device ?? MTLCreateSystemDefaultDevice())
        view.scene = scene
        view.delegate = self
        view.rendersContinuously = true
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 60
        // The view must be OPAQUE: over a transparent layer the compositor
        // multiplies by destination alpha, which silently erased the additive
        // edges and the bloom in the real window (the offscreen harness always
        // rendered onto an opaque background, so it never saw the bug).
        view.backgroundColor = NSColor(hexRGB: 0x0a0a0c)
        scene.background.contents = NSColor(hexRGB: 0x0a0a0c)
        attachedView = view
        updateViewport(size: view.bounds.size, scale: view.window?.backingScaleFactor
                       ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    /// The web sizes points as `(canvasHeight/2)/tan(fov/2)`. Metal's
    /// [[point_size]] and the edge-quad expansion work in device pixels, so on
    /// a Retina drawable everything must scale by the backing factor — without
    /// it stars and edge widths render at half size (viewport is in points).
    func updateViewport(size: CGSize, scale: CGFloat = 1) {
        guard size.height > 0, size.width > 0 else { return }
        let s = Float(max(1, scale))
        stateLock.lock()
        uniformInputs.pointScale = Float(size.height / 2) / tan(Float(camera.fieldOfView) * 0.5 * .pi / 180) * s
        uniformInputs.viewportSize = SIMD2(Float(size.width) * s, Float(size.height) * s)
        uniformInputs.viewScale = s
        stateLock.unlock()
    }

    /// Headless setup (verification pipeline): same scene, no SCNView.
    func attachOffscreen(device: MTLDevice?) {
        self.device = device
        buildPrograms()
        scene.rootNode.addChildNode(cameraNode)
        camera.zNear = 1
        camera.zFar = 30000
        camera.fieldOfView = 55
        // Star glow: SceneKit's HDR bloom is a bright-pass + separable gaussian
        // + additive composite. Intensity comes from the Glow slider via
        // syncDrawState; if HDR is unavailable the scene just renders unbloomed.
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false
        camera.bloomThreshold = 0.45
        camera.bloomBlurRadius = 14
        cameraNode.camera = camera
        ringSelected = makeRing(color: NSColor(hexRGB: 0x0a84ff))
        ringHovered = makeRing(color: .white)
        applyCamera()
    }

    private func buildPrograms() {
        guard let device else {
            RenderLog.error("buildPrograms: no Metal device — stars and edges will not render")
            reportRenderProblem("No Metal device — graph rendering is degraded.")
            return
        }
        guard let lib = makeGraphLibrary(device: device) else {
            // makeGraphLibrary already logged the specific failure loudly;
            // edges fall back to plain line rendering, stars to default points
            reportRenderProblem("Graph shaders unavailable — using degraded rendering.")
            return
        }
        RenderLog.trace("buildPrograms: library ok, functions=\(lib.functionNames.sorted())")
        library = lib
        let writeUniforms: (SCNBufferStream) -> Void = { [weak self] stream in
            // encode-thread callback: one atomic read of the inputs
            var inputs = UniformInputs()
            if let self {
                self.stateLock.lock()
                inputs = self.uniformInputs
                self.stateLock.unlock()
            }
            var u = GraphUniformsCPU(pointScale: inputs.pointScale,
                                     sizeScale: inputs.nodeSizeScale,
                                     edgeWidth: inputs.edgeWidthPx * inputs.viewScale,
                                     viewportW: inputs.viewportSize.x,
                                     viewportH: inputs.viewportSize.y)
            stream.writeBytes(&u, count: MemoryLayout<GraphUniformsCPU>.size)
        }
        let pp = SCNProgram()
        pp.library = lib
        pp.vertexFunctionName = "starVertex"
        pp.fragmentFunctionName = "starFragment"
        pp.isOpaque = false
        pp.handleBinding(ofBufferNamed: "uniforms", frequency: .perFrame) { stream, _, _, _ in
            writeUniforms(stream)
        }
        pointProgram = pp
        let lp = SCNProgram()
        lp.library = lib
        lp.vertexFunctionName = "lineVertex"
        lp.fragmentFunctionName = "lineFragment"
        lp.isOpaque = false
        lp.handleBinding(ofBufferNamed: "uniforms", frequency: .perFrame) { stream, _, _, _ in
            writeUniforms(stream)
        }
        lineProgram = lp
        RenderLog.trace("buildPrograms: pointProgram=\(pointProgram != nil) lineProgram=\(lineProgram != nil)")
    }

    private func reportRenderProblem(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onRenderProblem?(message) }
    }

    private func makeRing(color: NSColor) -> SCNNode {
        let size = 64
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(5)
            ctx.addArc(center: CGPoint(x: 32, y: 32), radius: 26, startAngle: 0, endAngle: .pi * 2, clockwise: false)
            ctx.strokePath()
            return true
        }
        let plane = SCNPlane(width: 1, height: 1)
        let mat = SCNMaterial()
        mat.diffuse.contents = image
        mat.multiply.contents = color
        mat.lightingModel = .constant
        mat.blendMode = .alpha
        mat.writesToDepthBuffer = false
        mat.readsFromDepthBuffer = false
        plane.materials = [mat]
        let node = SCNNode(geometry: plane)
        node.constraints = [SCNBillboardConstraint()]
        node.isHidden = true
        node.renderingOrder = 10
        scene.rootNode.addChildNode(node)
        return node
    }

    // MARK: - state intake (main thread)

    func apply(state newState: GraphRenderState) {
        // main-thread preference, consumed by main-thread orbitBy — never
        // routed through the render pass (see orbitInvertX declaration)
        orbitInvertX = newState.invertOrbitX
        orbitInvertY = newState.invertOrbitY
        stateLock.lock()
        stateSeq += 1
        if newState.universeGeneration != state.universeGeneration {
            pendingUniverseRebuild = true
        }
        if newState.layoutMode != state.layoutMode {
            pendingLayoutMode = newState.layoutMode
        }
        pendingDrawSync = true
        state = newState
        stateLock.unlock()
        applySeq += 1
        RenderLog.trace("apply #\(applySeq): gen=\(newState.universeGeneration) edges=\(newState.edges.count) drawKey=\(newState.drawKey) dim=\(newState.dimOthers) emph=\(newState.emphasized.filter { $0 }.count) bridge=\(String(describing: newState.bridge))")
        wakeRendering()
    }

    // MARK: - render loop (SceneKit render thread)

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        renderTick(time: time)
    }

    /// One frame of graph housekeeping: consume pending state, advance the
    /// tween or force simulation, refresh rings and mirrored positions.
    func renderTick(time: TimeInterval) {
        tickCount += 1
        if RenderLog.verbose, tickCount % 120 == 1 {
            RenderLog.trace("renderTick #\(tickCount) simRunning=\(simulationIsRunning)")
        }
        // ONE atomic snapshot read at the top of the frame; everything below
        // uses only this local — never a property the main actor mutates.
        stateLock.lock()
        let s = state
        let rebuild = pendingUniverseRebuild
        let drawSync = pendingDrawSync
        let layoutSwitch = pendingLayoutMode
        let reheatValue = pendingReheat
        pendingUniverseRebuild = false
        pendingDrawSync = false
        pendingLayoutMode = nil
        pendingReheat = nil
        stateLock.unlock()

        if rebuild { rebuildUniverse(s) }
        if let mode = layoutSwitch, !rebuild { switchLayout(to: mode, state: s) }
        if drawSync { syncDrawState(s) }
        if let a = reheatValue, s.layoutMode == .galaxy { simulation?.reheat(a) }

        stepMotion(time: time, state: s)
        syncRings(s)
        publishPositions()

        stateLock.lock()
        let morePending = pendingUniverseRebuild || pendingDrawSync || pendingLayoutMode != nil
        stateLock.unlock()
        if !morePending, tween == nil, !(simulation?.isRunning ?? false) {
            pauseRenderingIfStillIdle()
        }
    }

    private func rebuildUniverse(_ s: GraphRenderState) {
        // the OLD universe's edges must never meet the NEW universe's
        // positions: writePositions below runs before syncDrawState rebuilds
        // the edge list, and a shrunken node array under the stale (larger)
        // edge list was the "Merge all" render-thread crash
        shownEdges = []
        shownEdgesNodeCount = 0
        staleEdgeFrameLogged = false
        nodeCount = s.radii.count
        tween = nil
        galaxySnapshot = nil
        pointsNode?.removeFromParentNode()
        linesNode?.removeFromParentNode()
        pointsNode = nil
        linesNode = nil
        lineCapacity = 0
        buildAxesHelpers(s)
        guard nodeCount > 0, let device else { return }

        let seeded = s.axes.map { $0.targets }
        let sim = GalaxySimulation(count: nodeCount, radii: s.radii, edges: s.edges, seededTargets: seeded,
                                   communities: s.communities.count == nodeCount ? s.communities : nil)
        simulation = sim
        if s.layoutMode == .axes, let targets = s.axes?.targets {
            sim.setPositions(targets)
        } else {
            sim.reheat(1)
        }

        positionBuffer = device.makeBuffer(length: max(1, nodeCount) * MemoryLayout<SIMD3<Float>>.stride, options: .storageModeShared)
        colorBuffer = device.makeBuffer(length: max(1, nodeCount) * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
        sizeAlphaBuffer = device.makeBuffer(length: max(1, nodeCount) * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)
        writePositions(sim.positions)

        guard let positionBuffer, let colorBuffer, let sizeAlphaBuffer, let pointProgram else { return }
        let posSource = SCNGeometrySource(buffer: positionBuffer, vertexFormat: .float3,
                                          semantic: .vertex, vertexCount: nodeCount,
                                          dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
        let colorSource = SCNGeometrySource(buffer: colorBuffer, vertexFormat: .float4,
                                            semantic: .color, vertexCount: nodeCount,
                                            dataOffset: 0, dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let sizeSource = SCNGeometrySource(buffer: sizeAlphaBuffer, vertexFormat: .float2,
                                           semantic: .texcoord, vertexCount: nodeCount,
                                           dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride)
        var indices = [Int32](0..<Int32(nodeCount))
        let element = SCNGeometryElement(data: Data(bytes: &indices, count: indices.count * 4),
                                         primitiveType: .point,
                                         primitiveCount: nodeCount,
                                         bytesPerIndex: 4)
        let geometry = SCNGeometry(sources: [posSource, colorSource, sizeSource], elements: [element])
        let material = SCNMaterial()
        material.program = pointProgram
        material.blendMode = .alpha
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = false
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        node.renderingOrder = 1
        scene.rootNode.addChildNode(node)
        pointsNode = node
        syncDrawState(s)
        publishPositions()      // fitView below reads the mirrored positions
        fitView()
    }

    private func switchLayout(to mode: LayoutMode, state s: GraphRenderState) {
        guard let sim = simulation else { return }
        if mode == .axes {
            galaxySnapshot = sim.positions
            sim.alpha = 0
            if let targets = s.axes?.targets { startTween(to: targets, thenSim: false, s: s) }
        } else {
            let destination = galaxySnapshot ?? sim.positions
            startTween(to: destination, thenSim: true, s: s)
        }
        axesNode?.isHidden = mode != .axes
    }

    private func startTween(to targets: [SIMD3<Float>], thenSim: Bool, s: GraphRenderState) {
        guard let sim = simulation, targets.count == nodeCount else { return }
        if s.reduceMotion {
            sim.setPositions(targets)
            writePositions(targets)
            if thenSim { sim.reheat(0.25) }
            tween = nil
            return
        }
        tween = (from: sim.positions, to: targets, start: CACurrentMediaTime(), duration: 0.7, thenSim: thenSim)
    }

    private func stepMotion(time: TimeInterval, state s: GraphRenderState) {
        guard let sim = simulation, nodeCount > 0 else { return }
        if let t = tween {
            let progress = min(1, (CACurrentMediaTime() - t.start) / t.duration)
            // cubic ease-in-out, same curve as the web transition
            let e = Float(progress < 0.5 ? 4 * progress * progress * progress
                                         : 1 - pow(-2 * progress + 2, 3) / 2)
            var current = [SIMD3<Float>](repeating: .zero, count: nodeCount)
            for i in 0..<nodeCount {
                current[i] = t.from[i] + (t.to[i] - t.from[i]) * e
            }
            sim.setPositions(current)
            writePositions(current)
            if progress >= 1 {
                let thenSim = t.thenSim
                tween = nil
                if thenSim { sim.reheat(0.3) }
            }
        } else if s.layoutMode == .galaxy, sim.isRunning {
            sim.tick(visible: s.visible)
            writePositions(sim.positions)
        }
    }

    /// Queued for the next render tick — the simulation is render-thread
    /// state and the main actor must not mutate it mid-tick.
    func reheat(_ a: Float) {
        stateLock.lock()
        pendingReheat = a
        stateLock.unlock()
        wakeRendering()
    }
    private var pendingReheat: Float? = nil    // guarded by stateLock

    private func writePositions(_ positions: [SIMD3<Float>]) {
        guard let positionBuffer, positions.count == nodeCount, nodeCount > 0 else { return }
        positions.withUnsafeBytes { src in
            positionBuffer.contents().copyMemory(from: src.baseAddress!, byteCount: src.count)
        }
        updateEdgePositions(positions)
    }

    private func publishPositions() {
        let positions = simulation?.positions ?? []
        stateLock.lock()
        _displayPositions = positions
        stateLock.unlock()
    }

    // MARK: - draw state: colors, sizes, alpha, edges

    private func syncDrawState(_ s: GraphRenderState) {
        guard nodeCount > 0, nodeCount == s.colors.count,
              let colorBuffer, let sizeAlphaBuffer else { return }
        var colors = [SIMD4<Float>](repeating: .zero, count: nodeCount)
        var sizeAlpha = [SIMD2<Float>](repeating: .zero, count: nodeCount)
        for i in 0..<nodeCount {
            colors[i] = s.colors[i]
            var alpha: Float = s.visible[i] ? 0.95 : 0
            if s.visible[i] && s.dimOthers {
                alpha = s.emphasized[i] ? 1 : 0.10
            }
            sizeAlpha[i] = SIMD2(s.radii[i], alpha)
        }
        colors.withUnsafeBytes { colorBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        sizeAlpha.withUnsafeBytes { sizeAlphaBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        stateLock.lock()
        uniformInputs.nodeSizeScale = s.nodeSizeScale
        uniformInputs.edgeWidthPx = s.edgeWidth
        stateLock.unlock()
        camera.bloomIntensity = CGFloat(s.glowIntensity)
        RenderLog.trace("syncDrawState: edgeLum=\(s.edgeLuminance) edgeW=\(s.edgeWidth) nodeScale=\(s.nodeSizeScale) glow=\(s.glowIntensity) visibleEdges=\(shownEdges.count)")
        rebuildEdgesIfNeeded(s)
        recolorEdges(s)
        if let sim = simulation {
            sim.setEdges(s.edges)
            if s.communities.count == nodeCount { sim.setCommunities(s.communities) }
            updateEdgePositions(sim.positions)
        }
        axesNode?.isHidden = s.layoutMode != .axes
    }

    /// Edges are screen-space quads (4 vertices, 2 triangles per edge) so the
    /// width slider works — Metal line primitives are a fixed 1 px. Vertex
    /// layout per edge: position = own endpoint (A,A,B,B), normal slot = far
    /// endpoint (B,B,A,A), texcoord0.x = perpendicular side (−1,+1,−1,+1).
    private func rebuildEdgesIfNeeded(_ s: GraphRenderState) {
        var shown = s.showEdges
            ? s.edges.filter { $0.a < nodeCount && $0.b < nodeCount && s.visible[$0.a] && s.visible[$0.b] }
            : []
        if shown.count > 60000 {
            shown.sort { $0.w > $1.w }
            shown.removeSubrange(60000...)
        }
        shownEdges = shown
        shownEdgesNodeCount = nodeCount
        staleEdgeFrameLogged = false
        guard let device else {
            RenderLog.error("rebuildEdges: no Metal device — \(shown.count) edges NOT built")
            return
        }
        if shown.isEmpty {
            linesNode?.removeFromParentNode()
            linesNode = nil
            return
        }
        let needed = shown.count * 4
        if needed > lineCapacity || lineOtherBuffer == nil {
            lineCapacity = max(needed, 1024)
            lineVertexBuffer = device.makeBuffer(length: lineCapacity * MemoryLayout<SIMD3<Float>>.stride, options: .storageModeShared)
            lineOtherBuffer = device.makeBuffer(length: lineCapacity * MemoryLayout<SIMD3<Float>>.stride, options: .storageModeShared)
            lineColorBuffer = device.makeBuffer(length: lineCapacity * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared)
            lineSideBuffer = device.makeBuffer(length: lineCapacity * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)
            if let lineSideBuffer {
                var sides = [SIMD2<Float>](repeating: .zero, count: lineCapacity)
                for i in 0..<lineCapacity { sides[i] = SIMD2(i % 2 == 0 ? -1 : 1, 0) }
                sides.withUnsafeBytes { lineSideBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            }
            linesNode?.removeFromParentNode()
            linesNode = nil
        }
        guard let lineVertexBuffer, let lineOtherBuffer, let lineColorBuffer, let lineSideBuffer else { return }
        // (re)build geometry when the segment count changes
        let expectedPrimitives = lineProgram != nil ? shown.count * 2 : shown.count
        if let existing = linesNode, existing.geometry?.elements.first?.primitiveCount == expectedPrimitives {
            RenderLog.trace("rebuildEdges: reusing geometry, shown=\(shown.count) inScene=\(existing.parent != nil)")
            return
        }
        guard let lineProgram else {
            buildFallbackEdges(shown: shown, device: device,
                               vertices: lineVertexBuffer, colors: lineColorBuffer)
            return
        }
        let vertexCount = shown.count * 4
        let posSource = SCNGeometrySource(buffer: lineVertexBuffer, vertexFormat: .float3,
                                          semantic: .vertex, vertexCount: vertexCount,
                                          dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
        let otherSource = SCNGeometrySource(buffer: lineOtherBuffer, vertexFormat: .float3,
                                            semantic: .normal, vertexCount: vertexCount,
                                            dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
        let colorSource = SCNGeometrySource(buffer: lineColorBuffer, vertexFormat: .float4,
                                            semantic: .color, vertexCount: vertexCount,
                                            dataOffset: 0, dataStride: MemoryLayout<SIMD4<Float>>.stride)
        let sideSource = SCNGeometrySource(buffer: lineSideBuffer, vertexFormat: .float2,
                                           semantic: .texcoord, vertexCount: vertexCount,
                                           dataOffset: 0, dataStride: MemoryLayout<SIMD2<Float>>.stride)
        var indices = [Int32]()
        indices.reserveCapacity(shown.count * 6)
        for e in 0..<shown.count {
            let b = Int32(e * 4)
            indices.append(contentsOf: [b, b + 1, b + 2, b + 2, b + 1, b + 3])
        }
        let element = SCNGeometryElement(data: Data(bytes: &indices, count: indices.count * 4),
                                         primitiveType: .triangles,
                                         primitiveCount: shown.count * 2,
                                         bytesPerIndex: 4)
        let geometry = SCNGeometry(sources: [posSource, otherSource, colorSource, sideSource], elements: [element])
        let material = SCNMaterial()
        material.program = lineProgram
        material.blendMode = .add
        material.isDoubleSided = true
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = false
        geometry.materials = [material]
        linesNode?.removeFromParentNode()
        let node = SCNNode(geometry: geometry)
        node.renderingOrder = 0
        scene.rootNode.addChildNode(node)
        linesNode = node
        RenderLog.trace("rebuildEdges: BUILT quad geometry shown=\(shown.count) verts=\(vertexCount) inScene=\(node.parent != nil)")
    }

    /// No custom shader available (degraded pipeline): draw the edges as plain
    /// 1 px line primitives with a constant material so they can never vanish
    /// entirely. Reuses the quad buffers — vertices 0 and 2 of each edge are
    /// its two endpoints, so a strided index buffer picks them out.
    private func buildFallbackEdges(shown: [Edge], device: MTLDevice,
                                    vertices: MTLBuffer, colors: MTLBuffer) {
        let vertexCount = shown.count * 4
        let posSource = SCNGeometrySource(buffer: vertices, vertexFormat: .float3,
                                          semantic: .vertex, vertexCount: vertexCount,
                                          dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
        let colorSource = SCNGeometrySource(buffer: colors, vertexFormat: .float4,
                                            semantic: .color, vertexCount: vertexCount,
                                            dataOffset: 0, dataStride: MemoryLayout<SIMD4<Float>>.stride)
        var indices = [Int32]()
        indices.reserveCapacity(shown.count * 2)
        for e in 0..<shown.count {
            indices.append(Int32(e * 4))       // endpoint A
            indices.append(Int32(e * 4 + 2))   // endpoint B
        }
        let element = SCNGeometryElement(data: Data(bytes: &indices, count: indices.count * 4),
                                         primitiveType: .line,
                                         primitiveCount: shown.count,
                                         bytesPerIndex: 4)
        let geometry = SCNGeometry(sources: [posSource, colorSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = NSColor.white
        material.blendMode = .add
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = false
        geometry.materials = [material]
        linesNode?.removeFromParentNode()
        let node = SCNNode(geometry: geometry)
        node.renderingOrder = 0
        scene.rootNode.addChildNode(node)
        linesNode = node
        RenderLog.error("rebuildEdges: shader unavailable — built FALLBACK line-primitive edges (\(shown.count))")
    }

    private func recolorEdges(_ s: GraphRenderState) {
        guard let lineColorBuffer, !shownEdges.isEmpty else { return }
        let focus = s.hovered >= 0 ? s.hovered : s.selected
        let base = SIMD3<Float>(0x8e, 0x8e, 0x93) / 255
        let hot = SIMD3<Float>(0x0a, 0x84, 0xff) / 255
        var colors = [SIMD4<Float>](repeating: .zero, count: shownEdges.count * 4)
        for (i, e) in shownEdges.enumerated() {
            let isHot = focus >= 0 && (e.a == focus || e.b == focus)
            let c = isHot ? hot : base
            // the web's weight-scaled brightness × the user's edge-brightness slider
            var lum: Float = isHot ? 0.9 : min(1, min(0.5, 0.10 + Float(e.w) * 0.7) * s.edgeLuminance)
            if s.dimEdges && !(e.a < s.emphasized.count && e.b < s.emphasized.count
                               && s.emphasized[e.a] && s.emphasized[e.b]) {
                lum *= 0.12
            }
            let v = SIMD4<Float>(c.x * lum, c.y * lum, c.z * lum, 1)
            colors[i * 4] = v
            colors[i * 4 + 1] = v
            colors[i * 4 + 2] = v
            colors[i * 4 + 3] = v
        }
        colors.withUnsafeBytes { lineColorBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }

    private func updateEdgePositions(_ positions: [SIMD3<Float>]) {
        guard let lineVertexBuffer, let lineOtherBuffer, !shownEdges.isEmpty, positions.count == nodeCount else { return }
        // consistency invariant: these edges were built against exactly this
        // node count. A mismatched frame is superseded — skip it, never trap.
        guard positions.count == shownEdgesNodeCount else {
            if !staleEdgeFrameLogged {
                staleEdgeFrameLogged = true
                RenderLog.error("updateEdgePositions: skipping superseded frame — edges built for \(shownEdgesNodeCount) nodes, positions have \(positions.count)")
            }
            return
        }
        var verts = [SIMD3<Float>](repeating: .zero, count: shownEdges.count * 4)
        var others = [SIMD3<Float>](repeating: .zero, count: shownEdges.count * 4)
        for (i, e) in shownEdges.enumerated() {
            // defensive: internally consistent by construction, but log-and-
            // skip beats a render-thread trap if that ever breaks
            guard e.a < positions.count, e.b < positions.count else {
                if !staleEdgeFrameLogged {
                    staleEdgeFrameLogged = true
                    RenderLog.error("updateEdgePositions: edge \(e.a)-\(e.b) out of bounds for \(positions.count) nodes — skipped")
                }
                continue
            }
            let a = positions[e.a], b = positions[e.b]
            verts[i * 4] = a; verts[i * 4 + 1] = a
            verts[i * 4 + 2] = b; verts[i * 4 + 3] = b
            others[i * 4] = b; others[i * 4 + 1] = b
            others[i * 4 + 2] = a; others[i * 4 + 3] = a
        }
        verts.withUnsafeBytes { lineVertexBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        others.withUnsafeBytes { lineOtherBuffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }

    private func syncRings(_ s: GraphRenderState) {
        guard let sim = simulation else { return }
        func place(_ ring: SCNNode?, at index: Int) {
            guard let ring else { return }
            if index >= 0, index < nodeCount, s.visible[index] {
                let p = sim.positions[index]
                ring.position = SCNVector3(p.x, p.y, p.z)
                let scale = CGFloat(s.radii[index] * 3)
                ring.scale = SCNVector3(scale, scale, 1)
                ring.isHidden = false
            } else {
                ring.isHidden = true
            }
        }
        place(ringSelected, at: s.selected)
        place(ringHovered, at: s.hovered != s.selected ? s.hovered : -1)
        syncBridge(s, positions: sim.positions)
    }

    /// Dashed white line for the selected insight gap's candidate bridge —
    /// plain line segments with alternating gaps, rebuilt from live positions.
    private func syncBridge(_ s: GraphRenderState, positions: [SIMD3<Float>]) {
        guard let pair = s.bridge, pair.a < positions.count, pair.b < positions.count else {
            bridgeNode?.removeFromParentNode()
            bridgeNode = nil
            bridgePair = nil
            return
        }
        let a = positions[pair.a], b = positions[pair.b]
        let dashes = 14
        var verts: [SCNVector3] = []
        for d in 0..<dashes {
            let t0 = Float(d) / Float(dashes)
            let t1 = t0 + 0.6 / Float(dashes)          // 60% dash, 40% gap
            let p0 = a + (b - a) * t0
            let p1 = a + (b - a) * t1
            verts.append(SCNVector3(p0.x, p0.y, p0.z))
            verts.append(SCNVector3(p1.x, p1.y, p1.z))
        }
        let source = SCNGeometrySource(vertices: verts)
        let indices = (0..<Int32(verts.count)).map { $0 }
        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = NSColor.white
        material.blendMode = .add
        material.writesToDepthBuffer = false
        material.readsFromDepthBuffer = false
        geometry.materials = [material]
        bridgeNode?.removeFromParentNode()
        let node = SCNNode(geometry: geometry)
        node.renderingOrder = 9
        scene.rootNode.addChildNode(node)
        bridgeNode = node
        bridgePair = pair
    }

    // MARK: - axes helpers (lines, ticks, grid)

    private func buildAxesHelpers(_ s: GraphRenderState) {
        axesNode?.removeFromParentNode()
        axesNode = nil
        guard let axes = s.axes else { return }
        let group = SCNNode()
        func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ color: NSColor, _ opacity: CGFloat) {
            let src = SCNGeometrySource(vertices: [SCNVector3(a.x, a.y, a.z), SCNVector3(b.x, b.y, b.z)])
            let el = SCNGeometryElement(indices: [Int32(0), Int32(1)], primitiveType: .line)
            let g = SCNGeometry(sources: [src], elements: [el])
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = color.withAlphaComponent(opacity)
            m.blendMode = .alpha
            m.writesToDepthBuffer = false
            g.materials = [m]
            group.addChildNode(SCNNode(geometry: g))
        }
        line([-760, 0, 0], [760, 0, 0], NSColor(hexRGB: 0xff9f0a), 0.5)
        line([0, -460, 0], [0, 460, 0], NSColor(hexRGB: 0x30d158), 0.5)
        line([0, 0, -460], [0, 0, 460], NSColor(hexRGB: 0x64d2ff), 0.5)
        for tick in axes.yearTicks {
            line([tick.x, -14, 0], [tick.x, 14, 0], NSColor(hexRGB: 0xff9f0a), 0.55)
        }
        // floor grid, 8 divisions over 1600 units at y = -470
        let gridColor = NSColor(hexRGB: 0x2c2c2e)
        for i in 0...8 {
            let t = Float(i) / 8 * 1600 - 800
            line([t, -470, -800], [t, -470, 800], gridColor, 0.35)
            line([-800, -470, t], [800, -470, t], gridColor, 0.35)
        }
        group.isHidden = s.layoutMode != .axes
        scene.rootNode.addChildNode(group)
        axesNode = group
    }

    // MARK: - camera

    /// Elevation clamp: 0.01 rad (≈0.6°) from the exact pole — a true
    /// top-down view is reachable while the look-at basis stays
    /// well-conditioned. (Was 0.08 ≈ 4.6°, which stopped visibly short.)
    static let phiMin: Float = 0.01
    static let phiMax: Float = .pi - 0.01

    func applyCamera() {
        var c = orbit
        c.phi = max(Self.phiMin, min(Self.phiMax, c.phi))
        c.r = max(120, min(9000, c.r))
        let position = SIMD3<Float>(
            c.target.x + c.r * sin(c.phi) * sin(c.theta),
            c.target.y + c.r * cos(c.phi),
            c.target.z + c.r * sin(c.phi) * cos(c.theta)
        )
        cameraNode.position = SCNVector3(position.x, position.y, position.z)
        // The web reference's three.js lookAt uses camera.up, which stays
        // world-up forever — the horizon can never roll. SceneKit's bare
        // look(at:) derives roll from the node's CURRENT orientation, so roll
        // accumulated across orbits/tweens/fits and visually rotated the drag
        // axes (a 90° roll reads as fully transposed controls; partial roll
        // as diagonal drift). Pin the up vector explicitly.
        cameraNode.look(at: SCNVector3(c.target.x, c.target.y, c.target.z),
                        up: SCNVector3(0, 1, 0),
                        localFront: SCNVector3(0, 0, -1))
        wakeRendering()
    }

    /// Deltas arrive in the web's convention (y down). The default is the
    /// web's grab-the-globe feel; the invert preferences flip each axis for
    /// users who expect the camera to swing in the drag direction instead.
    /// Grab-the-globe, matching the web reference exactly (index.html:
    /// `theta -= dx*0.0044; phi -= dy*0.0044`): horizontal cursor delta
    /// drives AZIMUTH only, vertical drives ELEVATION only. Dragging down
    /// (dyCSS > 0, web y-down convention) lowers phi — the camera rises and
    /// the front face moves down, ending in a top-down view.
    func orbitBy(dxCSS: Float, dyCSS: Float) {
        let dx = orbitInvertX ? -dxCSS : dxCSS
        let dy = orbitInvertY ? -dyCSS : dyCSS
        var c = orbit
        c.theta -= dx * 0.0044
        c.phi = max(Self.phiMin, min(Self.phiMax, c.phi - dy * 0.0044))
        orbit = c
    }

    func panBy(dxCSS: Float, dyCSS: Float) {
        var c = orbit
        let camPos = SIMD3<Float>(Float(cameraNode.position.x), Float(cameraNode.position.y), Float(cameraNode.position.z))
        let up = SIMD3<Float>(0, 1, 0)
        let right = simd_normalize(simd_cross(camPos - c.target, up))
        c.target += right * (dxCSS * c.r * 0.0011)
        c.target += up * (dyCSS * c.r * 0.0011)
        orbit = c
    }

    func zoomBy(deltaY: Float) {
        var c = orbit
        c.r = max(120, min(9000, c.r * exp(deltaY * 0.00125)))
        orbit = c
    }

    func focus(on index: Int, zoom: Bool) {
        guard index >= 0, index < displayPositions.count else { return }
        var c = orbit
        c.target = displayPositions[index]
        if zoom { c.r = min(c.r, 560) }
        orbit = c
    }

    func fitView() {
        stateLock.lock()
        let vis = state.visible
        let positions = _displayPositions      // lock-mirrored; never the live sim
        stateLock.unlock()
        var n = 0
        var center = SIMD3<Float>.zero
        for i in 0..<positions.count where i < vis.count && vis[i] {
            center += positions[i]
            n += 1
        }
        guard n > 0 else { return }
        center /= Float(n)
        var maxD: Float = 0
        for i in 0..<positions.count where i < vis.count && vis[i] {
            maxD = max(maxD, simd_length_squared(positions[i] - center))
        }
        var c = orbit
        c.target = center
        c.r = maxD.squareRoot() * 2.1 + 260
        orbit = c
    }

    /// Nearest visible node to a view-space point, in screen pixels — manual
    /// picking because SceneKit hit-testing ignores point primitives.
    func pick(at point: CGPoint, in view: SCNView, searchSet: Set<Int>?, selected: Int) -> Int {
        stateLock.lock()
        let s = state
        stateLock.unlock()
        let positions = displayPositions
        guard !positions.isEmpty else { return -1 }
        let threshold: CGFloat = max(9, CGFloat(orbit.r) * 0.008)
        var best = -1
        var bestInSearch = -1
        var bestDist = threshold * threshold
        var bestSearchDist = threshold * threshold
        for i in 0..<positions.count {
            guard i < s.visible.count, s.visible[i] else { continue }
            let p = positions[i]
            let projected = view.projectPoint(SCNVector3(p.x, p.y, p.z))
            guard projected.z < 1 else { continue }
            let dx = CGFloat(projected.x) - point.x
            let dy = CGFloat(projected.y) - point.y
            let d2 = dx * dx + dy * dy
            if d2 < bestDist { bestDist = d2; best = i }
            if let set = searchSet, (set.contains(i) || selected == i), d2 < bestSearchDist {
                bestSearchDist = d2
                bestInSearch = i
            }
        }
        if searchSet != nil && bestInSearch >= 0 { return bestInSearch }
        return best
    }
}
