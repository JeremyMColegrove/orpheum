/// Conversions that can't trap. Media files and servers supply timestamps, time bases and
/// positions; `Int64(someDouble)` traps on NaN, infinity or anything out of range, and `a * b`
/// traps on overflow. A crafted or broken file must never crash the app, so those go through here.
public enum SafeMath {
    /// `value` rounded by `rule`, or nil when it is NaN, infinite or outside Int64.
    public static func int64(_ value: Double, rounding rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Int64? {
        let rounded = value.rounded(rule)
        // 2^63 is exactly representable as a Double; Int64.max is not, so compare with it exclusively.
        guard rounded.isFinite, rounded >= -9_223_372_036_854_775_808.0, rounded < 9_223_372_036_854_775_808.0 else { return nil }
        return Int64(rounded)
    }

    /// `value` rounded by `rule`, clamped into Int64; NaN becomes 0.
    public static func clampedInt64(_ value: Double, rounding rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Int64 {
        if let exact = int64(value, rounding: rule) { return exact }
        if value.isNaN { return 0 }
        return value < 0 ? .min : .max
    }

    /// `value` rounded by `rule`, or nil when it is NaN, infinite or outside Int.
    public static func int(_ value: Double, rounding rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Int? {
        int64(value, rounding: rule).flatMap { Int(exactly: $0) }
    }

    /// `value` rounded by `rule`, clamped into Int; NaN becomes 0.
    public static func clampedInt(_ value: Double, rounding rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Int {
        Int(clamping: clampedInt64(value, rounding: rule))
    }

    /// `a * b`, or nil on overflow.
    public static func multiplied(_ a: Int64, _ b: Int64) -> Int64? {
        let (result, overflow) = a.multipliedReportingOverflow(by: b)
        return overflow ? nil : result
    }
}
