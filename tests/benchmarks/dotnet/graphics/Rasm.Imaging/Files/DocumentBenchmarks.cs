using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;

namespace Rasm.Imaging.Benchmarks.Files;

public class DocumentBenchmarks : ImageFileWriteBenchmarks {
    [Params(4, 16)]
    public int Layers { get; init; }

    [ParamsAllValues]
    public bool Masked { get; init; }

    private protected override ImageFile.Document Image {
        get {
            PixelExtent extent = PixelExtent.Reference;
            PixelContent.Colors content = new(AlphaConvention.Straight, ColorEncoding.Srgb);
            Seq<PixelFrame> plates = toSeq(Range(0, Layers)).Map(index => new PixelFrame(default, extent, extent, content,
                PixelSamples.Fill(PlateFixtures.CreateHdrPlate(extent.Width, extent.Height, DeterministicLcg.DefaultSeed + (uint)index)))).Strict();
            Seq<DocumentLayer> layers = plates.Map(DocumentLayer (plate, index) => new DocumentLayer.Raster(
                string.Create(CultureInfo.InvariantCulture, $"layer-{index:D2}"), plate, BlendingMode.Normal, Opacity: 1f, Visible: index is 0) {
                Mask = Masked && index > 0 ? Some(plates[index - 1]) : None,
            }).Strict();
            return ImageFile.Document.From(OutputDepth.UInt16, layers, (_, _) => IO.pure(plates[0])).Run();
        }
    }
}
