using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations.SingleReader;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ChainTests : CSharpCodeFixVerifier<SingleReaderAnalyzer, SingleReaderCodeFix> {

    // --- [CYCLES]

    [Fact]
    public Task IgnoresAnUnreadCycleAndInlinesTheFarMemberOfACycleReadFromOutside() => VerifyCodeFixAsync(
        """
        internal static class Unread {
            private static int Read(int value) => ReadRead(value);

            private static int ReadRead(int value) => Read(value);
        }

        internal static class FirstEntered {
            internal static int Value => Read;

            private static int Read => ReadRead;

            private static int {|#0:ReadRead|} => Read;
        }

        internal static class SecondEntered {
            internal static int Value => ReadRead;

            private static int {|#1:Read|} => ReadRead;

            private static int ReadRead => Read;
        }
        """,
        [
            Diagnostic("TRZ3001").WithLocation(0).WithArguments("ReadRead", "Read").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
            Diagnostic("TRZ3001").WithLocation(1).WithArguments("Read", "ReadRead").WithOptions(DiagnosticOptions.IgnoreAdditionalLocations),
        ],
        """
        internal static class Unread {
            private static int Read(int value) => ReadRead(value);

            private static int ReadRead(int value) => Read(value);
        }

        internal static class FirstEntered {
            internal static int Value => Read;

            private static int Read => Read;
        }

        internal static class SecondEntered {
            internal static int Value => ReadRead;

            private static int ReadRead => ReadRead;
        }
        """);

    // --- [FIX_ALL]

    [Fact]
    public Task InlinesChainOfSingleReaderMethodsDownToConstant() => VerifyCodeFixAsync(
        """
        internal static class Sample {
            private const int ReadValue = 1;

            internal static int Value => ReadRead();

            private static int {|TRZ3001:ReadRead|}() => Read();

            private static int {|TRZ3001:Read|}() => ReadReadRead();

            private static int {|TRZ3001:ReadReadRead|}() => ReadValue;
        }
        """,
        """
        internal static class Sample {
            private const int ReadValue = 1;

            internal static int Value => ReadValue;
        }
        """);

    [Fact]
    public Task InlinesSingleReaderMethodsAcrossEveryDocumentAndProject() {
        CSharpCodeFixTest<SingleReaderAnalyzer, SingleReaderCodeFix> test = new();
        Seq<(ProjectState Before, ProjectState After)> projects = [
            (test.TestState, test.FixedState),
            (test.TestState.AdditionalProjects["Other"], test.FixedState.AdditionalProjects["Other"]),
        ];
        projects.Bind(static pair => Seq("First", "Second").Map(name => (pair.Before, pair.After, Name: name))).Iter(static entry => {
            entry.Before.Sources.Add(($"/{entry.Before.Name}/{entry.Name}.cs", $$"""
                internal static class {{entry.Name}} {
                    internal static int Value => Read(1);

                    private static int {|TRZ3001:Read|}(int read) => read;
                }
                """));
            entry.After.Sources.Add(($"/{entry.Before.Name}/{entry.Name}.cs", $$"""
                internal static class {{entry.Name}} {
                    internal static int Value => 1;
                }
                """));
        });
        test.NumberOfFixAllInDocumentIterations = projects.Sum(static pair => pair.Before.Sources.Count);
        test.NumberOfFixAllInProjectIterations = projects.Count;
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
