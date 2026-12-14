using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class TiffBenchmarks : ImageFileWriteBenchmarks {
    [Params(1_080, 4_320)]
    public int Lines { get; init; }

    [ParamsSource(nameof(Depths))]
    public OutputDepth Depth { get; init; } = OutputDepth.UInt8;

    public static IEnumerable<OutputDepth> Depths() => [OutputDepth.UInt8, OutputDepth.UInt10, OutputDepth.UInt16, OutputDepth.Float32];

    private protected override ImageFile Built() => new ImageFile.Tiff(FilesFixtures.Frame(FilesFixtures.Extent(Lines), seed: 311u, ColorEncoding.Srgb), Depth, Alpha: true);
}
