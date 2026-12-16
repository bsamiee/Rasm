using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Xunit;
using static NodaTime.Duration;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NamingAndPublicationTests {

    // --- [DESTINATIONS]

    [Fact]
    public void OutputFolderAndStemResolveAbsoluteAndBesideDocumentPaths() {
        FolderPath renders = FolderPath.From(Path.Join(Path.GetTempPath(), "renders")).ThrowIfFail();
        OutputFolder absolute = OutputFolder.Validated(renders.To()).ThrowIfFail();
        Assert.Equal(renders, absolute.Of(None).ThrowIfFail());
        Assert.Equal(renders.To(), absolute.ToValue());

        _ = Expect.FailedReason(OutputFolder.Validated("relative/dir"), DataReason.Invalid);

        OutputFolder beside = OutputFolder.Validated("//renders/final").ThrowIfFail();
        Assert.Equal("//renders/final", beside.ToValue());
        _ = Expect.FailedReason(beside.Of(None), RhinoReason.Missing);
        FilePath document = FilePath.From(Path.Join(Path.GetTempPath(), "project", "tower.3dm")).ThrowIfFail();
        Assert.Equal(FolderPath.From(Path.Join(Path.GetTempPath(), "project", "renders", "final")).ThrowIfFail(), beside.Of(Some(document)).ThrowIfFail());

        Stem docStem = Stem.Validated("").ThrowIfFail();
        Assert.IsType<Stem.DocumentName>(docStem);
        Assert.Equal("tower", docStem.Of(Some(document)).ThrowIfFail().To());
        _ = Expect.FailedReason(docStem.Of(None), RhinoReason.Missing);
        _ = Expect.FailedReason(Stem.Validated("   "), DataReason.Invalid);

        Stem literal = Stem.Validated("hero").ThrowIfFail();
        Assert.Equal("hero", literal.Of(None).ThrowIfFail().To());
    }

    // --- [CONVERSIONS]

    [Fact]
    public void WholeRequiresAnExactNonnegativeCountThatFitsInAnInteger() {
        Assert.Equal(4, Conversions.Whole(FromSeconds(2), FromMilliseconds(500)).ThrowIfFail());
        Assert.Equal(0, Conversions.Whole(Zero, FromSeconds(1)).ThrowIfFail());
        Assert.Equal(int.MaxValue, Conversions.Whole(FromNanoseconds(int.MaxValue), Epsilon).ThrowIfFail());
        _ = Expect.FailedReason(Conversions.Whole(FromNanoseconds(int.MaxValue) + Epsilon, Epsilon), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(FromSeconds(1), Zero), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(FromMilliseconds(10), FromMilliseconds(3)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(FromSeconds(-1), FromSeconds(1)), RhinoReason.OutOfRange);
    }
}
