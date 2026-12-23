using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string LanguageExtCategory = "LanguageExt.Results";

    public static readonly DiagnosticDescriptor ResultLift = Create(
        "TNET0801", LanguageExtCategory,
        "Explicit result lift, write the value",
        "`{0}` restates implicit conversion of `{1}` to `{2}`, write `{1}`",
        "The result type already defines the required implicit conversion. Removing the explicit lift must preserve inference, the converted value and all surrounding overloads.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ErrorTypeTest = Create(
        "TNET0802", LanguageExtCategory,
        "Type or code test on `Error`, search every accumulated error",
        "`{0}` misses errors inside `ManyErrors`, call `{1}.{2}` or read each one through `{1}.FoldM(...)`",
        "ManyErrors holds accumulated failures under its own type and code, and Head returns the first of them. IsType and Is search every level, and FoldM visits each error. " +
            "A compile-time name and a proven leaf need no search. A Count of one with a matched Head selects an individual failure.");

    public static readonly DiagnosticDescriptor ValidationRoundTrip = Create(
        "TNET0803", LanguageExtCategory,
        "`Fin` round trip through `Validation`, delete both conversions",
        "`{0}` round-trips `Fin` through `Validation`, delete each `{1}()` and the closing `{2}()`",
        "Fin values can compose directly through Apply, Traverse or TraverseM. Remove the matching conversions together when the caller does not capture the expression.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RedundantNarrowing = Create(
        "TNET0804", LanguageExtCategory,
        "`As`, `+`, or `>> lower` narrowing a carrier to itself, delete it",
        "`{0}` narrows `{1}` to itself, write `{2}`",
        "A conversion to K followed by a narrowing to the original carrier adds no information. Keep the original syntax when an expression tree or caller observes it.",
        [Fixable]);

    public static readonly DiagnosticDescriptor OptionHandlerPassed = Create(
        "TNET0805", LanguageExtCategory,
        "`Match` passing one case through, call the one-handler member",
        "`{0}` passes its `{1}` value through unchanged, write `{2}`",
        "A Match that returns one case unchanged can use the one-handler overload when its argument and result match, including nested nullable annotations.",
        [Fixable]);

    public static readonly DiagnosticDescriptor OptionHandlerNullable = Create(
        "TNET0806", LanguageExtCategory,
        "Read the nullable value of an `Option` directly",
        "`{0}` is unwrapped by hand, write `{1}`",
        "An Option with a null fallback can use ToNullable for a value type or ValueUnsafe for a reference type. " +
            "Case returns object, so a pattern over it compiles for a type the Option never holds, and Match keeps the element type. " +
            "Lifting the default of a nonnullable value type preserves the value.",
        [Fixable]);

    public static readonly DiagnosticDescriptor LiftedContinuation = Create(
        "TNET0807", LanguageExtCategory,
        "Continuation lifts a value it already holds, map or let it",
        "`{1}` lifts what `{0}` already evaluates, write `{2}`",
        "Use Map or a query let for a calculation that can move without changing observable work. A continuation lifting an unchanged Fin or Either can lift that value directly.",
        [Fixable]);

    public static readonly DiagnosticDescriptor MapFlatten = Create(
        "TNET0808", LanguageExtCategory,
        "`Map` then `Flatten`, call `Bind`",
        "`{0}` writes `Bind` as `Map` then `Flatten`, call `Bind` with that function",
        "Bind combines mapping and flattening when the one-argument selector binds to a LanguageExt overload with the original return type.",
        [Fixable]);

    public static readonly DiagnosticDescriptor CatchPredicate = Create(
        "TNET0809", LanguageExtCategory,
        "`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`",
        "`Catch` ignores its predicate for an evaluated failure, write `| @catch(...)`",
        "An evaluated IO failure can skip the predicate on Catch. Compose the matching recovery with the choice operator, preserving argument order.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ErrorMessageMatch = Create(
        "TNET0810", LanguageExtCategory,
        "Failure classified by message text, classify by type or code",
        "Message text of `{0}` decides a branch, classify it through {1}",
        "Message text changes with localization and formatting. " +
            "Select a failure by type or code even when its message reaches a comparison through a transformation, interpolation or local.");

    public static readonly DiagnosticDescriptor ErrorMessageTemplate = Create(
        "TNET0811", LanguageExtCategory,
        "Error message holds an unfilled placeholder, interpolate the value",
        "Error message `{0}` holds a `{{Name}}` placeholder nothing fills, " +
            "write an interpolated string `$\"...\"`, inside `string.Create(CultureInfo.InvariantCulture, $\"...\")` where a number formats",
        "LanguageExt stores an error message verbatim. Interpolate named values in the message argument. Other constructor arguments and escaped braces can be literal.");

    public static readonly DiagnosticDescriptor FinInEffect = Create(
        "TNET0812", LanguageExtCategory,
        "Result value inside an effect, fail through the effect",
        "`{0}` holds a failure inside an effect that already carries failure, return `IO<A>` or `Eff<RT, A>`, " +
            "lifting `Fin` or `Either` through `IO.lift` and `Validation` or `Try` through `ToFin`",
        "IO and Eff already carry failure. A result inside either effect creates another failure channel. An Option can still represent a successful search with no match. " +
            "FinT<IO> Apply and Traverse run effects concurrently and join errors, and leave through .Run().As().Bind(IO.lift).");

    public static readonly DiagnosticDescriptor OptionalFailureField = Create(
        "TNET0813", LanguageExtCategory,
        "Stored flag repeats the failure outcome",
        "`{0}` and `{1}` store one outcome twice, store {2}",
        "A stored flag restates failure when every constructor derives both from the same value. An earlier snapshot of mutable state can hold independent information.");

    public static readonly DiagnosticDescriptor ThrownFailureInLift = Create(
        "TNET0814", LanguageExtCategory,
        "Fallible value unwrapped where its failure can be returned, bind it",
        "`{0}` throws a failure its function can return as `{1}`, return `{2}` or bind it through `from <x> in {2}` or `Bind`",
        "Unwrapping a fallible carrier or throwing inside its failure handler bypasses the available result channel. " +
            "Preserve the failure unless the branch already establishes success.");

    public static readonly DiagnosticDescriptor DiscardedValue = Create(
        "TNET0815", LanguageExtCategory,
        "Value computed for `>>` to drop, delete the computation",
        "`{0}` computes a value with no effect that `>>` drops for its right operand, write `{1}`",
        "A LanguageExt right shift that keeps the right value can drop a pure left lift or projection. " +
            "Preserve work that could throw, invoke user code or produce the retained value.",
        [Fixable]);

    public static readonly DiagnosticDescriptor WrappedAction = Create(
        "TNET0816", LanguageExtCategory,
        "Action wrapped by `fun` for an overload taking actions",
        Replacement,
        "IO.lift accepts an Action and yields Unit. Converting the action through fun first builds a second delegate with the same result.",
        [Fixable]);
}
