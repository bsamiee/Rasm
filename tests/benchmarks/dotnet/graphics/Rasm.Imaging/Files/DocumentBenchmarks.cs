using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class DocumentBenchmarks : ImageFileWriteBenchmarks {
    private const int Plates = 4;

    [Params(4, 32)]
    public int Layers { get; init; }

    [ParamsAllValues]
    public bool Masked { get; init; }

    private protected override ImageFile Built() {
        PixelExtent extent = PixelExtent.Validated(1_024, 768).ThrowIfFail();
        Seq<PixelFrame> plates = toSeq(Range(0, Plates)).Map(index => FilesFixtures.Frame(extent, (uint)(321 + index), ColorEncoding.Srgb)).Strict();
        Seq<DocumentLayer> layers = toSeq(Range(0, Layers)).Map(DocumentLayer (index) => new DocumentLayer.Raster(
            string.Create(CultureInfo.InvariantCulture, $"layer-{index}"), plates[index % Plates], BlendingMode.Items[index % BlendingMode.Items.Count], Opacity: 1f, Visible: true) {
            Mask = Masked ? Some(plates[(index + 1) % Plates]) : None,
        }).Strict();
        return ImageFile.Document.From(OutputDepth.UInt16, layers, (_, _) => IO.pure(plates[0])).Run();
    }
}
