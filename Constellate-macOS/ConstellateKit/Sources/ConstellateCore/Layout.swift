import Foundation
import simd

// Layout math ported from index.html: the axes layout (X = time with year
// ticks, Y/Z = PCA topic axes with robust p05–p95 scaling) and the galaxy
// force simulation (3D Barnes-Hut repulsion, similarity-weighted springs,
// mild centering gravity).

public struct AxesLayout {
    public let targets: [SIMD3<Float>]
    public let ax1: AxisPoles
    public let ax2: AxisPoles
    public let t0: Double
    public let t1: Double
    /// X positions of January 1 for each year inside [t0, t1].
    public let yearTicks: [(year: Int, x: Float)]
}

/// Robust p05..p95 mapping — port of `scale` in computeAxes.
func robustScale(_ vals: [Double], _ lo: Double, _ hi: Double) -> [Double] {
    let sorted = vals.sorted()
    func p(_ q: Double) -> Double {
        let idx = Int((q * Double(sorted.count)).rounded(.down))
        return sorted[max(0, min(sorted.count - 1, idx))]
    }
    let a = p(0.05), b = p(0.95)
    var span = b - a
    if span == 0 { span = 1 }
    return vals.map { v in
        max(lo * 1.15, min(hi * 1.15, lo + (v - a) / span * (hi - lo)))
    }
}

public func computeAxesLayout(convs: [Conversation], pca: PCAResult) -> AxesLayout? {
    guard !convs.isEmpty else { return nil }
    let times = convs.map { $0.created }
    let t0 = times.min() ?? 0
    let t1 = (times.max() ?? 0) + 1
    let ys = robustScale(pca.coords.map { $0.0 }, -420, 420)
    let zs = robustScale(pca.coords.map { $0.1 }, -420, 420)
    var targets = [SIMD3<Float>]()
    targets.reserveCapacity(convs.count)
    for i in 0..<convs.count {
        targets.append(SIMD3(
            Float(-720 + (times[i] - t0) / (t1 - t0) * 1440),
            Float(ys[i]),
            Float(zs[i])
        ))
    }
    var ticks: [(Int, Float)] = []
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone.current
    let y0 = cal.component(.year, from: Date(timeIntervalSince1970: t0 / 1000))
    let y1 = cal.component(.year, from: Date(timeIntervalSince1970: t1 / 1000))
    for y in y0...max(y0, y1) {
        guard let d = cal.date(from: DateComponents(year: y, month: 1, day: 1)) else { continue }
        let t = d.timeIntervalSince1970 * 1000
        if t < t0 || t > t1 { continue }
        ticks.append((y, Float(-720 + (t - t0) / (t1 - t0) * 1440)))
    }
    return AxesLayout(targets: targets, ax1: pca.ax1, ax2: pca.ax2, t0: t0, t1: t1, yearTicks: ticks)
}

/// Node radius rule from `rebuildNodes`: sized by word count.
public func nodeRadius(words: Int) -> Float {
    4 + min(13, Float(Double(max(words, 1)).squareRoot()) / 8)
}

// MARK: - Configurable axes (native extension)

/// What a spatial axis encodes in the axes layout. The web reference is fixed
/// to time / topic 1 / topic 2; the native app lets each axis be remapped.
public enum AxisField: String, Codable, CaseIterable, Sendable {
    case time, topic1, topic2, words, messages, provider

    public var label: String {
        switch self {
        case .time: return "Time"
        case .topic1: return "Topic axis 1"
        case .topic2: return "Topic axis 2"
        case .words: return "Word count"
        case .messages: return "Message count"
        case .provider: return "Provider"
        }
    }
}

public struct AxesMapping: Codable, Equatable, Sendable {
    public var x: AxisField
    public var y: AxisField
    public var z: AxisField
    public init(x: AxisField, y: AxisField, z: AxisField) { self.x = x; self.y = y; self.z = z }
    public static let standard = AxesMapping(x: .time, y: .topic1, z: .topic2)
}

/// End labels and ticks for one mapped axis, for the overlay/legend.
public struct AxisInfo: Sendable {
    public let field: AxisField
    public let negLabel: String
    public let posLabel: String
    /// Positions along the axis carrying names (years for time, provider lanes).
    public let ticks: [(label: String, t: Float)]
}

