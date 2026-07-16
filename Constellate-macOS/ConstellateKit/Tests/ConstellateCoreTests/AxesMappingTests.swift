import Testing
import Foundation
@testable import ConstellateCore

// Configurable axes (native extension): the standard mapping must stay
// bit-identical to the web-ported computeAxesLayout; remapped fields reuse the
// same robust scaling and produce ordered, labeled axes.
@Suite("Axes mapping") struct AxesMappingTests {

    private func fixtures() throws -> ([Conversation], PCAResult) {
        let data = try Data(contentsOf: Fixtures.coworkURL)
        let json = try JSONSerialization.jsonObject(with: data)
        let convs = parseUniversal(json)
        let link = buildLinks(convs, k: 4, threshold: 0.18)
        return (convs, pcaProject(link.vecs))
    }

    @Test func standardMappingIsBitIdenticalToWebPort() throws {
        let (convs, pca) = try fixtures()
        let reference = computeAxesLayout(convs: convs, pca: pca)!
        let mapped = computeAxesLayoutMapped(convs: convs, pca: pca, mapping: .standard)!
        #expect(mapped.layout.targets == reference.targets)
        #expect(mapped.layout.yearTicks.map(\.x) == reference.yearTicks.map(\.x))
        #expect(mapped.x.negLabel == "← earliest")
        #expect(mapped.y.posLabel == pca.ax1.pos.joined(separator: " · "))
        #expect(mapped.z.negLabel == pca.ax2.neg.joined(separator: " · "))
    }

    @Test func wordCountAxisIsLogOrdered() throws {
        let (convs, pca) = try fixtures()
        let mapping = AxesMapping(x: .words, y: .topic1, z: .topic2)
        let mapped = computeAxesLayoutMapped(convs: convs, pca: pca, mapping: mapping)!
        let words = convs.map(\.words)
        // ordering by word count must be preserved on X
        for i in 0..<convs.count {
            for j in 0..<convs.count where words[i] < words[j] {
                #expect(mapped.layout.targets[i].x <= mapped.layout.targets[j].x)
            }
        }
        #expect(mapped.x.negLabel == "fewer words")
        #expect(mapped.layout.yearTicks.isEmpty)  // X no longer time
        // robust clamp: within ±720*1.15
        #expect(mapped.layout.targets.allSatisfy { abs($0.x) <= 720 * 1.15 + 0.001 })
    }

    @Test func providerLanesAreDistinctAndLabeled() throws {
        let (convs, pca) = try fixtures()
        // the synthetic cowork fixture spans three providers (chatgpt, claude,
        // gemini); the provider mapping lays each out in its own lane
        let providers = Set(convs.map(\.provider)).sorted()
        #expect(providers == ["chatgpt", "claude", "gemini"])
        let mapping = AxesMapping(x: .time, y: .provider, z: .topic2)
        let mapped = computeAxesLayoutMapped(convs: convs, pca: pca, mapping: mapping)!
        let lanes = Set(mapped.layout.targets.map(\.y))
        #expect(lanes.count == providers.count)
        #expect(mapped.y.ticks.map(\.label).sorted() == providers)
        // lanes sorted by provider name and evenly spaced across ±420
        let byName = Dictionary(uniqueKeysWithValues: mapped.y.ticks.map { ($0.label, $0.t) })
        for i in 1..<providers.count {
            #expect(byName[providers[i - 1]]! < byName[providers[i]]!)
        }
        #expect(abs(byName[providers.first!]! + 420) < 0.001)
        #expect(abs(byName[providers.last!]! - 420) < 0.001)
    }

    @Test func messageCountOnZIsOrdered() throws {
        let (convs, pca) = try fixtures()
        let mapping = AxesMapping(x: .time, y: .topic1, z: .messages)
        let mapped = computeAxesLayoutMapped(convs: convs, pca: pca, mapping: mapping)!
        let counts = convs.map { $0.messages.count }
        for i in 0..<convs.count {
            for j in 0..<convs.count where counts[i] < counts[j] {
                #expect(mapped.layout.targets[i].z <= mapped.layout.targets[j].z)
            }
        }
        #expect(mapped.z.posLabel == "more messages")
    }
}
