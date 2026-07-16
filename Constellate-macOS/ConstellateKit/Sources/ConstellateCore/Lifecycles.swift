import Foundation

// Topic lifecycles: when each community appeared, burst, peaked, and went
// quiet — plus semantic drift, the measurable version of "my thinking about
// this changed". Burst detection is Kleinberg's two-state automaton over
// inter-arrival gaps (Kleinberg 2002): a topic is "bursting" while an
// optimal-cost state sequence prefers the elevated rate, which is a real
// statistical statement about rate vs. baseline rather than a naive count.

public enum TopicStatus: String, Sendable {
    case alive, dormant, dead
}

public struct TopicLifecycle: Sendable {
    public let cluster: Int
    public let firstTs: Double
    public let lastTs: Double
    public let peakTs: Double            // densest activity bin's center
    /// Strongest burst window and its log-likelihood advantage over the
    /// baseline rate (0 = no burst found).
    public let burstStart: Double
    public let burstEnd: Double
    public let burstIntensity: Double
    public let status: TopicStatus
    /// 1 − cosine(early centroid, late centroid); 0 when undefined.
    public let drift: Double
    public let termsEntered: [String]
    public let termsLeft: [String]
    /// 24 activity bins over [firstTs, lastTs], normalized to max 1.
    public let sparkline: [Double]
}

/// Kleinberg two-state burst detection over sorted event times. State 1 emits
/// gaps at `s`× the baseline rate; entering it costs γ·ln(n). Returns the
/// maximal state-1 runs of the optimal (Viterbi) sequence with the
/// log-likelihood advantage each run carries.
public func kleinbergBursts(times: [Double], s: Double = 3.0, gamma: Double = 1.0)
    -> [(start: Double, end: Double, intensity: Double)] {
    let t = times.sorted()
    guard t.count >= 4, let first = t.first, let last = t.last, last > first else { return [] }
    let gaps = zip(t.dropFirst(), t).map { max(1.0, $0 - $1) }   // ms, floor to avoid ln(0)
    let n = Double(gaps.count)
    let lambda0 = n / (last - first)
    let lambda1 = lambda0 * s
    let enterCost = gamma * log(n)
    func emit(_ lambda: Double, _ x: Double) -> Double { lambda * x - log(lambda) }

    // Viterbi over 2 states
    var cost0 = 0.0, cost1 = enterCost
    var back0 = [Int](), back1 = [Int]()   // predecessor state per step
    for g in gaps {
        let e0 = emit(lambda0, g), e1 = emit(lambda1, g)
        let new0 = min(cost0, cost1) + e0
        back0.append(cost0 <= cost1 ? 0 : 1)
        let new1 = min(cost0 + enterCost, cost1) + e1
        back1.append(cost0 + enterCost <= cost1 ? 0 : 1)
        cost0 = new0
        cost1 = new1
    }
    var states = [Int](repeating: 0, count: gaps.count)
    var s_ = cost0 <= cost1 ? 0 : 1
    for i in stride(from: gaps.count - 1, through: 0, by: -1) {
        states[i] = s_
        s_ = s_ == 0 ? back0[i] : back1[i]
    }
    // maximal runs of state 1 → burst windows; intensity = Σ (cost0 − cost1)
    var out: [(start: Double, end: Double, intensity: Double)] = []
    var i = 0
    while i < states.count {
        guard states[i] == 1 else { i += 1; continue }
        var j = i
        var advantage = 0.0
        while j < states.count && states[j] == 1 {
            advantage += emit(lambda0, gaps[j]) - emit(lambda1, gaps[j])
            j += 1
        }
        out.append((start: t[i], end: t[j], intensity: advantage))
        i = j
    }
    return out.sorted { $0.intensity > $1.intensity }
}

/// Lifecycle for every community with ≥ 3 dated members. `now` should be the
/// archive's latest timestamp (archive-relative, not wall clock, so an old
/// archive isn't uniformly "dead"). Alive = activity within 45 days of now;
/// dormant within 180; dead beyond.
public func topicLifecycles(clusters: [Cluster], convs: [Conversation],
                            vectors: [[Float]?], vecs: [TermVector],
                            now: Double) -> [TopicLifecycle] {
    let day = 86_400_000.0
    var out: [TopicLifecycle] = []
    for (ci, cluster) in clusters.enumerated() {
        let dated = cluster.members
            .filter { $0 < convs.count && convs[$0].created > 0 }
            .sorted { convs[$0].created != convs[$1].created
                      ? convs[$0].created < convs[$1].created : $0 < $1 }
        guard dated.count >= 3 else { continue }
        let times = dated.map { convs[$0].created }
        let first = times.first!, last = times.last!

        // sparkline + peak
        let bins = 24
        var counts = [Double](repeating: 0, count: bins)
        let span = max(1.0, last - first)
        for t in times {
            counts[min(bins - 1, Int((t - first) / span * Double(bins)))] += 1
        }
        let maxCount = counts.max() ?? 1
        let peakBin = counts.firstIndex(of: maxCount) ?? 0
        let peakTs = first + (Double(peakBin) + 0.5) / Double(bins) * span
        let spark = counts.map { $0 / max(1, maxCount) }

        let bursts = kleinbergBursts(times: times)
        let burst = bursts.first

        let age = now - last
        let status: TopicStatus = age <= 45 * day ? .alive : age <= 180 * day ? .dormant : .dead

        // drift: earliest third vs latest third (each ≥ 2 members)
        var drift = 0.0
        var entered: [String] = [], left: [String] = []
        let third = max(2, dated.count / 3)
        if dated.count >= 4 {
            let early = Array(dated.prefix(third))
            let late = Array(dated.suffix(third))
            if let ce = meanVector(early, vectors), let cl = meanVector(late, vectors) {
                drift = max(0, 1 - embeddingCosine(ce, cl))
            }
            let earlyTop = Set(topTerms(early, vecs, 10))
            let lateTopList = topTerms(late, vecs, 10)
            let lateTop = Set(lateTopList)
            entered = lateTopList.filter { !earlyTop.contains($0) }.prefix(4).map { $0 }
            left = topTerms(early, vecs, 10).filter { !lateTop.contains($0) }.prefix(4).map { $0 }
        }

        out.append(TopicLifecycle(cluster: ci, firstTs: first, lastTs: last, peakTs: peakTs,
                                  burstStart: burst?.start ?? 0, burstEnd: burst?.end ?? 0,
                                  burstIntensity: burst?.intensity ?? 0,
                                  status: status, drift: drift,
                                  termsEntered: entered, termsLeft: left,
                                  sparkline: spark))
    }
    return out
}

private func meanVector(_ members: [Int], _ vectors: [[Float]?]) -> [Float]? {
    var acc: [Double]? = nil
    var n = 0
    for m in members {
        guard m < vectors.count, let v = vectors[m] else { continue }
        if acc == nil { acc = [Double](repeating: 0, count: v.count) }
        for i in 0..<v.count { acc![i] += Double(v[i]) }
        n += 1
    }
    guard var a = acc, n >= 2 else { return nil }
    var norm = 0.0
    for i in 0..<a.count { a[i] /= Double(n); norm += a[i] * a[i] }
    norm = norm.squareRoot()
    guard norm > 0 else { return nil }
    return a.map { Float($0 / norm) }
}

private func topTerms(_ members: [Int], _ vecs: [TermVector], _ k: Int) -> [String] {
    var sum: [String: Double] = [:]
    for m in members where m < vecs.count {
        let v = vecs[m]
        for t in 0..<v.count { sum[v.terms[t], default: 0] += v.values[t] }
    }
    return sum.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        .prefix(k).map(\.key)
}
