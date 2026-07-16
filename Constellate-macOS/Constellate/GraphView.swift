import SwiftUI
import SceneKit
import simd
import ConstellateCore

/// SCNView subclass handling the web app's control scheme: drag to orbit,
/// shift/right-drag to pan, scroll or pinch to zoom, two-finger double-tap to
/// fit, hover to highlight, click to open.
final class GraphNSView: SCNView {
    weak var controller: GraphSceneController?
    var onHover: ((Int) -> Void)?
    /// (hit index, cmd held) — cmd-click toggles multi-select membership.
    var onClick: ((Int, Bool) -> Void)?
    var onEscape: (() -> Void)?
    var pickContext: (() -> (searchSet: Set<Int>?, selected: Int))?

    private var dragging = false
    private var moved = false
    private var panning = false
    private var lastPoint = NSPoint.zero
    private var trackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let ta = NSTrackingArea(rect: bounds,
                                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        moved = false
        panning = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command)
        lastPoint = convert(event.locationInWindow, from: nil)
    }

    override func rightMouseDown(with event: NSEvent) {
        dragging = true
        moved = false
        panning = true
        lastPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) { drag(event) }
    override func rightMouseDragged(with event: NSEvent) { drag(event) }

    private func drag(_ event: NSEvent) {
        guard dragging, let controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dx = Float(p.x - lastPoint.x)
        let dy = Float(p.y - lastPoint.y)
        if abs(dx) + abs(dy) > 3 { moved = true }
        // AppKit's y axis points up; the web's pointer deltas point down
        if panning {
            controller.panBy(dxCSS: dx, dyCSS: -dy)
        } else {
            controller.orbitBy(dxCSS: dx, dyCSS: -dy)
        }
        lastPoint = p
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragging = false }
        guard !moved, let controller else { return }
        // projectPoint and locationInWindow both use the view's y-up space
        let p = convert(event.locationInWindow, from: nil)
        let ctx = pickContext?() ?? (searchSet: nil, selected: -1)
        let hit = controller.pick(at: p, in: self, searchSet: ctx.searchSet, selected: ctx.selected)
        onClick?(hit, event.modifierFlags.contains(.command))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {          // Escape
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func rightMouseUp(with event: NSEvent) { dragging = false }

    override func mouseMoved(with event: NSEvent) {
        guard !dragging, let controller else { return }
        let p = convert(event.locationInWindow, from: nil)
        let ctx = pickContext?() ?? (searchSet: nil, selected: -1)
        let hit = controller.pick(at: p, in: self, searchSet: ctx.searchSet, selected: ctx.selected)
        onHover?(hit)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(-1)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = Float(event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10)
        controller?.zoomBy(deltaY: -delta)
    }

    override func magnify(with event: NSEvent) {
        // zoomBy scales the orbit radius by exp(deltaY * 0.00125); inverting that
        // maps a pinch increment m to an exact radius factor of 1/(1+m), so a 5%
        // finger spread zooms in by 5% — the same feel as two-finger scroll.
        let m = Float(event.magnification)
        guard m > -1 else { return }
        controller?.zoomBy(deltaY: -log(1 + m) / 0.00125)
    }

    override func smartMagnify(with event: NSEvent) {
        controller?.fitView()
    }
}

struct GraphView: NSViewRepresentable {
    @Bindable var model: AppModel
    let controller: GraphSceneController