public struct MappedAxes {
    public let layout: AxesLayout
    public let x: AxisInfo
    public let y: AxisInfo
    public let z: AxisInfo
}

private func axisComponent(_ field: AxisField, convs: [Conversation], pca: PCAResult,
                           limit: Double) -> (values: [Double], info: AxisInfo) {
    switch field {
    case .time:
        let times = convs.map(\.created)
        let t0 = times.min() ?? 0
        let t1 = (times.max() ?? 0) + 1
        let vals = times.map { -limit + ($0 - t0) / (t1 - t0) * (2 * limit) }
        var ticks: [(String, Float)] = []
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let y0 = cal.component(.year, from: Date(timeIntervalSince1970: t0 / 1000))
        let y1 = cal.component(.year, from: Date(timeIntervalSince1970: t1 / 1000))
        for y in y0...max(y0, y1) {
            guard let d = cal.date(from: DateComponents(year: y, month: 1, day: 1)) else { continue }
            let t = d.timeIntervalSince1970 * 1000
            if t < t0 || t > t1 { continue }
            ticks.append((String(y), Float(-limit + (t - t0) / (t1 - t0) * (2 * limit))))
        }
        return (vals, AxisInfo(field: field, negLabel: "← earliest", posLabel: "now →", ticks: ticks))
    case .topic1:
        let vals = robustScale(pca.coords.map { $0.0 }, -limit, limit)
        return (vals, AxisInfo(field: field, negLabel: pca.ax1.neg.joined(separator: " · "),
                               posLabel: pca.ax1.pos.joined(separator: " · "), ticks: []))
    case .topic2:
        let vals = robustScale(pca.coords.map { $0.1 }, -limit, limit)
        return (vals, AxisInfo(field: field, negLabel: pca.ax2.neg.joined(separator: " · "),
                               posLabel: pca.ax2.pos.joined(separator: " · "), ticks: []))
    case .words:
        let vals = robustScale(convs.map { log(1 + Double($0.words)) }, -limit, limit)
        return (vals, AxisInfo(field: field, negLabel: "fewer words", posLabel: "more words", ticks: []))
    case .messages:
        let vals = robustScale(convs.map { Double($0.messages.count) }, -limit, limit)
        return (vals, AxisInfo(field: field, negLabel: "fewer messages", posLabel: "more messages", ticks: []))
    case .provider:
        let lanes = Array(Set(convs.map(\.provider))).sorted()
        let laneT: [String: Double] = Dictionary(uniqueKeysWithValues: lanes.enumerated().map { (i, p) in
            (p, lanes.count == 1 ? 0 : -limit + Double(i) / Double(lanes.count - 1) * (2 * limit))
        })
        let vals = convs.map { laneT[$0.provider] ?? 0 }
        let ticks = lanes.map { ($0, Float(laneT[$0] ?? 0)) }
        return (vals, AxisInfo(field: field, negLabel: "", posLabel: "", ticks: ticks))
    }
}

/// Generalized axes layout. The standard mapping delegates to the 1:1 web port
/// above so its coordinates stay bit-identical to the reference; other
/// mappings reuse the same robust p05–p95 scaling per axis.
public func computeAxesLayoutMapped(convs: [Conversation], pca: PCAResult, mapping: AxesMapping) -> MappedAxes? {
    guard !convs.isEmpty else { return nil }
    let xc = axisComponent(mapping.x, convs: convs, pca: pca, limit: 720)
    let yc = axisComponent(mapping.y, convs: convs, pca: pca, limit: 420)
    let zc = axisComponent(mapping.z, convs: convs, pca: pca, limit: 420)
    if mapping == .standard {
        guard let layout = computeAxesLayout(convs: convs, pca: pca) else { return nil }
        return MappedAxes(layout: layout, x: xc.info, y: yc.info, z: zc.info)
    }
    var targets = [SIMD3<Float>]()
    targets.reserveCapacity(convs.count)
    for i in 0..<convs.count {
        targets.append(SIMD3(Float(xc.values[i]), Float(yc.values[i]), Float(zc.values[i])))
    }
    // keep year ticks only when X still encodes time, mirroring the reference
    let times = convs.map(\.created)
    let t0 = times.min() ?? 0
    let t1 = (times.max() ?? 0) + 1
    let yearTicks: [(Int, Float)] = mapping.x == .time
        ? xc.info.ticks.compactMap { tick in Int(tick.label).map { ($0, tick.t) } }
        : []
    let layout = AxesLayout(targets: targets, ax1: pca.ax1, ax2: pca.ax2, t0: t0, t1: t1, yearTicks: yearTicks)
    return MappedAxes(layout: layout, x: xc.info, y: yc.info, z: zc.info)
}

