using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.ClosedDispatch;

public sealed class NamedValueTests : CodeFixVerifier<NamedValueRule, CSharpCodeFix, CSharpCodeFixTest<NamedValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task InliningMustNotDropOrReorderTheReadOfTheSubject()
        => new CSharpCodeFixTest<NamedValueRule, CSharpCodeFix> {
            TestCode = """
            internal sealed class Counter {
                private int _count;
                private int Next => ++_count;
                internal int Advance() => {|TRZ3045:Next switch { _ => 0 }|};
                internal int Difference() => {|TRZ3045:Next switch { var first => Next - first }|};
                internal int Before(int n) => {|TRZ3045:n switch { var first => ++n - first }|};
            }
            """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task WritesAValueReadOnceInPlace()
        => VerifyCodeFixAsync(
            """
        internal static class Labels {
            internal static string Trimmed(string text) => {|TRZ3045:text switch { var held => held.Trim() }|};
            internal static int Next(int count, int step) => {|TRZ3045:(count + step) switch { var total => total * 2 }|};
            internal static int Ignored(int count) => {|TRZ3045:count switch { _ => 1 }|};
        }
        """,
            """
        internal static class Labels {
            internal static string Trimmed(string text) => text.Trim();
            internal static int Next(int count, int step) => (count + step) * 2;
            internal static int Ignored(int count) => 1;
        }
        """);

    [Fact]
    public Task InliningMustNotRepeatOrDeferEvaluationOfTheSubject()
        => new CSharpCodeFixTest<NamedValueRule, CSharpCodeFix> {
            TestCode = """
        using System;

        internal static class Labels {
            internal static int Squared(Func<int> read) => {|TRZ3045:read() switch { var held => held * held }|};
            internal static int Parts((int Low, int High) range) => {|TRZ3045:range switch { var (low, high) => high - low }|};
            internal static Func<int> Later(Func<int> read) => {|TRZ3045:read() switch { var held => () => held }|};
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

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
