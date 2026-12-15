using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NullForgivingTests : CSharpAnalyzerVerifier<NullForgivingRule> {
    private const string Lifted = "lift it through `Optional` into `Option` or `Fin` with the failure it stands for";

    [Fact]
    public Task ReportsNullForgivingOnNullableMethodPropertyAndGenericResultsAndIgnoresLocalsParametersAndFields() => VerifyAnalyzerAsync(
        """
        using System;

        internal sealed class Forgiven {
            private readonly string? stored = null;

            internal static string Called(Func<string?> read) => {|#0:read()!|};
            internal static Type Property(Type type) => {|#1:type.BaseType!|};
            internal static string Generic() => {|#2:First<string>()!|};
            internal static string BlockReturn() {
                return {|#3:Found()!|};
            }
            internal string LocalAndField(string? parameter) {
                string? local = parameter;
                return local! + parameter! + stored!;
            }

            private static T? First<T>() => default;
            private static string? Found() => null;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("read()!", Lifted),
        Diagnostic().WithLocation(1).WithArguments("type.BaseType!", Lifted),
        Diagnostic().WithLocation(2).WithArguments("First<string>()!", Lifted),
        Diagnostic().WithLocation(3).WithArguments("Found()!", Lifted));

    [Fact]
    public Task ReportsValueParameterOfAHostSignatureButNotItsReturnBlockReturnExplicitImplOutParameterOrNonNullableResult() => VerifyAnalyzerAsync(
        """
        internal interface INamed {
            string Name();

            string Label();

            string? OptionalName();

            string ExplicitName();

            bool Find(out string name);

            string Rename(string name);
        }

        internal sealed class Named : INamed {
            private static string? Found() => null;

            private static string Known() => "known";

            public string Name() => ((Found()!));

            public string Label() {
                return Found()!;
            }

            public string? OptionalName() => {|#1:Found()!|};

            string INamed.ExplicitName() => Found()!;

            public override string ToString() {
                return Found()!;
            }

            public bool Find(out string name) {
                name = Found()!;
                return true;
            }

            public string Rename(string name) {
                name = {|#0:Found()!|};
                return name;
            }

            internal static string Read() => Known()!;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Found()!", Lifted),
        Diagnostic().WithLocation(1).WithArguments("Found()!", Lifted));

    [Fact]
    public Task ReportsNullForgivingInAProjectWithoutLanguageExt() => VerifyAsync(
        new() {
            PackageReferences = [],
            TestCode = """
                using System;

                internal static class Forgiven {
                    internal static string Called(Func<string?> read) => {|#0:read()!|};

                    internal static string Stored(string? stored) => stored!;
                }
                """,
        },
        Diagnostic().WithLocation(0).WithArguments("read()!", "test it for null where it is read"));
}
