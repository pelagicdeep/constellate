import Foundation

// Port of the semantic linker: TF-IDF cosine over an inverted index of top
// terms, connected-component clusters, and 2-component PCA by power iteration.
// JS Maps iterate in insertion order and JS sort is stable; both properties
// leak into which terms become "top terms" and how floats accumulate, so
// TermVector preserves insertion order and every sort here is explicitly stable.

/// A term→weight map that iterates in insertion order, like a JS Map.
public struct TermVector {
    public private(set) var terms: [String] = []
    public private(set) var values: [Double] = []
    private var index: [String: Int] = [:]

    public init() {}

    public var count: Int { terms.count }

    public func value(of term: String) -> Double? {
        index[term].map { values[$0] }
    }

    public mutating func set(_ term: String, _ value: Double) {
        if let i = index[term] {
            values[i] = value
        } else {
            index[term] = terms.count
            terms.append(term)
            values.append(value)
        }
    }

    public mutating func add(_ term: String, _ delta: Double) {
        if let i = index[term] {
            values[i] += delta
        } else {
            index[term] = terms.count
            terms.append(term)
            values.append(delta)
        }
    }

    /// Entries sorted by weight descending, ties keeping insertion order (JS stable sort).
    public func sortedEntries() -> [(term: String, value: Double)] {
        let order = stableSortedIndices(count: terms.count) { values[$0] > values[$1] }
        return order.map { (terms[$0], values[$0]) }
    }
}

/// Indices 0..<count sorted by `less`, stable.
func stableSortedIndices(count: Int, by less: (Int, Int) -> Bool) -> [Int] {
    Array(0..<count).sorted { a, b in
        if less(a, b) { return true }
        if less(b, a) { return false }
        return a < b
    }
}

/// Disparity filter (Serrano-Boguñá-Vespignani backbone) — 1:1 port of the
/// reference. Keep an edge when its weight is a significantly larger share of
/// either endpoint's strength than the uniform-split null model would give:
/// alpha_ij = (1 - w_ij/s_i)^(k_i - 1) < alpha at either endpoint (union
/// rule); degree-1 nodes keep their only link. This replaces "similarity above
/// an arbitrary number" with "similarity stronger than chance for this node".
public func disparityFilter(_ edges: [Edge], convCount N: Int, alpha: Double) -> [Edge] {
    var deg = [Int](repeating: 0, count: N)
    var str = [Double](repeating: 0, count: N)
    for e in edges {
        deg[e.a] += 1
        deg[e.b] += 1
        str[e.a] += e.w
        str[e.b] += e.w
    }
    func significant(_ i: Int, _ w: Double) -> Bool {
        if deg[i] <= 1 { return true }
        let p = str[i] > 0 ? w / str[i] : 0
        return pow(1 - p, Double(deg[i] - 1)) < alpha
    }
    return edges.filter { significant($0.a, $0.w) || significant($0.b, $0.w) }
}

/// The terms two conversations share, ranked by their contribution to the
/// cosine similarity (product of the normalized weights). This is what makes
/// a link explainable in the UI: a strong link shares several meaningful
/// terms, a coincidence link shares one generic word.
public func sharedTopTerms(_ v: TermVector, _ w: TermVector, _ n: Int) -> [String] {
    let (a, b) = v.count <= w.count ? (v, w) : (w, v)
    var scored: [(term: String, contribution: Double)] = []
    for i in 0..<a.count {
        if let y = b.value(of: a.terms[i]) {
            scored.append((a.terms[i], a.values[i] * y))
        }
    }
    let order = stableSortedIndices(count: scored.count) { scored[$0].contribution > scored[$1].contribution }
    return order.prefix(n).map { scored[$0].term }
}

/// dot product iterating the smaller vector, like the reference.
public func dot(_ v: TermVector, _ w: TermVector) -> Double {
    let (a, b) = v.count <= w.count ? (v, w) : (w, v)
    var s = 0.0
    for i in 0..<a.count {
        if let y = b.value(of: a.terms[i]) {
            s += a.values[i] * y
        }
    }
    return s
}