    func makeNSView(context: Context) -> GraphNSView {
        let view = GraphNSView()
        controller.onRenderProblem = { message in
            MainActor.assumeIsolated { model.statusMessage = message }
        }
        controller.attach(to: view)
        view.controller = controller
        view.onHover = { i in
            if model.hovered != i {
                model.hovered = i
                model.drawGeneration += 1
            }
        }
        view.onClick = { i, additive in
            if additive {
                model.toggleMultiSelect(i)
            } else if i >= 0 {
                model.select(i)
            } else if model.selected >= 0 {
                model.select(-1)
            }
        }
        // Escape unwinds progressively: multi-select → selection → search
        view.onEscape = {
            if !model.multiSelection.isEmpty {
                model.clearMultiSelect()
            } else if model.selected >= 0 {
                model.select(-1)
            } else if model.searchSet != nil {
                if let set = model.setSearchField { set("") } else { model.runSearch("") }
            }
        }
        view.pickContext = { (model.searchSet, model.selected) }
        model.probeOrbit = { [weak controller] dx, dy in controller?.orbitBy(dxCSS: dx, dyCSS: dy) }
        model.probeZoom = { [weak controller] delta in controller?.zoomBy(deltaY: delta) }
        context.coordinator.startLabelTimer(view: view, model: model, controller: controller)
        return view
    }

    func updateNSView(_ view: GraphNSView, context: Context) {
        let s = makeRenderState()
        RenderLog.trace("updateNSView: gen=\(s.universeGeneration) edges=\(s.edges.count) drawKey=\(s.drawKey)")
        controller.updateViewport(size: view.bounds.size,
                                  scale: view.window?.backingScaleFactor
                                      ?? NSScreen.main?.backingScaleFactor ?? 2)
        controller.apply(state: s)
        // Port of the web's `if (fresh) setTimeout(fitView, 600)`: a fresh
        // universe re-targets the orbit at the cloud centroid. Without this the
        // camera keeps orbiting the origin while the settled cloud sits off to
        // one side, and dragging appears to move the scene against the gesture
        // (most nodes end up beyond the pivot).
        context.coordinator.autoFitIfFresh(generation: model.universeGeneration,
                                           nodeCount: model.conversations.count,
                                           controller: controller)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Snapshot AppModel into the render-thread state, mirroring the web `draw()`.
    private func makeRenderState() -> GraphRenderState {
        var s = GraphRenderState()
        let convs = model.conversations
        let n = convs.count
        s.universeGeneration = model.universeGeneration
        s.layoutMode = model.layoutMode
        s.reduceMotion = model.reduceMotion
        s.titles = convs.map(\.title)
        s.radii = convs.map { nodeRadius(words: $0.words) }
        s.edges = model.edges
        s.selected = model.selected
        s.hovered = model.hovered
        s.searchSet = model.searchSet
        s.axes = model.axesLayout
        s.communities = model.byConv
        s.darkBackground = true

        let focus = model.hovered >= 0 ? model.hovered : model.selected
        var neighbors = Set<Int>()
        if focus >= 0 {
            neighbors.insert(focus)
            for e in model.edges {
                if e.a == focus { neighbors.insert(e.b) }
                if e.b == focus { neighbors.insert(e.a) }
            }
        }
        if let insight = model.insightFocus {
            neighbors.formUnion(insight.members)
            s.bridge = insight.bridge
            s.dimEdges = true
        }
        if !model.multiSelection.isEmpty {
            neighbors.formUnion(model.multiSelection)
        }
        s.dimOthers = focus >= 0 || model.searchSet != nil || model.insightFocus != nil
            || !model.multiSelection.isEmpty

        s.colors = (0..<n).map { i in colorFor(i, convs[i]) }
        s.visible = (0..<n).map { model.nodeVisible($0) }
        s.emphasized = (0..<n).map { i in
            (focus >= 0 && neighbors.contains(i)) || (model.searchSet?.contains(i) ?? false)
                || (model.insightFocus != nil && neighbors.contains(i))
                || model.multiSelection.contains(i)
        }
        s.labelIndices = labelIndices(visible: s.visible, radii: s.radii)
        s.edgeLuminance = Float(model.edgeLuminance)
        s.edgeWidth = Float(model.edgeWidth)
        s.nodeSizeScale = Float(model.nodeSizeScale)
        s.glowIntensity = Float(model.glowIntensity)
        s.showEdges = model.showLinks
        s.invertOrbitX = model.invertOrbitX
        s.invertOrbitY = model.invertOrbitY
        s.drawKey = "\(model.drawGeneration):\(model.filters.providers.hashValue):\(model.filters.cluster):\(model.filters.timeMin)-\(model.filters.timeMax)"
        return s
    }

    private func colorFor(_ i: Int, _ c: Conversation) -> SIMD4<Float> {
        var rgb: SIMD3<Float>
        switch model.colorMode {
        case .cluster:
            let ci = i < model.byConv.count ? model.byConv[i] : -1
            rgb = (ci >= 0 && ci < model.clusters.count
                   ? clusterPalette[clusterColorIndex(model.clusters[ci].label)]
                   : NSColor(hexRGB: 0x48484a)).srgbVector
        case .age, .words:
            // ordered two-anchor ramp, interpolated in OKLab so it reads as a
            // sequence rather than a hue accident
            let t: Float
            if model.colorMode == .age {
                t = Float(max(0, min(1, (c.created - model.ageMin) / model.ageSpan)))
            } else {
                t = Float(max(0, min(1, (log(1 + Double(c.words)) - model.wordLogMin) / model.wordLogSpan)))
            }
            let low = (NSColor(hexRGBString: model.gradientLowHex) ?? NSColor(hexRGB: 0x5c66a6)).srgbVector
            let high = (NSColor(hexRGBString: model.gradientHighHex) ?? NSColor(hexRGB: 0xcca67c)).srgbVector
            rgb = oklabMix(low, high, t)
        case .provider:
            rgb = model.effectiveProviderColor(c.provider).srgbVector
        }
        rgb = oklabLumScaled(rgb, Float(model.nodeLuminance))
        return SIMD4(rgb.x, rgb.y, rgb.z, 1)
    }

    /// Which conversations get floating title labels — the web's updateLabels rule.
    private func labelIndices(visible: [Bool], radii: [Float]) -> [Int] {
        guard model.showLabels else { return [] }
        var show: [Int] = []
        var seen = Set<Int>()
        func add(_ i: Int) {
            if i >= 0, i < visible.count, seen.insert(i).inserted { show.append(i) }
        }
        add(model.selected)
        if let set = model.searchSet {
            for i in set.sorted() {
                add(i)
                if show.count >= 36 { break }
            }
        } else if model.selected < 0 {
            let bySize = (0..<visible.count)
                .filter { visible[$0] }
                .sorted { radii[$0] != radii[$1] ? radii[$0] > radii[$1] : $0 < $1 }
                .prefix(22)
            for i in bySize { add(i) }
        }
        return Array(show.prefix(60))
    }

    private struct WeakBox<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
    }

