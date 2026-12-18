using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

public sealed class OptionHandlerNullableTests : CodeFixVerifier<OptionHandlerRule, CSharpCodeFix, CSharpCodeFixTest<OptionHandlerRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ValueAndReferenceOptionsNeedDifferentNullConversions()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;
        using LanguageExt.UnsafeValueAccess;

        internal static class NullableByHand {
            internal static string? Matched(Option<string> value) => {|TRZ1009:value.Match<string?>(Some: static held => held, None: static () => null)|};
            internal static string? Cased(Option<string> value) => {|TRZ1009:(string?)value.Case|};
            internal static string? Tested(Option<string> value) => {|TRZ1009:value.IsSome ? (string)value : null|};
            internal static string? Negated(Option<string> value) => {|TRZ1009:value.IsNone ? null : (string)value|};
            internal static int? NegatedValue(Option<int> value) => {|TRZ1009:value.IsNone ? null : (int)value|};
            internal static string? Fallback(Option<string> value) => {|TRZ1009:value.IfNone((string)null!)|};
            internal static int? Lifted(Option<int> value) => {|TRZ1009:value.Match(Some: static held => (int?)held, None: static () => null)|};
            internal static int? Cast(Option<int> value) => {|TRZ1009:(int?)value.Case|};
            internal static string? Property(HeldOption source) => {|TRZ1009:source.Value.IsSome ? (string)source.Value : null|};
        }

        internal sealed class HeldOption {
            internal Option<string> Value { get; init; }
        }
        """,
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
            internal Option<string> Value { get; init; }
        }
        """);

    [Fact]
    public Task KeepsTransformationsAndOptionsThatCanChangeBetweenReads()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal static class NullableKept {
            internal static int? NullableTransform(Option<int> value) =>
                value.Match<int?>(Some: static held => held > 0 ? held : null, None: static () => null);
            internal static int? Zero(Option<int> value) => value.IsSome ? (int)value : default(int);
            internal static int? Reversed(Option<int> value) => value.IsNone ? (int?)default(int) : (int)value;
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

    [Fact]
    public Task AnExtensionOutOfScopeIsCalledThroughItsQualifiedType()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;

        internal static class Names {
            internal static string? Read(Option<string> name) => {|TRZ1009:name.IsNone ? null : (string)name|};
        }
        """,
            """
        using LanguageExt;

        internal static class Names {
            internal static string? Read(Option<string> name) => LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions.ValueUnsafe(name);
        }
        """);
}
