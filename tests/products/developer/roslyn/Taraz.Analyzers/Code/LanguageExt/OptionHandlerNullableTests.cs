using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OptionHandlerNullableTests : CSharpCodeFixVerifier<OptionHandlerRule> {
    [Fact]
    public Task RewritesAnOptionTurnedNullableByMatchCastConditionalOrIfNone() => VerifyCodeFixAsync(
        """
        using LanguageExt;
        using LanguageExt.UnsafeValueAccess;

        internal static class NullableByHand {
            internal static string? Matched(Option<string> value) => {|#0:value.Match<string?>(Some: static held => held, None: static () => null)|};
            internal static string? Cased(Option<string> value) => {|#1:(string?)value.Case|};
            internal static string? Tested(Option<string> value) => {|#2:value.IsSome ? (string)value : null|};
            internal static string? Negated(Option<string> value) => {|#3:value.IsNone ? null : (string)value|};
            internal static int? NegatedValue(Option<int> value) => {|#4:value.IsNone ? null : (int)value|};
            internal static string? Fallback(Option<string> value) => {|#5:value.IfNone((string)null!)|};
            internal static int? Lifted(Option<int> value) => {|#6:value.Match(Some: static held => (int?)held, None: static () => null)|};
            internal static int? Cast(Option<int> value) => {|#7:(int?)value.Case|};
            internal static string? Property(HeldOption source) => {|#8:source.Value.IsSome ? (string)source.Value : null|};
        }

        internal sealed class HeldOption {
            internal Option<string> Value { get; set; }
        }
        """,
        [
            Diagnostic("TRZ1009").WithLocation(0).WithArguments("value", "value.ValueUnsafe()"),
            Diagnostic("TRZ1009").WithLocation(1).WithArguments("value", "value.ValueUnsafe()"),
            Diagnostic("TRZ1009").WithLocation(2).WithArguments("value", "value.ValueUnsafe()"),
            Diagnostic("TRZ1009").WithLocation(3).WithArguments("value", "value.ValueUnsafe()"),
            Diagnostic("TRZ1009").WithLocation(4).WithArguments("value", "value.ToNullable()"),
            Diagnostic("TRZ1009").WithLocation(5).WithArguments("value", "value.ValueUnsafe()"),
            Diagnostic("TRZ1009").WithLocation(6).WithArguments("value", "value.ToNullable()"),
            Diagnostic("TRZ1009").WithLocation(7).WithArguments("value", "value.ToNullable()"),
            Diagnostic("TRZ1009").WithLocation(8).WithArguments("source.Value", "source.Value.ValueUnsafe()"),
        ],
        """
        using LanguageExt;
        using LanguageExt.UnsafeValueAccess;

        internal static class NullableByHand {
            internal static string? Matched(Option<string> value) => value.ValueUnsafe();
            internal static string? Cased(Option<string> value) => value.ValueUnsafe();
            internal static string? Tested(Option<string> value) => value.ValueUnsafe();
            internal static string? Negated(Option<string> value) => value.ValueUnsafe();
            internal static int? NegatedValue(Option<int> value) => value.ToNullable();
            internal static string? Fallback(Option<string> value) => value.ValueUnsafe();
            internal static int? Lifted(Option<int> value) => value.ToNullable();
            internal static int? Cast(Option<int> value) => value.ToNullable();
            internal static string? Property(HeldOption source) => source.Value.ValueUnsafe();
        }

        internal sealed class HeldOption {
            internal Option<string> Value { get; set; }
        }
        """);

    [Fact]
    public Task KeepsTransformationsAndOptionsThatCanChangeBetweenReads() => VerifyAnalyzerAsync(
        """
        using LanguageExt;

        internal static class NullableKept {
            internal static int? NullableTransform(Option<int> value) =>
                value.Match<int?>(Some: static held => held > 0 ? held : null, None: static () => null);
            internal static int Zero(Option<int> value) => value.IsSome ? (int)value : default(int);
            internal static string? Repeated(ChangingOption source) => source.Value.IsSome ? (string)source.Value : null;
            internal static string? FieldBacked(FieldBackedOption source) => source.Value.IsSome ? (string)source.Value : null;
            internal static string? Volatile(VolatileOption source) => source.Held.Value.IsSome ? (string)source.Held.Value : null;
            internal static string? Virtual(OptionHolder source) => source.Value.IsSome ? (string)source.Value : null;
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

        internal class OptionHolder {
            internal virtual Option<string> Value { get; } = "present";
        }

        internal sealed class ConsumingOption : OptionHolder {
            private int reads;

            internal override Option<string> Value => ++reads == 1 ? "present" : Option<string>.None;
        }
        """);
}
