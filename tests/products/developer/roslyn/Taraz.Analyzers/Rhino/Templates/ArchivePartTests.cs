extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ArchivePartTests : CSharpCodeFixVerifier<RhinoTemplateRule> {
    [Fact]
    public Task ReportsAWholeArchiveReadForOnePart() => VerifyCodeFixAsync(
        """
        using Rhino.FileIO;

        internal static class Archives {
            internal static string Notes(string path) => {|TRZ2031:File3dm.Read(path).Notes.Notes|};

            internal static string Author(string path) => {|TRZ2031:File3dm.Read(path).CreatedBy|};
        }
        """,
        """
        using Rhino.FileIO;

        internal static class Archives {
            internal static string Notes(string path) => File3dm.ReadNotes(path);

            internal static string Author(string path) => File3dm.ReadSettings(path).CreatedBy;
        }
        """);

    [Fact]
    public Task KeepsAModelReadForMoreThanOnePart() => VerifyAnalyzerAsync(
        """
        using Rhino.FileIO;

        internal static class Archives {
            internal static (string Notes, int Objects) Summary(string path) {
                using File3dm model = File3dm.Read(path);
                return (model.Notes.Notes, model.Objects.Count);
            }
        }
        """);
}