// MARK: - Seeded random matching the JS LCG

/// The reference's LCG runs in JS doubles then coerces with `& 0x7fffffff`
/// (ToInt32). Reproducing that exactly keeps demo/seed layouts identical.
public struct JSRandom {
    var seed: Double
    public init(seed: Int) { self.seed = Double(seed) }

    public mutating func next() -> Double {
        let raw = seed * 1103515245 + 12345          // JS double arithmetic, may lose precision
        let truncated = raw.rounded(.towardZero)
        let wrapped = truncated.truncatingRemainder(dividingBy: 4294967296)
        let asInt32 = Int32(truncatingIfNeeded: Int64(wrapped))
        let masked = UInt32(bitPattern: asInt32) & 0x7fffffff
        seed = Double(masked)
        return seed / Double(0x7fffffff)
    }
}

// MARK: - Galaxy force simulation

/// 3D force-directed layout: Barnes-Hut octree repulsion, spring edges weighted
/// by similarity, centering gravity — a direct port of buildOct/tickSim.
public final class GalaxySimulation {
    public private(set) var positions: [SIMD3<Float>]
    private var velocities: [SIMD3<Float>]
    private let radii: [Float]
    private var edges: [Edge]
    public var alpha: Float = 0
    public var isRunning: Bool { alpha >= 0.012 }

    // Flat octree node pool, rebuilt each tick.
    private struct Oct {
        var x: Float, y: Float, z: Float, s: Float
        var mass: Float = 0
        var cx: Float = 0, cy: Float = 0, cz: Float = 0
        var kids: Int32 = -1        // index of first of 8 children, -1 = leaf
        var pt: Int32 = -1
    }
    private var pool: [Oct] = []

    /// Louvain community per node (-1 = unclustered). Native-only layout aid:
    /// members seed together and feel a weak pull toward their community's
    /// centroid, so communities separate into constellations instead of one
    /// undifferentiated ball (which is what pure repulsion + centering gravity
    /// produce on a weakly structured graph at ~1,000 nodes).
    private var communities: [Int] = []
    private var communityCount = 0

    public init(count: Int, radii: [Float], edges: [Edge], seededTargets: [SIMD3<Float>]?,
                communities: [Int]? = nil) {
        self.radii = radii
        self.edges = edges
        positions = Array(repeating: .zero, count: count)
        velocities = Array(repeating: .zero, count: count)
        var rnd = JSRandom(seed: 1234)
        // rnd()-0.5 in the reference — centered noise
        func noise() -> Float { Float(rnd.next() - 0.5) }
        if let communities, communities.count == count, let maxC = communities.max(), maxC >= 0 {
            self.communities = communities
            communityCount = maxC + 1
            // one direction per community on a golden-angle sphere; members
            // jitter around their center, unclustered nodes fill a wide shell
            let R: Float = 380 + 30 * Float(Double(communityCount).squareRoot())
            for i in 0..<count {
                let c = communities[i]
                if c >= 0 {
                    let center = Self.communityDirection(c, of: communityCount) * R
                    positions[i] = center + SIMD3(noise() * 130, noise() * 130, noise() * 130)
                } else {
                    positions[i] = SIMD3(noise() * 1600, noise() * 1600, noise() * 1600)
                }
            }
        } else {
            for i in 0..<count {
                if let t = seededTargets, i < t.count {
                    // semantic seed → galaxy converges pre-sorted
                    positions[i] = SIMD3(
                        t[i].x * 0.55 + noise() * 120,
                        t[i].y * 0.8 + noise() * 120,
                        t[i].z * 0.8 + noise() * 120
                    )
                } else {
                    positions[i] = SIMD3(noise() * 900, noise() * 900, noise() * 900)
                }
            }
        }
    }