// MARK: - Tokenizer

public let stopWords: Set<String> = Set((
    "a about above after again against all am an and any are aren as at be because been before being below between both but by cant cannot could couldnt did didnt do does doesnt doing dont down during each few for from further had hadnt has hasnt have havent having he hed hell hes her here heres hers herself him himself his how hows i id ill im ive if in into is isnt it its itself lets me more most mustnt my myself no nor not of off on once only or other ought our ours ourselves out over own same shant she shed shell shes should shouldnt so some such than that thats the their theirs them themselves then there theres these they theyd theyll theyre theyve this those through to too under until up very was wasnt we wed well were werent weve what whats when whens where wheres which while who whos whom why whys with wont would wouldnt you youd youll youre youve your yours yourself yourselves "
    + "like just want need get make also one two use using used way thing things really actually something anything trying try can will please help thanks thank hi hello hey ok okay yes yeah sure right now let know think see look looking good great new time first still even much many lot bit maybe question ask asked tell told say said says going go went come back take need needs work works working give given need dont doesnt lets etc eg ie via per vs "
    // file/attachment noise — keeps upload metadata from linking unrelated chats
    + "png jpg jpeg webp gif heic pdf screenshot attachment attached upload uploaded file files"
).split(separator: " ").map(String.init))

/// Strip ``` fences ``` (non-greedy pairs) by replacing each with a space.
private func stripCodeFences(_ s: [UInt8]) -> [UInt8] {
    var out = [UInt8]()
    out.reserveCapacity(s.count)
    var i = 0
    let n = s.count
    func fenceAt(_ p: Int) -> Bool {
        p + 2 < n && s[p] == 0x60 && s[p + 1] == 0x60 && s[p + 2] == 0x60
    }
    while i < n {
        if fenceAt(i) {
            var j = i + 3
            var closed = false
            while j < n {
                if fenceAt(j) { closed = true; break }
                j += 1
            }
            if closed {
                out.append(0x20)
                i = j + 3
                continue
            }
        }
        out.append(s[i])
        i += 1
    }
    return out
}

/// Strip http(s)://<non-space> runs by replacing each with a space.
private func stripURLs(_ s: [UInt8]) -> [UInt8] {
    var out = [UInt8]()
    out.reserveCapacity(s.count)
    var i = 0
    let n = s.count
    let http = Array("http".utf8)
    while i < n {
        if s[i] == http[0], i + 6 < n,
           s[i + 1] == http[1], s[i + 2] == http[2], s[i + 3] == http[3] {
            var j = i + 4
            if j < n && s[j] == 0x73 { j += 1 }          // optional 's'
            if j + 2 < n && s[j] == 0x3A && s[j + 1] == 0x2F && s[j + 2] == 0x2F {
                j += 3
                // consume to whitespace (all bytes here are from a lowercased UTF-8
                // string; treat ASCII space/tab/newline family as \s — multi-byte
                // unicode spaces are rare inside URLs and get folded to spaces later)
                while j < n && s[j] != 0x20 && s[j] != 0x09 && s[j] != 0x0A && s[j] != 0x0D && s[j] != 0x0B && s[j] != 0x0C {
                    j += 1
                }
                out.append(0x20)
                i = j
                continue
            }
        }
        out.append(s[i])
        i += 1
    }
    return out
}

