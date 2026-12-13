using Rasm.Analyzers.Code;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OptionToNullableTests : CSharpAnalyzerVerifier<OptionHandlerAnalyzer> {

    // --- [RASM1008]

    [Fact]
    public Task ReportsMatchPassingOneCaseThroughAcrossResultTypesAndIdentityForms() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class PassedThrough {
            internal static string OptionLambda(Option<string> value) => {|#0:value.Match(Some: static held => held, None: static () => "fallback")|};
            internal static string OptionIdentity(Option<string> value) => {|#1:value.Match(Some: identity, None: static () => "fallback")|};
            internal static string OptionValue(Option<string> value) => {|#2:value.Match(Some: static held => held, None: "fallback")|};
            internal static int FinSucc(Fin<int> value) => {|#3:value.Match(Succ: static held => held, Fail: static _ => 0)|};
            internal static int EitherRight(Either<string, int> value) => {|#4:value.Match(Right: static held => held, Left: static _ => 0)|};
            internal static string EitherLeft(Either<string, int> value) => {|#5:value.Match(Right: static _ => "ok", Left: static left => left)|};
            internal static int Validated(Validation<string, int> value) => {|#6:value.Match(Succ: static held => held, Fail: static _ => 0)|};
            internal static int Tried(Try<int> value) => {|#7:value.Match(Succ: static held => held, Fail: static _ => 0)|};

            internal static object Widened(Option<string> value) => value.Match<object>(Some: static held => held, None: static () => "fallback");
            internal static string? NullableFallback(Option<string> value, string? fallback) => value.Match(Some: static held => held, None: () => fallback);
            internal static string Transformed(Option<string> value) => value.Match(Some: static held => held.Trim(), None: static () => "fallback");
        }
        """,
        Diagnostic("RASM1008").WithLocation(0).WithArguments("Match", "Some", """value.IfNone(static () => "fallback")"""),
        Diagnostic("RASM1008").WithLocation(1).WithArguments("Match", "Some", """value.IfNone(static () => "fallback")"""),
        Diagnostic("RASM1008").WithLocation(2).WithArguments("Match", "Some", """value.IfNone("fallback")"""),
        Diagnostic("RASM1008").WithLocation(3).WithArguments("Match", "Succ", "value.IfFail(static _ => 0)"),
        Diagnostic("RASM1008").WithLocation(4).WithArguments("Match", "Right", "value.IfLeft(static _ => 0)"),
        Diagnostic("RASM1008").WithLocation(5).WithArguments("Match", "Left", """value.IfRight(static _ => "ok")"""),
        Diagnostic("RASM1008").WithLocation(6).WithArguments("Match", "Succ", "value.IfFail(static _ => 0)"),
        Diagnostic("RASM1008").WithLocation(7).WithArguments("Match", "Succ", "value.IfFail(static _ => 0)"));

    // --- [RASM1009]

    [Fact]
    public Task ReportsOptionToNullableByMatchCaseCastConditionalIfNoneOrValueTypeValueUnsafe() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using LanguageExt.UnsafeValueAccess;

        internal static class NullableByHand {
            internal static string? Matched(Option<string> value) => {|#0:value.Match(Some: static held => held, None: static () => {|CS8603:null|})|};
            internal static string? Cased(Option<string> value) => {|#1:(string?)value.Case|};
            internal static string? Tested(Option<string> value) => {|#2:value.IsSome ? (string)value : null|};
            internal static string? Negated(Option<string> value) => {|#3:value.IsNone ? null : (string)value|};
            internal static int? NegatedValue(Option<int> value) => {|#4:value.IsNone ? null : (int)value|};
            internal static string? Fallback(Option<string> value) => {|#5:value.IfNone({|CS8625:(string?)null|})|};
            internal static int UnsafeValue(Option<int> value) => {|#6:value.ValueUnsafe()|};
            internal static int? Lifted(Option<int> value) => {|#7:value.Match(Some: static held => (int?)held, None: static () => null)|};
            internal static int? Cast(Option<int> value) => {|#8:(int?)value.Case|};
            internal static string? Property(HeldOption source) => {|#9:source.Value.IsSome ? (string)source.Value : null|};
        }

        internal sealed class HeldOption {
            internal Option<string> Value { get; set; }
        }
        """,
        Diagnostic("RASM1009").WithLocation(0).WithArguments("value", "value.ValueUnsafe()"),
        Diagnostic("RASM1009").WithLocation(1).WithArguments("value", "value.ValueUnsafe()"),
        Diagnostic("RASM1009").WithLocation(2).WithArguments("value", "value.ValueUnsafe()"),
        Diagnostic("RASM1009").WithLocation(3).WithArguments("value", "value.ValueUnsafe()"),
        Diagnostic("RASM1009").WithLocation(4).WithArguments("value", "value.ToNullable()"),
        Diagnostic("RASM1009").WithLocation(5).WithArguments("value", "value.ValueUnsafe()"),
        Diagnostic("RASM1009").WithLocation(6).WithArguments("value", "value.ToNullable()"),
        Diagnostic("RASM1009").WithLocation(7).WithArguments("value", "value.Map<int?>(static held => (int?)held).ValueUnsafe()"),
        Diagnostic("RASM1009").WithLocation(8).WithArguments("value", "value.ToNullable()"),
        Diagnostic("RASM1009").WithLocation(9).WithArguments("source.Value", "source.Value.ValueUnsafe()"));

    [Fact]
    public Task IgnoresProperConversionsNonNullableResultsAndOptionPropertiesChangingPerRead() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using LanguageExt.UnsafeValueAccess;

        internal static class NullableKept {
            internal static string? SafeRef(Option<string> value) => value.ValueUnsafe();
            internal static int? SafeVal(Option<int> value) => value.ToNullable();
            internal static int? NullableElement(Option<int?> value) => value.ValueUnsafe();
            internal static string Defaulted(Option<string> value) => value.IfNone("");
            internal static int Length(Option<string> value) => value.Match(Some: static held => held.Length, None: static () => 0);
            internal static int Required(Option<int> value) => {|CS8605:(int)value.Case|};
            internal static int Zero(Option<int> value) => value.IsSome ? (int)value : default(int);
            internal static string? Repeated(ChangingOption source) => source.Value.IsSome ? (string)source.Value : null;
            internal static string? FieldBacked(FieldBackedOption source) => source.Value.IsSome ? (string)source.Value : null;
            internal static string? Volatile(VolatileOption source) => source.Held.Value.IsSome ? (string)source.Held.Value : null;
        }

        internal sealed class HeldOption {
            internal readonly Option<string> Value = "held";
        }

        internal sealed class VolatileOption {
            internal volatile HeldOption Held = new();
        }

        internal sealed class ChangingOption {
            private int reads;

            internal Option<string> Value => ++reads == 1 ? "present" : Option<string>.None;
        }

        internal sealed class FieldBackedOption {
            internal Option<string> Value {
                get => field = field.IsSome ? Option<string>.None : "present";
                set;
            }
        }
        """);
}
