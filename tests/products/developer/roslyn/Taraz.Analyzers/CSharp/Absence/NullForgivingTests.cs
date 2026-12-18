using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.Absence;

public sealed class NullForgivingTests : CodeFixVerifier<NullForgivingRule, CSharpCodeFix, CSharpCodeFixTest<NullForgivingRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task NullableResultsKeepTheirAnnotationsThroughDelegateAndGenericCalls() => VerifyAnalyzerAsync(
        """
        using System;

        internal sealed class Forgiven {
            private readonly string? stored = null;

            internal static string Called(Func<string?> read) => {|TRZ3105:read()!|};
            internal static Type Property(Type type) => {|TRZ3105:type.BaseType!|};
            internal static string Generic() => {|TRZ3105:First<string>()!|};
            internal static string Indexed(System.Collections.Generic.IReadOnlyList<string?> items) => {|TRZ3105:items[0]!|};
            internal string LocalAndField(string? parameter) {
                string? local = parameter;
                return local! + parameter! + stored!;
            }

            private static T? First<T>() => default;
        }
        """);

    [Fact]
    public Task OnlyANonNullableOutputContractExcusesForgivingANullableResult() => VerifyAnalyzerAsync(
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

            public string? OptionalName() => {|TRZ3105:Found()!|};

            string INamed.ExplicitName() => Found()!;

            public override string ToString() {
                return Found()!;
            }

            public bool Find(out string name) {
                int size = {|TRZ3105:Found()!|}.Length;
                name = Found()!;
                return size > 0;
            }

            public string Rename(string name) {
                name = {|TRZ3105:Found()!|};
                return name;
            }

            internal static string Read() => Known()!;
        }
        """);

    [Fact]
    public Task ReportsNullForgivingInAProjectWithoutLanguageExt() => new CSharpCodeFixTest<NullForgivingRule, CSharpCodeFix> {
        PackageReferences = MetadataReferences.Without(typeof(Option<>).Assembly),
        TestCode = """
                using System;

                internal static class Forgiven {
                    internal static string Called(Func<string?> read) => {|#0:read()!|};

                    internal static string Stored(string? stored) => stored!;
                }
                """,
        ExpectedDiagnostics = {
                Diagnostic("TRZ3105").WithLocation(0).WithArguments("read()!", "test it for null where it is read"),
            },
    }.RunAsync(TestContext.Current.CancellationToken);
}