/// Port of `tokenize`: lowercase, drop code fences and URLs, keep [a-z0-9']
/// runs, strip apostrophes, keep 3–24 chars, drop stopwords and pure numbers.
public func tokenize(_ text: String) -> [String] {
    var bytes = Array(text.lowercased().utf8)
    bytes = stripCodeFences(bytes)
    bytes = stripURLs(bytes)
    var tokens: [String] = []
    var word = [UInt8]()
    var isAllDigits = true
    func flush() {
        defer { word.removeAll(keepingCapacity: true); isAllDigits = true }
        guard word.count >= 3 && word.count <= 24 else { return }
        if isAllDigits { return }
        let w = String(decoding: word, as: UTF8.self)
        if stopWords.contains(w) { return }
        tokens.append(w)
    }
    for b in bytes {
        if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
            if b < 0x61 { /* digit */ } else { isAllDigits = false }
            word.append(b)
        } else if b == 0x27 {
            continue                       // apostrophes vanish inside words
        } else {
            flush()
        }
    }
    flush()
    return tokens
}

/// Bounded sample of a conversation's text so huge chats don't dominate compute.
public func convText(_ c: Conversation) -> String {
    var parts = [c.title, c.title, c.title]
    let ms = c.messages
    let pick: [Message] = ms.count <= 8
        ? ms
        : Array(ms.prefix(4)) + [ms[ms.count / 2]] + Array(ms.suffix(3))
    var budget = 9000
    for m in pick {
        if budget <= 0 { break }
        let t = jsSlicePrefix(m.text, min(2200, budget))
        parts.append(t)
        budget -= jsLength(t)
    }
    return parts.joined(separator: " ")
}

// MARK: - Linking

public struct Edge: Equatable, Sendable {
    public let a: Int
    public let b: Int
    public let w: Double
    public init(a: Int, b: Int, w: Double) {
        self.a = a; self.b = b; self.w = w
    }
}

public struct LinkResult {
    /// Per-conversation candidate list: (peer index, cosine similarity), best 12.
    public let cands: [[(j: Int, s: Double)]]
    public let edges: [Edge]
    public let vecs: [TermVector]
}

public func buildLinks(_ convs: [Conversation], k: Int = 4, threshold: Double = 0.18) -> LinkResult {
    let N = convs.count
    var df = TermVector()
    var docs: [TermVector] = []
    docs.reserveCapacity(N)
    for c in convs {
        var tf = TermVector()
        for w in tokenize(convText(c)) { tf.add(w, 1) }
        for t in tf.terms { df.add(t, 1) }
        docs.append(tf)
    }
    let maxDf = Double(max(2, Int((Double(N) * 0.45).rounded(.down))))
    var vecs: [TermVector] = []
    var tops: [[String]] = []
    vecs.reserveCapacity(N)
    tops.reserveCapacity(N)
    for tf in docs {
        var v = TermVector()
        var norm = 0.0
        for i in 0..<tf.count {
            let w = tf.terms[i], n = tf.values[i]
            let d = df.value(of: w) ?? 0
            if N > 20 && (d > maxDf || d < 1) { continue }
            let wgt = (1 + log(n)) * log(1 + Double(N) / d)
            v.set(w, wgt)
            norm += wgt * wgt
        }
        norm = norm.squareRoot()
        if norm == 0 { norm = 1 }
        for i in 0..<v.count { v.set(v.terms[i], v.values[i] / norm) }
        vecs.append(v)
        tops.append(v.sortedEntries().prefix(16).map(\.term))
    }
    var inv: [String: [Int]] = [:]
    for (i, ts) in tops.enumerated() {
        for t in ts { inv[t, default: []].append(i) }
    }
    var cands: [[(j: Int, s: Double)]] = []
    cands.reserveCapacity(N)
    for i in 0..<N {
        // insertion-ordered candidate set, like the JS `seen` Map
        var poolOrder: [Int] = []
        var poolSet = Set<Int>()
        for t in tops[i] {
            guard let bucket = inv[t] else { continue }
            if Double(bucket.count) > Double(N) * 0.3 && N > 200 { continue }   // degenerate hub term
            for j in bucket where j != i {
                if poolSet.insert(j).inserted { poolOrder.append(j) }
            }
        }
        var pool = poolOrder
        if pool.count > 60 {
            var partial = [Int: Double](minimumCapacity: pool.count)
            for j in pool {
                var s = 0.0
                for t in tops[i] {
                    if let x = vecs[j].value(of: t), let y = vecs[i].value(of: t) {
                        s += x * y
                    }
                }
                partial[j] = s
            }
            let order = stableSortedIndices(count: pool.count) { partial[pool[$0]]! > partial[pool[$1]]! }
            pool = order.prefix(60).map { pool[$0] }
        }
        var scored: [(j: Int, s: Double)] = []
        for j in pool {
            let s = dot(vecs[i], vecs[j])
            if s > 0.03 { scored.append((j, s)) }
        }
        let order = stableSortedIndices(count: scored.count) { scored[$0].s > scored[$1].s }
        cands.append(order.prefix(12).map { scored[$0] })
    }
    return LinkResult(cands: cands, edges: edgesFrom(cands, k: k, threshold: threshold), vecs: vecs)
}