    static func communityDirection(_ k: Int, of n: Int) -> SIMD3<Float> {
        let y = 1 - 2 * (Float(k) + 0.5) / Float(max(1, n))
        let r = (1 - y * y).squareRoot()
        let phi = Float(k) * 2.3999632           // golden angle
        return SIMD3(r * cos(phi), y, r * sin(phi))
    }

    public func setEdges(_ edges: [Edge]) { self.edges = edges }

    public func setCommunities(_ communities: [Int]) {
        guard communities.count == positions.count else { return }
        self.communities = communities
        communityCount = (communities.max() ?? -1) + 1
    }
    public func setPositions(_ pos: [SIMD3<Float>]) {
        precondition(pos.count == positions.count)
        positions = pos
    }
    public func reheat(_ a: Float) {
        alpha = max(alpha, a)
    }

    private func buildOctree(_ idx: [Int]) -> Int {
        pool.removeAll(keepingCapacity: true)
        var lo = SIMD3<Float>(repeating: 1e9), hi = SIMD3<Float>(repeating: -1e9)
        for i in idx {
            lo = simd_min(lo, positions[i])
            hi = simd_max(hi, positions[i])
        }
        var s = max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)
        if s == 0 { s = 1 }
        pool.append(Oct(x: lo.x, y: lo.y, z: lo.z, s: s))
        func place(_ q: Int, _ i: Int) -> Int {
            let hs = pool[q].s / 2
            let p = positions[i]
            let ix: Int32 = p.x >= pool[q].x + hs ? 1 : 0
            let iy: Int32 = p.y >= pool[q].y + hs ? 1 : 0
            let iz: Int32 = p.z >= pool[q].z + hs ? 1 : 0
            let k = Int(pool[q].kids + iz * 4 + iy * 2 + ix)
            if pool[k].s == 0 {
                pool[k] = Oct(x: pool[q].x + Float(ix) * hs,
                              y: pool[q].y + Float(iy) * hs,
                              z: pool[q].z + Float(iz) * hs, s: hs)
            }
            return k
        }
        for i in idx {
            var q = 0
            while true {
                if pool[q].pt == -1 && pool[q].kids == -1 { pool[q].pt = Int32(i); break }
                if pool[q].kids == -1 {
                    pool[q].kids = Int32(pool.count)
                    for _ in 0..<8 { pool.append(Oct(x: 0, y: 0, z: 0, s: 0)) }
                    let old = pool[q].pt
                    pool[q].pt = -1
                    let dest = place(q, Int(old))
                    pool[dest].pt = old
                }
                q = place(q, i)
                if pool[q].s < 1e-3 { pool[q].pt = Int32(i); break }
            }
        }
        aggregate(0)
        return 0
    }

    private func aggregate(_ q: Int) {
        if pool[q].pt != -1 {
            let i = Int(pool[q].pt)
            pool[q].mass = radii[i]
            pool[q].cx = positions[i].x
            pool[q].cy = positions[i].y
            pool[q].cz = positions[i].z
            return
        }
        var m: Float = 0, cx: Float = 0, cy: Float = 0, cz: Float = 0
        if pool[q].kids >= 0 {
            for k in Int(pool[q].kids)..<(Int(pool[q].kids) + 8) {
                if pool[k].s == 0 && pool[k].pt == -1 && pool[k].kids == -1 { continue }
                aggregate(k)
                m += pool[k].mass
                cx += pool[k].cx * pool[k].mass
                cy += pool[k].cy * pool[k].mass
                cz += pool[k].cz * pool[k].mass
            }
        }
        pool[q].mass = m == 0 ? 1e-9 : m
        pool[q].cx = cx / pool[q].mass
        pool[q].cy = cy / pool[q].mass
        pool[q].cz = cz / pool[q].mass
    }

    /// One simulation step over the currently visible node indices.
    public func tick(visible: [Bool]) {
        var idx: [Int] = []
        idx.reserveCapacity(positions.count)
        for i in 0..<positions.count where visible[i] { idx.append(i) }
        if idx.isEmpty { return }
        let a = alpha
        let theta2: Float = idx.count > 3000 ? 1.69 : 0.9
        let repel: Float = communityCount > 0 ? -430 : -320
        _ = buildOctree(idx)
        var stack = [Int]()
        stack.reserveCapacity(128)
        for i in idx {
            var f = SIMD3<Float>.zero
            let pi = positions[i]
            stack.removeAll(keepingCapacity: true)
            stack.append(0)
            while let q = stack.popLast() {
                let node = pool[q]
                if node.mass == 0 || node.pt == Int32(i) { continue }
                let d3 = SIMD3(node.cx, node.cy, node.cz) - pi
                let d2 = simd_length_squared(d3) + 60
                if node.pt != -1 || (node.s * node.s) / d2 < theta2 {
                    let force = repel * node.mass / d2
                    f += d3 / d2.squareRoot() * force
                } else if node.kids >= 0 {
                    for k in Int(node.kids)..<(Int(node.kids) + 8) {
                        if pool[k].s != 0 || pool[k].pt != -1 || pool[k].kids != -1 {
                            stack.append(k)
                        }
                    }
                }
            }
            // with communities the centering gravity relaxes so repulsion can
            // push the groups apart; cohesion comes from the centroid pull below
            let gravity: Float = communityCount > 0 ? 0.005 : 0.015
            velocities[i] += (f - pi * gravity) * a
        }
        for e in edges {
            if !visible[e.a] || !visible[e.b] { continue }
            let d3 = positions[e.b] - positions[e.a]
            var d = simd_length(d3)
            if d == 0 { d = 1 }
            let rest = 55 + radii[e.a] + radii[e.b]
            var force = (d - rest) * 0.045 * min(1, Float(e.w) * 3) * a
            // springs that cross communities are damped so they don't drag the
            // constellations back into one central tangle
            if communityCount > 0,
               communities[e.a] < 0 || communities[e.a] != communities[e.b] {
                force *= 0.22
            }
            let u = d3 / d * force
            velocities[e.a] += u
            velocities[e.b] -= u
        }
        if communityCount > 0 {
            // weak intra-community attraction toward the live centroid
            var centroid = [SIMD3<Float>](repeating: .zero, count: communityCount)
            var members = [Float](repeating: 0, count: communityCount)
            for i in idx where communities[i] >= 0 {
                centroid[communities[i]] += positions[i]
                members[communities[i]] += 1
            }
            for c in 0..<communityCount where members[c] > 0 {
                centroid[c] /= members[c]
            }
            for i in idx {
                let c = communities[i]
                guard c >= 0, members[c] > 1 else { continue }
                velocities[i] += (centroid[c] - positions[i]) * 0.09 * a
            }
        }
        let cap: Float = 18
        for i in idx {
            velocities[i] *= 0.82
            positions[i] += velocities[i].clamped(lowerBound: SIMD3(repeating: -cap),
                                                  upperBound: SIMD3(repeating: cap))
        }
        alpha *= 0.986
        if alpha < 0.012 { alpha = 0 }
    }
}

