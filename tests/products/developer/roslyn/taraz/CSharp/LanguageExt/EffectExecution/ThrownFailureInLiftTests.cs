using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class ThrownFailureInLiftTests : CodeFixVerifier<ThrownFailureInLiftRule, CSharpCodeFix, CSharpCodeFixTest<ThrownFailureInLiftRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task KeepsNestedOptionsInTheFailureChannelAndReportsActualUnwrapping()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;

        internal static class Decoded {
            internal static Option<int> Joined(Option<Option<int>> found) => found.Flatten();

            internal static Option<int> Required(Option<int> found) =>
                {|TRZ1023:found.IfNone(static () => throw new InvalidOperationException())|};

            internal static Option<int> OuterRequired(Option<Option<int>> found) => {|TRZ1023:found.Unpack()|};

            private static Option<int> Unpack(this Option<Option<int>> found) =>
                {|TRZ1023:found.IfNone(static () => throw new InvalidOperationException())|};
        }
        """);

    [Fact]
    public Task ReportsAComputedGetterButNotWhereTheErrorHasNoResultToEnter()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal interface ISized { int Size { get; } }

        internal sealed class Plan(Fin<int> length) : ISized {
            internal int Length => {|#0:length.ThrowIfFail()|};

            internal int Width { get; } = length.ThrowIfFail();

            public int Size => length.ThrowIfFail();

            internal static Option<int> Stated(Fin<Option<int>> value) => value.ThrowIfFail();
        }
        """,
            Diagnostic("TRZ1023").WithLocation(0).WithArguments("length.ThrowIfFail()", "Fin<int>", "length"));

    [Fact]
    public Task AnEffectCanLiftTheFailureWithoutThrowingInsideItsThunk()
        => VerifyAnalyzerAsync(
            """
            using LanguageExt;

            internal static class Invoice {
                internal static IO<int> Charge(Fin<int> amount) => IO.lift(() => {|TRZ1023:amount.ThrowIfFail()|});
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
