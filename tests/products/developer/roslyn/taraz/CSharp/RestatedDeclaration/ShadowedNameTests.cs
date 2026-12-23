using Microsoft.CodeAnalysis;
using Taraz.CSharp;
using Taraz.CSharp.Declarations;
using Xunit;

namespace Taraz.Tests.CSharp.RestatedDeclaration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShadowedNameTests : CSharpRuleTest<ShadowedNameRule> {
    [Fact]
    public Task ReportsAPackageNameAParameterLocalOrProjectTypeHides()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Immutable;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal sealed class ImmutableArray<T>;

        internal static class Painter {
            internal static Unit ParameterShadow(int unit) => {|#0:Prelude.unit|};

            internal static Unit LocalShadow() {
                int unit = 1;
                return unit > 0 ? {|#1:Prelude.unit|} : default;
            }

            internal static {|#3:System.Collections.Immutable.ImmutableArray<int>|} TypeShadow => [];
        }
        """,
            Diagnostic("TNET0103").WithLocation(0).WithArguments("Prelude.unit", "int unit"),
            Diagnostic("TNET0103").WithLocation(1).WithArguments("Prelude.unit", "int unit"),
            Diagnostic("TNET0103").WithLocation(3).WithArguments("System.Collections.Immutable.ImmutableArray<int>", "ImmutableArray<T>"));

    [Fact]
    public Task ReportsAnImportedNameAndAGlobalQualifierAProjectTypeHides()
        => VerifyAnalyzerAsync(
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
            Diagnostic("TNET0103").WithLocation(0).WithArguments("System.DateTime", "DateTime"),
            Diagnostic("TNET0103").WithLocation(1).WithArguments("global::System", "System"));

    [Fact]
    public Task KeepsReferencedTypesThatClashAndMembersNoImportReaches()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Threading;
        using System.Timers;

        internal sealed class Clock {
            internal System.Threading.Timer Timer { get; } = new(static _ => { });

            internal long Active => System.Threading.Timer.ActiveCount;

            internal static System.Timers.Timer Scheduled() => new();

            internal static int Max(int left, int right) => Math.Max(left, right);
        }
        """);

    [Fact]
    public Task KeepsAGlobalQualifierWhenTheHidingTypeBelongsToAReference() {
        CSharpCodeFixTest<ShadowedNameRule, CSharpCodeFix> test = new() {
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
        return test.RunAsync(TestContext.Current.CancellationToken);
    }

    [Fact]
    public Task OnlyTheImportInScopeAtTheQualifiedReadCanMakeANameAmbiguous()
        => new CSharpCodeFixTest<ShadowedNameRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Imports.cs", """
            using System;
            using static System.Math;

            internal static partial class Bounds {
                internal static double Top(int PI) => {|TNET0103:Math.PI|} + PI;
            }
            """),
                ("/Plain.cs", """
            internal static partial class Bounds {
                internal static double Bottom(int PI) => System.Math.PI - PI;
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}
