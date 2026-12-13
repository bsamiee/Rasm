using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ThrownFailureInLiftTests : CSharpAnalyzerVerifier<ThrownFailureInLiftAnalyzer> {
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
}
