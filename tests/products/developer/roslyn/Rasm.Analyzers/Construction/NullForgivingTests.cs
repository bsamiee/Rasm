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
    public Task ReportsValueParameterOfAHostSignatureButNotItsReturnOrOutParameterOrAResultThatIsNotNullable() => VerifyAnalyzerAsync(
        """
        internal interface INamed {
            string Name();

            bool Find(out string name);

            string Rename(string name);
        }

        internal sealed class Named : INamed {
            private static string? Found() => null;

            private static string Known() => "known";

            public string Name() => Found()!;

            public override string ToString() => Found()!;

            public bool Find(out string name) {
                name = Found()!;
                return true;
            }

            public string Rename(string name) {
                name = {|RASM3105:Found()!|};
                return name;
            }

            internal static string Read() => Known()!;
        }
        """);
}
