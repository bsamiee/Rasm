using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RasterRegime {
    Png8 = 0,
    Png16 = 1,
    Jpeg420 = 2,
    Jpeg444 = 3,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class RasterCodecBenchmarks : ImageFileWriteBenchmarks {
    [Params(360, 1_080, 2_160)]
    public int Lines { get; init; }

    [ParamsAllValues]
    public RasterRegime Format { get; init; }

    private protected override ImageFile Built() => FilesFixtures.Raster(Format, FilesFixtures.Extent(Lines));
}