    @MainActor
    final class Coordinator {
        private var timer: Timer?
        private var overlay: LabelOverlay?
        private var fittedGeneration = Int.min

        func autoFitIfFresh(generation: Int, nodeCount: Int, controller: GraphSceneController) {
            guard nodeCount > 0, generation != fittedGeneration else { return }
            fittedGeneration = generation
            let controllerRef = WeakBox(value: controller)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                controllerRef.value?.fitView()
            }
        }

        func startLabelTimer(view: GraphNSView, model: AppModel, controller: GraphSceneController) {
            timer?.invalidate()   // a re-made NSView must not stack timers
            let overlay = LabelOverlay(view: view)
            self.overlay = overlay
            // GraphSceneController is not @MainActor (render-thread work under its own
            // lock), so it is not Sendable and cannot be captured directly in the
            // @Sendable timer closure; the timer fires on the main run loop and
            // assumeIsolated asserts that.
            let controllerRef = WeakBox(value: controller)
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak view, weak model] _ in
                MainActor.assumeIsolated {
                    guard let view, let model, let controller = controllerRef.value, view.window != nil else { return }
                    overlay.update(view: view, model: model, controller: controller)
                }
            }
        }

        deinit {
            timer?.invalidate()
        }
    }
}

/// Pool of CATextLayers floated over the SCNView — node titles, axis pole
/// labels, and year ticks, matching the web's #labels3d div pool.
@MainActor
final class LabelOverlay {
    private let container = CALayer()
    private var pool: [CATextLayer] = []
    /// Last-applied values per pool slot. The timer fires at 30 Hz whether or
    /// not anything moved; every unguarded CATextLayer property write
    /// invalidates the layer and re-rasterizes it (glyphs + shadow), so a
    /// static scene would otherwise redraw ~70 layers 30× per second forever.
    private struct Applied: Equatable {
        var text: String
        var fontSize: CGFloat
        var dim: Bool
        var axis: Bool
        var frame: CGRect
    }
    private var applied: [Applied?] = []

