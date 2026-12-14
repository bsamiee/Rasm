using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class TiffBenchmarks : ImageFileWriteBenchmarks {
    [Params(360, 1_080, 2_160)]
    public int Lines { get; init; }

    [ParamsSource(nameof(Depths))]
    public OutputDepth Depth { get; init; } = OutputDepth.UInt8;

    public static IEnumerable<OutputDepth> Depths() => [OutputDepth.UInt8, OutputDepth.UInt10, OutputDepth.UInt16, OutputDepth.Float32];

    private protected override ImageFile Built() => new ImageFile.Tiff(FilesFixtures.Frame(FilesFixtures.Extent(Lines), seed: 311u), Depth, ImageFile.ReadEncoding, Alpha: true);
}
