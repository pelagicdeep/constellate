import Foundation
import Testing
@testable import ConstellateCore

// Fixtures are shared byte-for-byte with tooling that runs them through the web
// reference implementation (the PURE section of index.html under Node);
// reference.json holds that ground truth, so these tests assert the Swift port
// against the actual behavior of the executable specification. All fixtures are
// synthetic — invented conversations with no real personal data.

enum Fixtures {
    static let baseURL = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    static func data(_ name: String) -> Data {
        try! Data(contentsOf: baseURL.appendingPathComponent(name))
    }

    static func text(_ name: String) -> String {
        String(decoding: data(name), as: UTF8.self)
    }

    static func json(_ name: String) -> Any {
        try! JSONSerialization.jsonObject(with: data(name))
    }

    static let reference: [String: Any] = json("reference.json") as! [String: Any]

    /// Synthetic cowork-format (universal snapshot) dataset that stands in for a
    /// real Claude Cowork export. A dozen invented conversations across three
    /// providers, with three topic clusters whose shared vocabulary makes TF-IDF
    /// linking connect same-topic chats. reference.json is regenerated from this
    /// exact file by the web PURE engine, so ground truth and input stay paired.
    static var coworkURL: URL {
        baseURL.appendingPathComponent("cowork-synthetic.json")
    }
}

func refDict(_ key: String) -> [String: Any] {
    Fixtures.reference[key] as! [String: Any]
}
func refArray(_ key: String) -> [Any] {
    Fixtures.reference[key] as! [Any]
}

func doubleValue(_ any: Any?) -> Double {
    (any as? NSNumber)?.doubleValue ?? .nan
}
func intValue(_ any: Any?) -> Int {
    (any as? NSNumber)?.intValue ?? Int.min
}
func stringArray(_ any: Any?) -> [String] {
    (any as? [Any])?.compactMap { $0 as? String } ?? []
}
