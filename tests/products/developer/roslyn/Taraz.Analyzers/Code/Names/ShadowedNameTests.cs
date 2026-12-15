using Microsoft.CodeAnalysis;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Names;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ShadowedNameTests : CSharpAnalyzerVerifier<ShadowedNameRule> {
    [Fact]
    public Task ReportsAPackageNameAParameterLocalOrProjectTypeHides() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal sealed class ImmutableArray<T>;

        internal static class Painter {
            internal static Unit ParameterShadow(int unit) => {|#0:Prelude.unit|};

            internal static Unit LocalShadow() {
                int unit = 1;
                return unit > 0 ? {|#1:Prelude.unit|} : {|#2:Prelude.unit|};
            }

            internal static {|#3:System.Collections.Immutable.ImmutableArray<int>|} TypeShadow => [];
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic().WithLocation(1).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic().WithLocation(2).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic().WithLocation(3).WithArguments("System.Collections.Immutable.ImmutableArray<int>", "ImmutableArray<T>", "System.Collections.Immutable"));

    [Fact]
    public Task ReportsAnImportedNameAndAGlobalQualifierAProjectTypeHides() => VerifyAnalyzerAsync(
        """
        using System;

        namespace Hidden {
            internal sealed class DateTime;

            internal static class Clock {
                internal static {|#0:System.DateTime|} Now => default;
            }
        }

        namespace Closed {
            internal sealed class System;

            internal static class Clock {
                internal static {|#1:global::System|}.DateTime Now => default;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("System.DateTime", "DateTime", "System"),
        Diagnostic().WithLocation(1).WithArguments("global::System", "System", "System"));

    [Fact]
    public Task KeepsReferencedTypesThatClashAndMembersNoImportReaches() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Drawing;
        using Eto.Drawing;

        internal sealed class Swatch {
            internal System.Drawing.Color Color => System.Drawing.Color.Red;

            internal static Eto.Drawing.Color Shown => Eto.Drawing.Colors.Blue;

            internal static int Max(int left, int right) => Math.Max(left, right);
        }
        """);

    [Fact]
    public Task KeepsAGlobalQualifierWhenTheHidingTypeBelongsToAReference() {
        CSharpAnalyzerTest<ShadowedNameRule> test = new() {
            TestCode = """
                namespace Vendor;
                internal static class Clock {
                    internal static global::System.DateTime UnixEpoch => new(1970, 1, 1);
                }
                """,
        };
        test.TestState.AdditionalProjects["Dependency"].DocumentationMode = DocumentationMode.Parse;
        test.TestState.AdditionalProjects["Dependency"].Sources.Add("""
            namespace Vendor;
            public sealed class System;
            """);
        test.TestState.AdditionalProjectReferences.Add("Dependency");
        return VerifyAsync(test);
    }
}