/// Re-filter candidate lists into undirected edges — port of `edgesFrom`.
public func edgesFrom(_ cands: [[(j: Int, s: Double)]], k: Int, threshold: Double) -> [Edge] {
    var pairIndex: [Int64: Int] = [:]
    var edges: [Edge] = []
    for (i, list) in cands.enumerated() {
        var taken = 0
        for (j, s) in list {
            if s < threshold || taken >= k { break }
            let a = min(i, j), b = max(i, j)
            let key = Int64(a) << 32 | Int64(b)
            if let idx = pairIndex[key] {
                if s > edges[idx].w { edges[idx] = Edge(a: a, b: b, w: s) }
            } else {
                pairIndex[key] = edges.count
                edges.append(Edge(a: a, b: b, w: s))
            }
            taken += 1
        }
    }
    return edges
}

// MARK: - Clusters

public struct Cluster {
    public let label: String
    public let members: [Int]
}

/// Louvain-style community detection over the weighted edge graph — a 1:1 port
/// of the reference's buildClusters. (Connected components collapsed 84% of a
/// real 1,129-chat import into one blob; modularity finds actual topics.)
/// Deterministic, matching the JS exactly: nodes scan in index order,
/// candidate communities in ascending id order, a move needs a gain > 1e-12,
/// ties keep the current community.
public func buildClusters(convCount: Int, edges: [Edge], vecs: [TermVector]) -> (clusters: [Cluster], byConv: [Int]) {
    let N = convCount
    var adj = [[(j: Int, w: Double)]](repeating: [], count: N)
    var deg = [Double](repeating: 0, count: N)
    var m2 = 0.0                                 // 2m — twice the total weight
    for e in edges {
        adj[e.a].append((e.b, e.w))
        adj[e.b].append((e.a, e.w))
        deg[e.a] += e.w
        deg[e.b] += e.w
        m2 += 2 * e.w
    }
    var comm = Array(0..<N)
    var tot = deg                                // total degree per community
    if m2 > 0 {
        for _ in 0..<50 {
            var moved = false
            for i in 0..<N {
                if adj[i].isEmpty { continue }
                var wTo: [Int: Double] = [:]     // community -> edge weight from i
                for (j, w) in adj[i] where j != i {
                    wTo[comm[j], default: 0] += w
                }
                let cur = comm[i]
                tot[cur] -= deg[i]
                var best = cur
                var bestGain = (wTo[cur] ?? 0) - tot[cur] * deg[i] / m2
                for c in wTo.keys.sorted() {
                    if c == cur { continue }
                    let gain = wTo[c]! - tot[c] * deg[i] / m2
                    if gain > bestGain + 1e-12 {
                        bestGain = gain
                        best = c
                    }
                }
                comm[i] = best
                tot[best] += deg[i]
                if best != cur { moved = true }
            }
            if !moved { break }
        }
    }
    var groupOrder: [Int] = []
    var groups: [Int: [Int]] = [:]
    for i in 0..<N {
        if adj[i].isEmpty { continue }
        let r = comm[i]
        if groups[r] == nil { groupOrder.append(r) }
        groups[r, default: []].append(i)
    }
    var clusters: [Cluster] = []
    for root in groupOrder {
        let members = groups[root]!
        if members.count < 2 { continue }
        var sum = TermVector()
        for i in members {
            let v = vecs[i]
            for t in 0..<v.count { sum.add(v.terms[t], v.values[t]) }
        }
        let label = sum.sortedEntries().prefix(3).map(\.term).joined(separator: " · ")
        clusters.append(Cluster(label: label, members: members))
    }
    let order = stableSortedIndices(count: clusters.count) { clusters[$0].members.count > clusters[$1].members.count }
    let sorted = order.map { clusters[$0] }
    var byConv = Array(repeating: -1, count: N)
    for (ci, c) in sorted.enumerated() {
        for i in c.members { byConv[i] = ci }
    }
    return (sorted, byConv)
}

