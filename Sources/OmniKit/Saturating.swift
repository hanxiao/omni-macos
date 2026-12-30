import Foundation

extension FixedWidthInteger {
    /// The whole number of a floating-point one that came from OUTSIDE: a file's header, a request, another Mac,
    /// a field somebody typed into. `Int(x)` is a trap for what is not a number and for a number past the type's
    /// range, and each place such a number reached one was a way to make Omni quit: twenty digits in a Settings
    /// field, `"top_k": 1e30` in a tool call, a PDF whose page says it is 1e23 points wide (index.md, "A number
    /// from outside"). Here what is not a number is 0 and what is past the range is the range's end; the rest is
    /// cut toward zero as `Int(x)` cuts it.
    public init<F: BinaryFloatingPoint>(saturating x: F) {
        if x.isNaN { self = 0 }
        else if x >= F(Self.max) { self = .max }
        else if x <= F(Self.min) { self = .min }
        else { self = Self(x) }
    }
}
