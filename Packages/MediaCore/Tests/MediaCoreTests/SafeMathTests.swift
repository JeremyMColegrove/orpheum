import Testing
@testable import MediaCore

/// Values a broken or crafted file (or an engine with no valid time) can produce: none may trap.
@Suite struct SafeMathTests {
    @Test func nonFiniteValuesHaveNoExactInteger() {
        for value in [Double.nan, .infinity, -.infinity, 1e19, -1e19, 9_223_372_036_854_775_808.0] {
            #expect(SafeMath.int64(value) == nil, "\(value)")
            #expect(SafeMath.int(value) == nil, "\(value)")
        }
    }

    @Test func clampingNeverTraps() {
        #expect(SafeMath.clampedInt64(.nan) == 0)
        #expect(SafeMath.clampedInt64(.infinity) == .max)
        #expect(SafeMath.clampedInt64(-.infinity) == .min)
        #expect(SafeMath.clampedInt64(1e30) == .max)
        #expect(SafeMath.clampedInt(-1e30) == .min)
    }

    @Test func ordinaryValuesRoundAsAsked() {
        #expect(SafeMath.int64(2.5) == 3)
        #expect(SafeMath.int64(2.9, rounding: .down) == 2)
        #expect(SafeMath.int64(-2.9, rounding: .towardZero) == -2)
        #expect(SafeMath.int64(-9_223_372_036_854_775_808.0) == .min)
        #expect(SafeMath.clampedInt(1234.4) == 1234)
    }

    @Test func multiplicationReportsOverflow() {
        #expect(SafeMath.multiplied(1 << 40, 1000) == Int64(1_099_511_627_776_000))
        #expect(SafeMath.multiplied(.max, 2) == nil)
        #expect(SafeMath.multiplied(.min, -1) == nil)
    }
}