public func topTermsGlobal(_ vecs: [TermVector], _ n: Int) -> [String] {
    var sum = TermVector()
    for v in vecs {
        for t in 0..<v.count { sum.add(v.terms[t], v.values[t]) }
    }
    return sum.sortedEntries().prefix(n).map(\.term)
}

// MARK: - PCA

public struct AxisPoles {
    public let pos: [String]
    public let neg: [String]
}

public struct PCAResult {
    public let coords: [(Double, Double)]
    public let ax1: AxisPoles
    public let ax2: AxisPoles
}

/// Top-2 principal components of the tf-idf vectors, mean-centered, via power
/// iteration — port of `pcaProject` including its deterministic sin() seeding.
public func pcaProject(_ vecs: [TermVector]) -> PCAResult {
    let N = Double(max(vecs.count, 1))
    var mean = TermVector()
    for v in vecs {
        for t in 0..<v.count { mean.add(v.terms[t], v.values[t] / N) }
    }
    func normalize(_ v: inout TermVector) {
        var s = 0.0
        for x in v.values { s += x * x }
        s = s.squareRoot()
        if s == 0 { s = 1 }
        for i in 0..<v.count { v.set(v.terms[i], v.values[i] / s) }
    }
    func component(deflating prev: TermVector?) -> TermVector {
        var v = TermVector()
        var i = 0
        for t in mean.terms {
            let old = i
            i += 1
            if old % 5 == 0 { v.set(t, sin(Double(i) * 12.9898)) }
        }
        if v.count == 0 { return TermVector() }
        normalize(&v)
        for _ in 0..<14 {
            var w = TermVector()
            let mv = dot(mean, v)
            var sumS = 0.0
            for d in vecs {
                let s = dot(d, v) - mv
                if s == 0 { continue }
                sumS += s
                for t in 0..<d.count { w.add(d.terms[t], s * d.values[t]) }
            }
            for t in 0..<mean.count {
                let cur = (w.value(of: mean.terms[t]) ?? 0) - sumS * mean.values[t]
                if cur != 0 { w.set(mean.terms[t], cur) }   // reference skips exact zeros
            }
            if let prev {
                let p = dot(w, prev)
                for t in 0..<prev.count { w.add(prev.terms[t], -p * prev.values[t]) }
            }
            normalize(&w)
            v = w
        }
        return v
    }
    let v1 = component(deflating: nil)
    let v2 = component(deflating: v1)
    let mv1 = dot(mean, v1), mv2 = dot(mean, v2)
    let coords = vecs.map { (dot($0, v1) - mv1, dot($0, v2) - mv2) }
    func poles(_ v: TermVector) -> AxisPoles {
        let arr = v.sortedEntries()
        return AxisPoles(
            pos: arr.prefix(3).map(\.term),
            neg: arr.suffix(3).map(\.term).reversed()
        )
    }
    return PCAResult(coords: coords, ax1: poles(v1), ax2: poles(v2))
}
