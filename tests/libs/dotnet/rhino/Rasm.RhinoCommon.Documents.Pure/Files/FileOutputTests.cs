using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FileOutputTests {
    private static readonly OutputFolder s_beside = OutputFolder.Validated("//renders/final").ThrowIfFail();

    [Fact]
    public void ARelativeOutputFolderRequiresASavedDocument() => Expect.FailedReason(s_beside.Of(None), RhinoReason.Missing);

    [Fact]
    public void OutputBesideADocumentTakesItsFolderAndItsNameUpToTheLastDot() {
        string folder = Path.Combine(Path.GetTempPath(), "issue");
        Option<FilePath> document = Some(FilePath.From(Path.Combine(folder, "tower.v2.3dm")).ThrowIfFail());

        Assert.Equal(Path.Combine(folder, "renders", "final"), s_beside.Of(document).ThrowIfFail().To());
        Assert.Equal("tower.v2", Stem.Validated("").ThrowIfFail().Of(document).ThrowIfFail().To());
    }
}
