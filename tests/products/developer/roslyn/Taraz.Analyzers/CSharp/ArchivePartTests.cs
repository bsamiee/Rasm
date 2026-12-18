using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp;

public sealed class ArchivePartTests : CodeFixVerifier<ArchivePartRule, RhinoCodeFix, CSharpCodeFixTest<ArchivePartRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReadingMetadataThroughANullGuardStillLeavesAnOpenModel()
        => VerifyAnalyzerAsync("""
        using Rhino.FileIO;

        internal static class Archives {
            internal static string? Author(string path) => {|TRZ2031:File3dm.ReadSettings(path)|}?.CreatedBy;

            internal static string? Notes(string path) => {|TRZ2031:File3dm.Read(path)|}?.Notes.Notes;

            internal static string? Scoped(string path) {
                using File3dm model = File3dm.ReadSettings(path);
                return model?.CreatedBy;
            }

            internal static string? Text(string path) => File3dm.ReadNotes(path);
        }
        """);
}
