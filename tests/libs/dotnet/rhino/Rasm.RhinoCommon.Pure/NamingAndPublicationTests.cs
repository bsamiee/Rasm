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
        string parent = Path.Combine(Path.GetTempPath(), "project");
        FilePath document = FilePath.From(Path.Combine(parent, "tower.v2.3dm")).ThrowIfFail();

        Assert.Equal(Path.Combine(parent, "renders", "final"), beside.Of(Some(document)).ThrowIfFail().To());
        Assert.Equal("tower.v2", name.Of(Some(document)).ThrowIfFail().To());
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
