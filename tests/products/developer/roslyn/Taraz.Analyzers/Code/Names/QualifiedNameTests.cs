using Microsoft.CodeAnalysis;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Names;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QualifiedNameTests : CSharpAnalyzerVerifier<QualifiedNameAnalyzer> {
    [Fact]
    public Task ReportsQualifiedNamesWithoutClashAndIgnoresClashingImportsNamespaceHeadersAndUsingDirectives() => VerifyAnalyzerAsync(
        """
        using System.Timers;

        namespace Sample.Outer.Inner {
            internal sealed record Color(int Value);

            internal static class Qualified {
                internal static {|#0:System.Collections.Immutable.ImmutableArray<int>|} Empty => [];
                internal static System.Drawing.Bitmap Blank => new(1, 1);
                internal static Timer Ticker => new();
                internal static System.Threading.Thread Current => System.Threading.Thread.CurrentThread;
                internal static long Now => {|#1:System.DateTime|}.UtcNow.Ticks;
            }
        }
        """,
        Diagnostic("TRZ3010").WithLocation(0).WithArguments("System.Collections.Immutable.ImmutableArray<int>", "System.Collections.Immutable", "ImmutableArray<int>"),
        Diagnostic("TRZ3010").WithLocation(1).WithArguments("System.DateTime", "System", "DateTime"));

    [Fact]
    public Task ReportsQualifiedNameAroundShadowingParameterLocalOrTypeAndIgnoresUnrelatedSameNamedMethod() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal sealed class ImmutableArray;

        internal static class Painter {
            internal static int Bitmap(int size) => size;
            internal static System.Drawing.Bitmap Made(int size) => new(size, size);
            internal static Unit ParameterShadow(int unit) => {|#0:Prelude.unit|};
            internal static Unit LocalShadow() {
                int unit = 1;
                return unit > 0 ? {|#1:Prelude.unit|} : {|#2:Prelude.unit|};
            }
            internal static {|#3:System.Collections.Immutable.ImmutableArray<int>|} TypeShadow => [];
        }
        """,
        Diagnostic("TRZ3009").WithLocation(0).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic("TRZ3009").WithLocation(1).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic("TRZ3009").WithLocation(2).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic("TRZ3009").WithLocation(3).WithArguments("System.Collections.Immutable.ImmutableArray<int>", "ImmutableArray", "System.Collections.Immutable"));

    [Fact]
    public Task ReportsAliasDeclarationsAcrossScopesAndTypeShapes() => VerifyAnalyzerAsync(
        """
        global using {|#0:Pair|} = (int A, int B);
        global using {|#1:Bitmap|} = System.Drawing.Bitmap;
        namespace Shapes {
            using {|#2:IO|} = System.IO;
            using {|#3:Buffer|} = byte[];
            using {|#4:Count|} = int?;
            using unsafe {|#5:Transform|} = delegate*<int, int>;
            using unsafe {|#6:Pointer|} = int*;
            using {|#7:Entries|} = System.Collections.Generic.List<(int Key, byte[] Value)>;
            using {|#8:Work|} = System.Action;

            internal static class Sources {
                internal static Pair Size(Bitmap image) => (image.Width, image.Height);
                internal static IO.Stream Open() => new IO::MemoryStream();
                internal static Count Read(Buffer bytes) => bytes.Length > 0 ? bytes[0] : null;
                internal static unsafe int Apply(Transform transform, Pointer value) => transform(*value);
                internal static Entries Collect(Work work) => work is null ? [] : new();
            }
        }
        """,
        Diagnostic("TRZ3014").WithLocation(0).WithArguments("Pair"),
        Diagnostic("TRZ3014").WithLocation(1).WithArguments("Bitmap"),
        Diagnostic("TRZ3014").WithLocation(2).WithArguments("IO"),
        Diagnostic("TRZ3014").WithLocation(3).WithArguments("Buffer"),
        Diagnostic("TRZ3014").WithLocation(4).WithArguments("Count"),
        Diagnostic("TRZ3014").WithLocation(5).WithArguments("Transform"),
        Diagnostic("TRZ3014").WithLocation(6).WithArguments("Pointer"),
        Diagnostic("TRZ3014").WithLocation(7).WithArguments("Entries"),
        Diagnostic("TRZ3014").WithLocation(8).WithArguments("Work"));

    [Fact]
    public Task ReportsGlobalQualifiersInImportsAndSourceConflicts() => VerifyAnalyzerAsync(
        """
        global using {|#0:global::System|};
        using static {|#1:global::System|}.Math;
        using {|#2:Keys|} = System.Collections.Generic.List<(string Name, {|#3:global::System|}.Guid Id)>;

        namespace Open {
            /// <summary>Reads a <see cref="{|#6:global::System|}.DateTime"/>.</summary>
            internal static class Clock {
                internal static {|#4:global::System|}.DateTime Now => new();
                internal static Keys Sorted(int order) => Sign(order) == 0 ? [] : [("root", Guid.Empty)];
                internal static string Example => "global::System.DateTime";
            }
        }

        namespace Closed {
            internal sealed class System;

            internal static class Clock {
                internal static {|#5:global::System|}.DateTime Now => new();
            }
        }
        """,
        Diagnostic("TRZ3022").WithLocation(0).WithArguments("global::System"),
        Diagnostic("TRZ3022").WithLocation(1).WithArguments("global::System"),
        Diagnostic("TRZ3014").WithLocation(2).WithArguments("Keys"),
        Diagnostic("TRZ3022").WithLocation(3).WithArguments("global::System"),
        Diagnostic("TRZ3022").WithLocation(4).WithArguments("global::System"),
        Diagnostic("TRZ3022").WithLocation(5).WithArguments("global::System"),
        Diagnostic("TRZ3022").WithLocation(6).WithArguments("global::System"));

    [Fact]
    public Task ReportsGlobalQualifierWhenTheHidingTypeBelongsToAReference() {
        CSharpAnalyzerTest<QualifiedNameAnalyzer> test = new() {
            TestCode = """
                namespace Vendor;
                internal static class Clock {
                    internal static {|#0:global::System|}.DateTime UnixEpoch => new(1970, 1, 1);
                }
                """,
        };
        test.TestState.AdditionalProjects["Dependency"].Sources.Add("""
            namespace Vendor;
            /// <summary>Hides the framework namespace from other projects in this namespace.</summary>
            public sealed class System;
            """);
        test.TestState.AdditionalProjectReferences.Add("Dependency");
        return VerifyAsync(test, Diagnostic("TRZ3022").WithLocation(0).WithArguments("global::System"));
    }

    [Fact]
    public Task ReportsExternAliasOnceAlongsideAnEscapedGlobalAlias() {
        CSharpAnalyzerTest<QualifiedNameAnalyzer> test = new() {
            TestCode = """
                extern alias {|#0:Grid|};
                using {|#1:@global|} = Grid::Vendor;

                internal static class Shapes {
                    internal static Grid::Vendor.Cell External() => new();
                    internal static @global::Cell Escaped() => new();
                }
                """,
        };
        test.TestState.AdditionalProjects["Dependency"].Sources.Add("""
            namespace Vendor;
            /// <summary>A grid cell.</summary>
            public sealed class Cell;
            """);
        test.TestState.AdditionalProjectReferences.Add("Dependency");
        test.SolutionTransforms.Add(static (solution, project) => solution.WithProjectReferences(project,
            solution.GetProject(project)!.ProjectReferences.Select(static reference => new ProjectReference(reference.ProjectId, ["Grid"]))));
        return VerifyAsync(test, Diagnostic("TRZ3014").WithLocation(0).WithArguments("Grid"), Diagnostic("TRZ3014").WithLocation(1).WithArguments("global"));
    }

    [Fact]
    public Task KeepsGeneratedAliasAndGlobalUsings() {
        CSharpAnalyzerTest<QualifiedNameAnalyzer> test = new() {
            TestCode = """
                internal static class Diagnostics {
                    internal static Info Info(string path) => SDK.Describe(path);
                }
                """,
        };
        test.TestState.Sources.Add(("Sdk.g.cs", """
            // <auto-generated />
            global using Info = global::System.IO.FileInfo;
            global using static global::System.IO.Path;
            internal static class SDK {
                internal static Info Describe(string path) => new(GetFullPath(path));
            }
            """));
        return VerifyAsync(test);
    }
}
