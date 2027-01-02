using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ThrownFailureInLiftTests : CSharpRuleTest<ThrownFailureInLiftRule> {
    [Fact]
    public Task KeepsNestedOptionsInTheFailureChannelAndReportsActualUnwrapping()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;

        internal static class Decoded {
            internal static Option<int> Joined(Option<Option<int>> found) => found.Flatten();

            internal static Option<int> Required(Option<int> found) =>
                {|TNET0814:found.IfNone(static () => throw new InvalidOperationException())|};

            internal static Option<int> OuterRequired(Option<Option<int>> found) => {|TNET0814:found.Unpack()|};

            private static Option<int> Unpack(this Option<Option<int>> found) =>
                {|TNET0814:found.IfNone(static () => throw new InvalidOperationException())|};
        }
        """);

    [Fact]
    public Task OnlyADeclaredResultGetterHasAFailureChannel()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal interface ISized { int Size { get; } }

        internal sealed class Plan(Fin<int> length) : ISized {
            internal Fin<int> Result => {|#0:length.ThrowIfFail()|};
            internal int Length => length.ThrowIfFail();
            internal int Selected => length switch {
                Fin<int>.Succ(var value) => value,
                _ => Current.ThrowIfFail(),
            };
            private Fin<int> Current => length;

            internal int Width { get; } = length.ThrowIfFail();

            public int Size => length.ThrowIfFail();

            internal static Option<int> Stated(Fin<Option<int>> value) => value.ThrowIfFail();
        }
        """,
            Diagnostic("TNET0814").WithLocation(0).WithArguments("length.ThrowIfFail()", "Fin<int>", "length"));

    [Fact]
    public Task AnEffectCanLiftTheFailureWithoutThrowingInsideItsThunk()
        => VerifyAnalyzerAsync(
            """
            using LanguageExt;

            internal static class Invoice {
                internal static IO<int> Charge(Fin<int> amount) => IO.lift(() => {|TNET0814:amount.ThrowIfFail()|});
                internal static IO<int> Forward(Fin<int> amount) => IO.lift(() => amount);
                internal static int Boundary(Fin<int> amount) => amount.ThrowIfFail();
            }
            """);

    [Fact]
    public Task AnUnrelatedCallbackCannotUnwrapAnEnclosingFailure()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;

        internal static class Requests {
            internal static Option<int> Execute(Func<Func<int>, int> retry) =>
                retry(static () => throw new InvalidOperationException());
        }
        """);
}
