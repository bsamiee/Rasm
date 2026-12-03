using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NullForgivingTests : CSharpCodeFixVerifier<NullForgivingAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsNullForgivingOnANullableResult() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Forgiven {
            internal static string Called(Func<string?> read) => {|RASM3105:read()!|};
            internal static Type Property(Type type) => {|RASM3105:type.BaseType!|};
        }
        """);

    [Fact]
    public Task StaysSilentWithoutALanguageExtReference() {
        CSharpCodeFixTest<NullForgivingAnalyzer, EmptyCodeFixProvider> test = new() {
            TestCode = """
                using System;

                internal static class Forgiven {
                    internal static string Called(Func<string?> read) => read()!;
                }
                """,
        };
        test.TestState.AdditionalReferences.Clear();
        return test.RunAsync(TestContext.Current.CancellationToken);
    }

    [Fact]
    public Task StaysSilentWhenHostSignatureTakesResultOrResultIsNotNullable() => VerifyAnalyzerAsync(
        """
        internal interface INamed {
            string Name();
        }

        internal sealed class Named : INamed {
            private static string? Found() => null;

            private static string Known() => "known";

            public string Name() => Found()!;

            public override string ToString() => Found()!;

            internal static string Read() => Known()!;
        }
        """);
}