// MARK: - Demo universe (procedural, seeded)

/// Robust fence for the time axis: quartiles ± 3·IQR (floored at 30 days so
/// a burst of same-week chats doesn't make the fence degenerate). A single
/// wild timestamp — one 1970 relic — must never stretch the axis; callers
/// clamp or exclude the returned outliers and SAY so in the UI.
public func robustTimeOutliers(_ times: [Double]) -> (lo: Double, hi: Double, outliers: Set<Int>) {
    // anything below the hard invariant (epoch-zero relics included) is an
    // outlier outright — it must be clamped, never fed to the axis raw
    var outliers = Set(times.indices.filter { times[$0] < minimumPlausibleTimestamp })
    let valid = times.enumerated().filter { !outliers.contains($0.offset) }
    guard valid.count >= 8 else {
        let kept = valid.map(\.element)
        return (kept.min() ?? 0, kept.max() ?? 0, outliers)
    }
    let sorted = valid.map(\.element).sorted()
    let q1 = sorted[sorted.count / 4]
    let q3 = sorted[(sorted.count * 3) / 4]
    let fence = max((q3 - q1) * 3, 30 * 86_400_000)
    let lo = q1 - fence
    let hi = q3 + fence
    for (i, t) in valid where t < lo || t > hi {
        outliers.insert(i)
    }
    let kept = valid.filter { !outliers.contains($0.offset) }.map(\.element)
    return (kept.min() ?? lo, kept.max() ?? hi, outliers)
}

