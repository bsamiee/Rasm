using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string NumericsCategory = "Numerics";

    public static readonly DiagnosticDescriptor IntegralParity = Create(
        "TNET0601", NumericsCategory,
        "Use a zero comparison for a compound parity pattern",
        "`{0}` distinguishes zero from both signed odd remainders, write `{1}`",
        "A zero comparison is equivalent when a compound remainder pattern handles both signed odd remainders identically.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ClockProjection = Create(
        "TNET0602", NumericsCategory,
        "NodaTime clock built over `TimeProvider` for one read, read the provider",
        Replacement,
        "GetCurrentInstant reads a TimeProvider directly, including paths through a UTC DateTime. The provider also exposes the local zone for a direct zone conversion.",
        [Fixable]);

    public static readonly DiagnosticDescriptor TensorPredicate = Create(
        "TNET0603", NumericsCategory,
        "Numeric predicate restated over a contiguous buffer",
        "Call `TensorPrimitives.{0}` over the numeric span{1}",
        "Use the TensorPrimitives counterpart of a generic math predicate on contiguous storage. " +
            "Preserve the original result for empty input.");

    public static readonly DiagnosticDescriptor WidenedProduct = Create(
        "TNET0604", NumericsCategory,
        "Integer result widened after it overflowed, widen an operand",
        "`{0}` is computed in `{1}` and widened to `{2}` afterwards, so it overflows or wraps first, widen an operand",
        "A conversion after multiplication or a shift cannot recover lost bits. Constant factors and shift counts decide whether a result fits, perform the operation at the required width.",
        [Fixable]);

    public static readonly DiagnosticDescriptor FoldedSum = Create(
        "TNET0605", NumericsCategory,
        "Fold restates a sum, call `Sum`",
        "`{0}` restates a sum, write `{1}.Sum({2} => {3})`",
        "Seeded `Fold` and `Aggregate` restate `Sum` when its overload preserves the result type, zero seed, and accumulation. " +
            "Checked integers, doubles, and decimals qualify when the selector keeps its original arithmetic.",
        [Fixable]);

    public static readonly DiagnosticDescriptor DegreesToRadians = Create(
        "TNET0606", NumericsCategory,
        "Degrees converted to radians by a written factor, call `DegreesToRadians`",
        Replacement,
        "Use the angle conversion on the numeric type that owns the calculation, including Half, float and double.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RadiansToDegrees = Create(
        "TNET0607", NumericsCategory,
        "Radians converted to degrees by a written factor, call `RadiansToDegrees`",
        Replacement,
        "Use the numeric type's degree conversion to avoid restating the conversion factor for Half, float or double.",
        [Fixable]);

    public static readonly DiagnosticDescriptor SaturatingConversion = Create(
        "TNET0608", NumericsCategory,
        "Clamp to a type's bounds before a cast, call `CreateSaturating`",
        Replacement,
        "CreateSaturating expresses the destination range directly when the source can represent both limits and the cast follows a clamp to those limits.",
        [Fixable]);

    public static readonly DiagnosticDescriptor CheckedRangeFold = Create(
        "TNET0609", NumericsCategory,
        "Folded range test throws in a checked context, test both bounds",
        "`{0}` throws `OverflowException` when `{1}` is below the range, test both bounds or fold them inside `unchecked`",
        "An unsigned conversion or subtraction wraps a value below the range into a large one in an unchecked context alone. " +
            "A checked context throws before the comparison runs.");

    public static readonly DiagnosticDescriptor LateRangeTest = Create(
        "TNET0610", NumericsCategory,
        "Integer conversion throws before the range test that follows it, test the source value first",
        "`{0}` throws for a `{2}` outside the integer range before `{1}` tests it, test `{2}` before converting it",
        "A checked conversion from floating point and every conversion from `decimal` throw for a value the integer type cannot hold, NaN included. " +
            "A range test on the result never sees that value.");

    public static readonly DiagnosticDescriptor EnumRange = Create(
        "TNET0611", NumericsCategory,
        "Enum converted to an integer type narrower than its values, read its underlying type",
        "`{0}` throws for a `{1}` holding `{2}`, choose the conversion from the enum's underlying type",
        "`Convert` reads an enum through its underlying type, which can be `ulong`, and throws for a value its target cannot hold. " +
            "An enum declared in view is judged by its members.");

    public static readonly DiagnosticDescriptor EpsilonDivisor = Create(
        "TNET0612", NumericsCategory,
        "Divisor kept above zero by a value so small that the quotient is infinite, handle zero as its own case",
        "Dividing `{1}` by `{0}` gives infinity when the divisor is at its limit, handle a divisor near zero as its own case",
        "`Epsilon` is the smallest positive value of its type, and dividing an ordinary constant by it overflows to infinity.");
}
