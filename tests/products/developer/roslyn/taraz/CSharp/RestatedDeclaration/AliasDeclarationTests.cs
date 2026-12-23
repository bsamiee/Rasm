using Microsoft.CodeAnalysis;
using Taraz.CSharp;
using Taraz.CSharp.Declarations;
using Xunit;

namespace Taraz.Tests.CSharp.RestatedDeclaration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AliasDeclarationTests : CSharpRuleTest<AliasDeclarationRule> {
    [Fact]
    public Task ReportsAliasesAcrossScopesAndTypeShapes()
        => VerifyAnalyzerAsync(
            """
        global using {|TNET0107:Pair|} = (int A, int B);
        global using {|TNET0107:Bitmap|} = System.Drawing.Bitmap;
        namespace Shapes {
            using {|TNET0107:IO|} = System.IO;
            using {|TNET0107:Buffer|} = byte[];
            using {|TNET0107:Count|} = int?;
            using unsafe {|TNET0107:Transform|} = delegate*<int, int>;
            using unsafe {|TNET0107:Pointer|} = int*;
            using {|TNET0107:Entries|} = System.Collections.Generic.List<(int Key, byte[] Value)>;
            using {|TNET0107:Work|} = System.Action;

            internal static class Sources {
                internal static Pair Size(Bitmap image) => (image.Width, image.Height);
                internal static IO.Stream Open() => new IO::MemoryStream();
                internal static Count Read(Buffer bytes) => bytes.Length > 0 ? bytes[0] : null;
                internal static unsafe int Apply(Transform transform, Pointer value) => transform(*value);
                internal static Entries Collect(Work work) => work is null ? [] : new();
            }
        }
        """);

    [Fact]
    public Task OnlyAGlobalAliasCanDisambiguateExternalTypesUsedInSeparateFiles()
        => new CSharpCodeFixTest<AliasDeclarationRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Scheduled.cs", """
            global using Scheduled = System.Threading.Timer;
            using {|TNET0107:Local|} = System.Threading.Timer;

            internal static class Paper {
                internal static Scheduled? First => null;
                internal static Local? Second => null;
            }
            """),
                ("/Display.cs", """
            using System.Timers;

            internal static class Display {
                internal static Timer? Clock => null;
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task BothClashingExternalTypesRequireTheAliasInTheirOwnFile()
        => VerifyAnalyzerAsync(
            """
        using System.Timers;
        using Scheduled = System.Threading.Timer;

        internal static class Clocks {
            internal static Timer? Background => null;
            internal static Scheduled? Foreground => null;
        }
        """);

    [Fact]
    public Task AnImportAloneCannotEstablishASecondUse()
        => VerifyAnalyzerAsync(
            """
        using System.Timers;
        using {|TNET0107:Scheduled|} = System.Threading.Timer;

        internal static class Clocks {
            internal static Scheduled? Foreground => null;
        }
        """);

    [Fact]
    public Task AnEscapedKeywordStillDeclaresAnAliasBesideARequiredExternAlias() {
        CSharpCodeFixTest<AliasDeclarationRule, CSharpCodeFix> test = new() {
            TestCode = """
                extern alias Grid;
                using {|TNET0107:@class|} = Grid::Vendor;

                internal static class Shapes {
                    internal static Grid::Vendor.Cell External() => new();
                    internal static @class::Cell Escaped() => new();
                }
                """,
        };
        test.TestState.AdditionalProjects["Dependency"].DocumentationMode = DocumentationMode.Parse;
        test.TestState.AdditionalProjects["Dependency"].Sources.Add("""
            namespace Vendor;
            public sealed class Cell;
            """);
        test.TestState.AdditionalProjectReferences.Add("Dependency");
        test.SolutionTransforms.Add(static (solution, project) => solution.WithProjectReferences(project,
            solution.GetProject(project)!.ProjectReferences.Select(static reference => new ProjectReference(reference.ProjectId, ["Grid"]))));
        return test.RunAsync(TestContext.Current.CancellationToken);
    }

    [Fact]
    public Task AGeneratedGlobalAliasDoesNotExcuseAHandwrittenAliasInItsConsumer()
        => new CSharpCodeFixTest<AliasDeclarationRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Sdk.g.cs", """
                global using Info = global::System.IO.FileInfo;
                global using static global::System.IO.Path;
                internal static class SDK {
                    internal static Info Describe(string path) => new(GetFullPath(path));
                }
                """),
                ("/Client.cs", """
                using {|TNET0107:Local|} = System.IO.FileInfo;
                internal static class Client {
                    internal static Local Describe(string path) => SDK.Describe(path);
                }
                """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}
