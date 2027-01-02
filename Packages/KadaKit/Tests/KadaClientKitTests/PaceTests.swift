import Testing
@testable import KadaClientKit

@Test func paceFollowsTheLastSeconds() {
    var p = Pace()
    p.mark(0, at: 100)
    #expect(p.rate == 0)
    // One instant says nothing about speed.
    p.mark(500_000, at: 100.1)
    #expect(p.rate == 0)
    for i in 1...40 { p.mark(Int64(i) * 250_000, at: 100 + Double(i) * 0.25) }
    #expect(abs(p.rate - 1_000_000) < 1000, "\(p.rate)")
    // Slower from here on; after a while the fast part no longer counts.
    for i in 1...20 { p.mark(10_000_000 + Int64(i) * 25_000, at: 110 + Double(i) * 0.25) }
    #expect(abs(p.rate - 100_000) < 1000, "\(p.rate)")
    // Nothing arrives any more.
    for i in 1...20 { p.mark(10_500_000, at: 115 + Double(i) * 0.25) }
    #expect(p.rate == 0)
}
