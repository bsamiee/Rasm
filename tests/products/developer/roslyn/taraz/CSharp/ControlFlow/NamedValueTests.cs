using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ControlFlow;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NamedValueTests : CSharpRuleTest<NamedValueRule> {
    [Fact]
    public Task InliningMustNotDropOrReorderTheReadOfTheSubject()
        => VerifyAnalyzerAsync(
            """
            internal sealed class Counter {
                private int _count;
                private int Next => ++_count;
                internal int Advance() => Next switch { _ => 0 };
                internal int Difference() => Next switch { var first => Next - first };
                internal int Before(int n) => n switch { var first => ++n - first };
            }
            """);

    [Fact]
    public Task WritesAValueReadOnceInPlace()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            internal static class Labels {
                internal static string Trimmed(string text) => {{edit("{|TNET0110:text switch { var held => held.Trim() }|}", "text.Trim()")}};
                internal static int Next(int count, int step) => {{edit("{|TNET0110:(count + step) switch { var total => total * 2 }|}", "(count + step) * 2")}};
                internal static int Ignored(int count) => {{edit("{|TNET0110:count switch { _ => 1 }|}", "1")}};
            }
            """,
        });

    [Fact]
    public Task InliningMustNotRepeatOrDeferEvaluationOfTheSubject()
        => VerifyAnalyzerAsync(
            """
        using System;

        internal static class Labels {
            internal static int Squared(Func<int> read) => read() switch { var held => held * held };
            internal static int Parts((int Low, int High) range) => range switch { var (low, high) => high - low };
            internal static Func<int> Later(Func<int> read) => read() switch { var held => () => held };
        }
        """);

    [Fact]
    public Task AGuardOrATypePatternStillMakesADecision()
        => VerifyAnalyzerAsync(
            """
        internal static class Labels {
            internal static string Spelling(int count) => Describe(count switch { var held => held + 1 });
            private static string Describe(int value, [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(value))] string text = "") => text;

            internal static int Sized(string text) => text switch { { Length: > 0 and var length } => length, _ => 0 };
            internal static int Guarded(int count) => count switch { var held when held > 0 => held, _ => 0 };
            internal static string Typed(object value) => value switch { string text => text, _ => "" };
        }
        """);
}
