import Testing
@testable import ConstellateCore

// Regression guard for the inspector beachball: selecting a conversation with
// a ~100 KB single message (e.g. a session transcript imported as one markdown
// message) froze the main thread for 10s–2min inside one CoreText typesetter
// pass. The reader clamps what it renders via clampForDisplay; these tests pin
// the bound that keeps render cost finite.
@Suite("Display clamping") struct DisplayTests {

    @Test func normalTextPassesThroughUntouched() {
        let text = "Hello, a normal chat message.\nWith two lines."
        let r = clampForDisplay(text, maxLength: 30_000)
        #expect(r.text == text)
        #expect(r.dropped == 0)
    }

    @Test func totalBudgetIsHardBound() {
        let text = String(repeating: "a", count: 120_000)
        let r = clampForDisplay(text, maxLength: 30_000)
        #expect(r.text.count == 30_000)
        #expect(r.dropped == 90_000)
    }

    @Test func kilometerLongLineIsClampedPerLine() {
        let hugeLine = String(repeating: "x", count: 100_000)
        let text = "small\n" + hugeLine + "\ntail"
        let r = clampForDisplay(text, maxLength: 30_000, maxLineLength: 2_000)
        // 5 + \n + 2000 + " …" + \n + 4 characters survive
        #expect(r.text.count == 5 + 1 + 2_000 + 2 + 1 + 4)
        #expect(r.dropped == 98_000)
        #expect(r.text.contains("…"))
        #expect(r.text.hasSuffix("tail"))
    }

    @Test func newlinesResetTheLineBudget() {
        let text = Array(repeating: String(repeating: "y", count: 100), count: 50).joined(separator: "\n")
        let r = clampForDisplay(text, maxLength: 30_000, maxLineLength: 2_000)
        #expect(r.text == text)
        #expect(r.dropped == 0)
    }

    @Test func pathological100KBMessageStaysUnderRenderBudget() {
        // Shape of the real reproducer: one message, prose and giant fenced
        // code interleaved, ~130 KB total.
        var s = ""
        for i in 0..<10 {
            s += "prose paragraph \(i) with some text\n"
            s += String(repeating: "let x\(i) = 1; ", count: 1_000) + "\n"
        }
        let r = clampForDisplay(s, maxLength: 30_000, maxLineLength: 2_000)
        #expect(r.text.count <= 30_000 + 2 * 10)  // budget + one " …" per clamped line
        // dropped counts source characters; the ten " …" marks are additions
        #expect(r.dropped == s.count - (r.text.count - 2 * 10))
    }
}
