using System.Numerics;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Rhino.Document.Files;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OutputTests {

    // --- [TARGETS]

    [Fact]
    public void ChangingFileFormatKeepsASupportedDepthAndReplacesAnUnsupportedOne() =>
        Assert.All(Seq<(TargetFile File, OutputDepth Original, OutputDepth Replacement)>(
            (TargetFile.Png, OutputDepth.Float16, OutputDepth.UInt8),
            (TargetFile.Tiff, OutputDepth.UInt8, OutputDepth.UInt8),
            (TargetFile.Tiff, OutputDepth.Float16, OutputDepth.Float16),
            (TargetFile.Exr, OutputDepth.UInt8, OutputDepth.Float16),
            (TargetFile.Exr, OutputDepth.Float32, OutputDepth.Float32),
            (TargetFile.Dng, OutputDepth.Float16, OutputDepth.Float32),
            (TargetFile.Layered, OutputDepth.Float16, OutputDepth.UInt8),
            (TargetFile.Layered, OutputDepth.Float32, OutputDepth.Float32),
            (TargetFile.Jpeg, OutputDepth.Float32, OutputDepth.UInt8),
            (TargetFile.Bmp, OutputDepth.Float32, OutputDepth.UInt8),
            (TargetFile.Targa, OutputDepth.Float32, OutputDepth.UInt8)),
            static row => {
                OutputTarget before = OutputTarget.Default with {
                    Alpha = true, ColorDepth = row.Original, Codec = ExrCompression.Piz, Reader = Some(LayerReader.Blender), Position = true, Quality = 71,
                };
                Assert.Equal(before with { FileFormat = row.File, ColorDepth = row.Replacement }, before.Retyped(row.File));
            });

    [Fact]
    public void NamingDuplicateExtensionsUsesTheOriginalTargetOrdinalNotTheDuplicateCount() {
        OutputCapture capture = OutputCapture.Empty with {
            Targets = [
                OutputTarget.Default.Retyped(TargetFile.Tiff),
                OutputTarget.Default.Retyped(TargetFile.Png),
                OutputTarget.Default.Retyped(TargetFile.Layered),
                OutputTarget.Default.Retyped(TargetFile.Exr),
                OutputTarget.Default.Retyped(TargetFile.Tiff),
                OutputTarget.Default.Retyped(TargetFile.Png),
            ],
        };

        Seq<QueueOutput<Unit>> outputs = capture.Names([NamePart.Create("Atrium")]);

        Assert.Equal(["scene_Atrium_v009.tif", "scene_Atrium_v009.png", "scene_Atrium_v009_3.tif", "scene_Atrium_v009.exr", "scene_Atrium_v009_5.tif", "scene_Atrium_v009_6.png"],
            outputs.Map(static output => OutputConvention.Default.Compose(NamePart.Create("scene"), output.Name, Some(OutputVersion.Validated(9).ThrowIfFail()))), StringComparer.Ordinal);
        Assert.Equal(capture.Targets.ToArray(), outputs.Map(static output => output.Target).ToArray());
        Assert.All(outputs, static output => {
            Assert.IsType<OutputVersioning.Next>(output.Name.Version);
            Assert.True(output.Name.Number.IsNone);
        });
    }

    // --- [CHANNELS]

    [Fact]
    public void DepthExportPreservesDistanceAndAddsItsReciprocal() =>
        Assert.All(Seq<(LayerReader Target, string LayerName)>(
            (LayerReader.Blender, "Depth"),
            (LayerReader.NukeWorld, "z"),
            (LayerReader.NukeView, "z")),
            static row => {
                PixelPass input = new PixelPass.Frame();
                Seq<ExrLayer<PixelPass>> layers = SavedChannel.Distance.Layers("unused", input, row.Target, None);
                Assert.Equal(Seq(Some(row.LayerName), Some("InverseDepth")), layers.Map(static layer => layer.Name));
                Assert.All(layers, static layer => Assert.Equal(ExrChannels.Z, layer.Channels));
                Assert.Same(input, layers[0].Pixels);
                PixelPass.Positional reciprocal = Assert.IsType<PixelPass.Positional>(layers[1].Pixels);
                Assert.Same(input, reciprocal.Input);
                Assert.IsType<PositionalOperation.Reciprocal>(reciprocal.Operation);
            });

    [Fact]
    public void AssociatedWireframePixelsAreConvertedToStraightAlphaBeforeExport() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        float[] pixels = [0.2f, 0.1f, 0.05f, 0.25f, 0.4f, 0.3f, 0.2f, 0.5f];
        PixelFrame frame = new(default, extent, extent, block => pixels.AsSpan().CopyTo(block));

        PixelPass.Positional straight = Assert.IsType<PixelPass.Positional>(SavedChannel.WireframeCurves.Plane(frame));
        Assert.IsType<PositionalOperation.Unpremultiply>(straight.Operation);
        Assert.Equal(frame, Assert.IsType<ImageSource.Frame>(Assert.IsType<PixelPass.Data>(straight.Input).Source).Data);
    }

    // --- [REFERENCE_LIGHTING]

    [Fact]
    public void ReferenceDistributionsReproduceEachSeedAndVaryBetweenSeeds() =>
        Assert.All(ReferenceDistribution.Items, static distribution => {
            Seq<ReferenceLighting> samples = toSeq(Enumerable.Range(0, 12).Select(distribution.Rolled)).Strict();

            Assert.Equal(samples, toSeq(Enumerable.Range(0, 12).Select(distribution.Rolled)).Strict());
            Assert.Equal(samples.Count, samples.Distinct().Count);
        });
}