    init(view: NSView) {
        view.wantsLayer = true
        container.zPosition = 5
        view.layer?.addSublayer(container)
    }

    func update(view: GraphNSView, model: AppModel, controller: GraphSceneController) {
        let updateStart = RenderLog.verbose ? CACurrentMediaTime() : 0
        defer {
            if RenderLog.verbose {
                let ms = (CACurrentMediaTime() - updateStart) * 1000
                if ms > 4 { RenderLog.trace(String(format: "LabelOverlay.update slow: %.1fms", ms)) }
            }
        }
        let positions = controller.displayPositions
        let bounds = view.bounds
        var used = 0

        // real backing scale (Retina), refreshed if the window moves displays
        let scale = view.window?.backingScaleFactor ?? 2
        if scale != layerScale {
            layerScale = scale
            for layer in pool { layer.contentsScale = scale }
        }

        // Adaptive culling: far enough out, title labels overlap into mush and
        // cost compositor time for nothing. Budget tapers with orbit radius —
        // full at r ≤ 2400, zero at r ≥ 5200 (calibrated against captures at
        // several zoom levels). Selected, search matches, and the axis end
        // labels/ticks always stay.
        let r = controller.orbit.r
        let zoomFade = max(0, min(1, (5200 - Double(r)) / (5200 - 2400)))
        let titleBudget = Int((Double(22) * zoomFade).rounded())

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            for i in used..<pool.count where applied[i] != nil {
                pool[i].isHidden = true
                applied[i] = nil
            }
            CATransaction.commit()
        }

        func place(_ world: SIMD3<Float>, _ text: String, dim: Bool, axis: Bool) {
            let p = view.projectPoint(SCNVector3(CGFloat(world.x), CGFloat(world.y), CGFloat(world.z)))
            guard p.z < 1 else { return }
            // view space, y up — same space CALayer frames use in a layer-backed view
            let x = CGFloat(p.x)
            let y = CGFloat(p.y)
            guard x > -80, x < bounds.width + 80, y > 0, y < bounds.height else { return }
            let layer = layerAt(used)
            let slot = used
            used += 1
            let w = min(280, CGFloat(text.count) * 7 + 14)
            let next = Applied(text: text, fontSize: axis ? 10.5 : 11, dim: dim, axis: axis,
                               frame: CGRect(x: x - w / 2, y: y + 4, width: w, height: 16))
            guard applied[slot] != next else { return }
            let prior = applied[slot]
            applied[slot] = next
            if prior?.text != next.text { layer.string = next.text }
            if prior?.fontSize != next.fontSize { layer.fontSize = next.fontSize }
            if prior?.dim != next.dim || prior?.axis != next.axis {
                layer.foregroundColor = (axis ? NSColor.secondaryLabelColor : (dim ? NSColor.tertiaryLabelColor : NSColor.labelColor)).cgColor
            }
            if prior == nil { layer.isHidden = false }
            if prior?.frame != next.frame { layer.frame = next.frame }
        }

