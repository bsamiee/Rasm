using CsCheck;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;
using static NodaTime.Duration;

namespace Rasm.RhinoCommon.Pure.Tests;

public sealed class NamingAndPublicationTests {
    [Fact]
    public void AnUnsavedDocumentCannotPublishToTheProcessesWorkingDirectory() {
        Expect.FailedReason(OutputFolder.Validated("//renders/final").ThrowIfFail().Of(None), RhinoReason.Missing);
        Expect.FailedReason(Stem.Validated("").ThrowIfFail().Of(None), RhinoReason.Missing);
    }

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

    [Fact]
    public void AFrameCountNeverRoundsAwayAPartialStep()
        => Gen.Int[2, 100_000].Select(Gen.Int[0, 1_000_000]).Sample(static (step, count) => {
            long span = (long)step * count;
            Assert.Equal(count, Conversions.Whole(FromNanoseconds(span), FromNanoseconds(step)).ThrowIfFail());
            Expect.FailedReason(Conversions.Whole(FromNanoseconds(span + 1), FromNanoseconds(step)), RhinoReason.OutOfRange);
        });

    [Fact]
    public void AFrameCountCannotWrapPastTheLargestInteger()
        => Expect.FailedReason(Conversions.Whole(FromNanoseconds(int.MaxValue) + Epsilon, Epsilon), RhinoReason.OutOfRange);
}
