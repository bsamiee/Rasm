using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FileOutputTests {
    [Fact]
    public void ARelativeOutputFolderRequiresASavedDocument() => Expect.FailedReason(OutputFolder.Validated("//renders/final").ThrowIfFail().Of(None), RhinoReason.Missing);

    [Fact]
    public void SavingAsADifferentVersionMovesRelativeOutputAndPreservesDotsInTheFileStem() {
        OutputFolder beside = OutputFolder.Validated("//renders/final").ThrowIfFail();
        Stem name = Stem.Validated("").ThrowIfFail();
        string previous = Path.Combine(Path.GetTempPath(), "draft");
        string current = Path.Combine(Path.GetTempPath(), "issue");
        Option<FilePath> draft = Some(FilePath.From(Path.Combine(previous, "tower.v1.3dm")).ThrowIfFail());
        Option<FilePath> issued = Some(FilePath.From(Path.Combine(current, "tower.v2.3dm")).ThrowIfFail());

        Assert.Equal(Path.Combine(previous, "renders", "final"), beside.Of(draft).ThrowIfFail().To());
        Assert.Equal("tower.v1", name.Of(draft).ThrowIfFail().To());
        Assert.Equal(Path.Combine(current, "renders", "final"), beside.Of(issued).ThrowIfFail().To());
        Assert.Equal("tower.v2", name.Of(issued).ThrowIfFail().To());
    }
}
