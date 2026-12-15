using Darkroom.Output;
using Rasm.Data.Files;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OutputTests {

    // --- [TARGETS]

    [Fact]
    public void ChangingFileFormatKeepsASupportedDepthAndReplacesAnUnsupportedOne()
        => Assert.All(Seq<(OutputTarget Before, OutputTarget Kind, OutputTarget Retyped)>(
            (new OutputTarget.Tiff(OutputDepth.Float16, Alpha: true), new OutputTarget.Png(), new OutputTarget.Png(Alpha: true)),
            (new OutputTarget.Exr(OutputDepth.Float16, Alpha: true), new OutputTarget.Tiff(OutputDepth.UInt8), new OutputTarget.Tiff(OutputDepth.Float16, Alpha: true)),
            (new OutputTarget.Tiff(OutputDepth.UInt8, Alpha: true), new OutputTarget.Exr(OutputDepth.Float16), new OutputTarget.Exr(OutputDepth.Float16, Alpha: true)),
            (new OutputTarget.Tiff(OutputDepth.Float16, Alpha: true), new OutputTarget.Dng(), new OutputTarget.Dng())),
            static row => Assert.Equal(row.Retyped, row.Before.Retyped(row.Kind)));

    [Fact]
    public void NamingDuplicateExtensionsUsesTheOriginalTargetOrdinalNotTheDuplicateCount() {
        OutputCapture capture = OutputCapture.Default with {
            Targets = [
                new OutputTarget.Tiff(OutputDepth.UInt8),
                new OutputTarget.Png(),
                new OutputTarget.Layered(OutputDepth.UInt8),
                new OutputTarget.Exr(OutputDepth.Float16),
                new OutputTarget.Tiff(OutputDepth.UInt8),
                new OutputTarget.Png(),
            ],
        };
        Seq<Seq<NamePart>> ordinals = [[], [], [NamePart.Ordinal(3)], [], [NamePart.Ordinal(5)], [NamePart.Ordinal(6)]];

        Seq<(OutputTarget Target, Seq<NamePart> Parts)> parts = capture.Parts;

        Assert.Equal(capture.Targets, parts.Map(static part => part.Target));
        Assert.Equal(ordinals, parts.Map(static part => part.Parts));
    }

    // --- [REFERENCE_LIGHTING]

    [Fact]
    public void ReferenceDistributionsReproduceEachSeedAndVaryBetweenSeeds()
        => Assert.All(ReferenceDistribution.Items, static distribution => {
            Seq<ReferenceLighting> samples = toSeq(Enumerable.Range(0, 12).Select(distribution.Rolled)).Strict();

            Assert.Equal(samples, toSeq(Enumerable.Range(0, 12).Select(distribution.Rolled)).Strict());
            Assert.Equal(samples.Count, samples.Distinct().Count);
        });
}
