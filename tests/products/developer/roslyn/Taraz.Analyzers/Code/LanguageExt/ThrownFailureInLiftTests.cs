using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ThrownFailureInLiftTests : CSharpAnalyzerVerifier<ThrownFailureInLiftRule> {
    [Fact]
    public Task KeepsNestedOptionsInTheFailureChannelAndReportsActualUnwrapping() => VerifyAnalyzerAsync(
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
    public Task ReportsAComputedGetterButNotWhereTheErrorHasNoResultToEnter() => VerifyAnalyzerAsync(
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
        Diagnostic().WithLocation(0).WithArguments("length.ThrowIfFail()", "Fin<int>", "length"));
}
