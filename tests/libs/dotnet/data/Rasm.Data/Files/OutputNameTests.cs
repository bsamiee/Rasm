using CsCheck;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OutputNameTests {

    // --- [VERSIONS]

    [Fact]
    public void OutputVersionGuardsMinimumAndIntMaxNextOverflow() {
        _ = Expect.FailedReason(OutputVersion.From(0), DataReason.Invalid);
        _ = Expect.FailedReason(OutputVersion.From(-5), DataReason.Invalid);
        Assert.Equal(2, OutputVersion.MinValue.Next().ThrowIfFail().To());
        _ = Expect.FailedReason(OutputVersion.MaxValue.Next(), DataReason.Invalid);
        _ = Expect.FailedReason(SequenceNumber.From(-1), DataReason.Invalid);
    }

    // --- [CONVENTIONS]

    [Fact]
    public void OutputConventionComposeAndLatestRoundTripAcrossVersions() {
        OutputConvention convention = OutputConvention.Default;
        FolderPath folder = FolderPath.From(Path.GetTempPath()).ThrowIfFail();
        NamePart stem = NamePart.From("scene").ThrowIfFail();
        OutputName first = new(
            [NamePart.From("cam1").ThrowIfFail()], new OutputVersioning.Pinned(OutputVersion.MinValue),
            [NamePart.From("beauty").ThrowIfFail()], Some(SequenceNumber.MinValue), FileExtension.From(".exr").ThrowIfFail());

        Assert.Equal("scene_cam1_v001_beauty.0000.exr", Path.GetFileName(convention.Placed(folder, stem, first, Some(OutputVersion.MinValue)).ThrowIfFail().Path.To()));
        Assert.Equal(None, convention.Latest(stem, first.Scope, ["unrelated_v001.exr"]));
        Gen.Int[1, 9999].Select(Gen.Int[0, 9999]).Sample((versionNumber, frameNumber) => {
            OutputVersion version = OutputVersion.From(versionNumber).ThrowIfFail();
            OutputName name = first with { Version = new OutputVersioning.Pinned(version), Number = Some(SequenceNumber.From(frameNumber).ThrowIfFail()) };
            Assert.Equal(Some(version), convention.Latest(stem, name.Scope, [Path.GetFileName(convention.Placed(folder, stem, name, Some(version)).ThrowIfFail().Path.To())]));
        });
    }
}
