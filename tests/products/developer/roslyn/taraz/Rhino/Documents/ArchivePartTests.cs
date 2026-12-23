using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ArchivePartTests : CodeFixVerifier<ArchiveRule, RhinoCodeFix, CSharpCodeFixTest<ArchiveRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReadingMetadataThroughANullGuardStillLeavesAnOpenModel()
        => VerifyAnalyzerAsync("""
        using Rhino.FileIO;

        internal static class Archives {
            internal static string? Author(string path) => {|TRH0204:File3dm.ReadSettings(path)|}?.CreatedBy;

            internal static string? Notes(string path) => {|TRH0204:File3dm.Read(path)|}?.Notes.Notes;

            internal static string? Scoped(string path) {
                using File3dm model = File3dm.ReadSettings(path);
                return model?.CreatedBy;
            }

            internal static string? Text(string path) => File3dm.ReadNotes(path);
        }
        """);
}