        if model.layoutMode == .axes, let axes = model.axesLayout {
            if let info = model.axesInfo, info.count == 3 {
                // end labels + ticks reflect whatever each axis is mapped to
                if !info[0].posLabel.isEmpty { place(SIMD3(790, 0, 0), info[0].posLabel, dim: false, axis: true) }
                if !info[0].negLabel.isEmpty { place(SIMD3(-790, 0, 0), info[0].negLabel, dim: false, axis: true) }
                if !info[1].posLabel.isEmpty { place(SIMD3(0, 495, 0), info[1].posLabel, dim: false, axis: true) }
                if !info[1].negLabel.isEmpty { place(SIMD3(0, -495, 0), info[1].negLabel, dim: false, axis: true) }
                if !info[2].posLabel.isEmpty { place(SIMD3(0, 0, 495), info[2].posLabel, dim: false, axis: true) }
                if !info[2].negLabel.isEmpty { place(SIMD3(0, 0, -495), info[2].negLabel, dim: false, axis: true) }
                for tick in info[0].ticks { place(SIMD3(tick.t, -34, 0), tick.label, dim: false, axis: true) }
                for tick in info[1].ticks { place(SIMD3(0, tick.t, -34), tick.label, dim: false, axis: true) }
                for tick in info[2].ticks { place(SIMD3(0, -34, tick.t), tick.label, dim: false, axis: true) }
            } else {
                let j: ([String]) -> String = { $0.prefix(2).joined(separator: " · ") }
                place(SIMD3(790, 0, 0), "now →", dim: false, axis: true)
                place(SIMD3(-790, 0, 0), "← earliest", dim: false, axis: true)
                place(SIMD3(0, 495, 0), j(axes.ax1.pos), dim: false, axis: true)
                place(SIMD3(0, -495, 0), j(axes.ax1.neg), dim: false, axis: true)
                place(SIMD3(0, 0, 495), j(axes.ax2.pos), dim: false, axis: true)
                place(SIMD3(0, 0, -495), j(axes.ax2.neg), dim: false, axis: true)
                for tick in axes.yearTicks {
                    place(SIMD3(tick.x, -34, 0), String(tick.year), dim: false, axis: true)
                }
            }
        }

        guard !positions.isEmpty else { return }
        var indices: [Int] = []
        if model.selected >= 0 { indices.append(model.selected) }
        if let set = model.searchSet {
            for i in set.sorted() where i != model.selected {
                indices.append(i)
                if indices.count >= 36 { break }
            }
        } else if model.selected < 0, model.showLabels, titleBudget > 0 {
            let radii = model.conversations.map { nodeRadius(words: $0.words) }
            indices = (0..<model.conversations.count)
                .filter { model.nodeVisible($0) && Self.labelWorthy(model.conversation($0)?.title ?? "") }
                .sorted { radii[$0] != radii[$1] ? radii[$0] > radii[$1] : $0 < $1 }
                .prefix(titleBudget)
                .map { $0 }
        }
        guard model.showLabels || model.selected >= 0 else { return }
        for i in indices {
            guard i < positions.count, model.nodeVisible(i), used < 60,
                  let conv = model.conversation(i) else { continue }
            let dim = model.searchSet.map { !$0.contains(i) } ?? false
            place(positions[i], String(conv.title.prefix(44)), dim: dim, axis: false)
        }
    }

    private var layerScale: CGFloat = 2

    /// Bare quiz-answer prompts ("1", "2", "d") make useless floating labels;
    /// auto-labels need at least one letter and three characters. Selected and
    /// searched conversations still label regardless.
    static func labelWorthy(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces)
        return t.count >= 3 && t.rangeOfCharacter(from: .letters) != nil
    }

    private func layerAt(_ i: Int) -> CATextLayer {
        while applied.count <= i { applied.append(nil) }
        while pool.count <= i {
            let layer = CATextLayer()
            layer.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            layer.alignmentMode = .center
            layer.truncationMode = .end
            layer.contentsScale = layerScale
            // Legibility comes from a semi-opaque rounded chip, NOT a layer
            // shadow: a shadow without shadowPath forces an offscreen alpha-
            // mask pass per moving layer per frame — during zoom that stalled
            // the whole compositor (measured: worst frame 311 ms with labels
            // on vs 22 ms with labels off on the identical sweep).
            layer.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
            layer.cornerRadius = 4
            layer.masksToBounds = true
            container.addSublayer(layer)
            pool.append(layer)
        }
        return pool[i]
    }
}