public func demoConvs(now: Double = Date().timeIntervalSince1970 * 1000) -> [Conversation] {
    var rng = JSRandom(seed: 42)
    func rnd() -> Double { rng.next() }
    func pick<T>(_ a: [T]) -> T { a[min(a.count - 1, Int(rnd() * Double(a.count)))] }
    let topics: [(String, String, [String])] = [
        ("python data pipeline", "debugging a pandas dataframe merge that drops rows", ["pandas", "dataframe", "merge", "index", "groupby", "csv", "numpy", "pipeline", "memory", "dtype"]),
        ("react frontend", "refactoring react components and taming useEffect", ["react", "component", "useeffect", "state", "props", "render", "hook", "typescript", "tailwind", "bundle"]),
        ("career and resume", "rewriting my resume and prepping interviews", ["resume", "interview", "recruiter", "salary", "offer", "linkedin", "portfolio", "negotiate", "role", "experience"]),
        ("sourdough baking", "why is my sourdough dense and gummy", ["sourdough", "starter", "hydration", "gluten", "proof", "crumb", "levain", "flour", "bake", "oven"]),
        ("homelab networking", "setting up vlans and a reverse proxy at home", ["vlan", "router", "proxmox", "docker", "subnet", "firewall", "nginx", "dns", "tailscale", "server"]),
        ("novel writing", "outlining a scifi novel and fixing chapter pacing", ["novel", "chapter", "protagonist", "plot", "scene", "dialogue", "pacing", "draft", "worldbuilding", "editor"]),
        ("personal finance", "index funds versus paying the mortgage early", ["mortgage", "index", "funds", "interest", "budget", "savings", "invest", "retirement", "rate", "tax"]),
        ("llm tinkering", "running local models and building rag search", ["ollama", "embedding", "rag", "prompt", "tokens", "quantized", "vector", "inference", "context", "finetune"])
    ]
    let provs = ["chatgpt", "chatgpt", "chatgpt", "claude", "claude", "gemini", "local"]
    let models: [String: [String]] = [
        "chatgpt": ["gpt-4o", "gpt-5", "o3"],
        "claude": ["claude-sonnet-4", "claude-opus-4"],
        "gemini": ["gemini-2.5-pro"],
        "local": ["llama-3.3-70b", "mistral-small"]
    ]
    var out: [Conversation] = []
    for i in 0..<150 {
        let t = topics[Int(rnd() * rnd() * Double(topics.count))]
        let prov = pick(provs)
        let created = now - (rnd() * rnd() * 540).rounded(.down) * 86400000 - (rnd() * 86400000).rounded(.down)
        let nmsg = 2 + Int(rnd() * 9)
        var msgs: [Message] = []
        for m in 0..<nmsg {
            var words: [String] = []
            // The reference's `for (w = 0; w < 24+Math.floor(rnd()*70); w++)`
            // re-evaluates the bound each iteration, consuming one rnd() per pass.
            var w = 0
            while w < 24 + Int(rnd() * 70) {
                words.append(pick(t.2))
                w += 1
            }
            msgs.append(Message(
                role: m % 2 == 1 ? .assistant : .user,
                text: (m == 0 ? t.1 + ". " : "") + "Working through \(t.0): \(words.joined(separator: " ")).",
                ts: created + Double(m) * 60000
            ))
        }
        out.append(finishConv(Conversation(
            id: "demo:\(i)",
            provider: prov,
            model: pick(models[prov]!),
            title: t.1.prefix(1).uppercased() + String(t.1.dropFirst()),
            created: created,
            updated: created + Double(nmsg) * 60000,
            messages: msgs
        )))
    }
    return out
}

extension Conversation {
    init(id: String, provider: String, model: String, title: String,
         created: Double, updated: Double, messages: [Message]) {
        self.init(id: id, provider: provider, title: title, model: model,
                  created: created, updated: updated, messages: messages)
    }
}
