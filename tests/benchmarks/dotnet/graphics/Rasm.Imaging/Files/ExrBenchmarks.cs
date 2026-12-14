using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ExrCase(ExrCompression Codec, OutputDepth Depth, int Aovs) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Codec.Key}-{Depth.Key}-{Aovs}aov");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class ExrBenchmarks : ImageFileWriteBenchmarks {
    [Params(360, 2_160)]
    public int Lines { get; init; }

    [ParamsSource(nameof(Cases))]
    public ExrCase Case { get; init; } = Cases().First();

    public static IEnumerable<ExrCase> Cases()
        => from aovs in Seq(1, 5)
           from codec in Seq((ExrCompression.Zip, OutputDepth.Float16), (ExrCompression.Piz, OutputDepth.Float16), (ExrCompression.Pxr24, OutputDepth.Float32), (ExrCompression.B44A, OutputDepth.Float16), (ExrCompression.Htj2k32, OutputDepth.Float16))
           select new ExrCase(codec.Item1, codec.Item2, aovs);

    private protected override ImageFile Built()
        => new ImageFile.Exr(FilesFixtures.Render(FilesFixtures.Extent(Lines), Case.Aovs), Case.Depth, Case.Codec, Gamut.Acescg, Multipart: false);
}
