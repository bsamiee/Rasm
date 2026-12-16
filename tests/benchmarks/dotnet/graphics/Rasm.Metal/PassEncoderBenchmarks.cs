using BenchmarkDotNet.Attributes;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

[BenchmarkCategory("PassEncoder")]
public class PassEncoderBenchmarks : FramePassBenchmarks {
    [ParamsSource(typeof(GradeStack), nameof(GradeStack.Cases))]
    public GradeStack Stack { get; init; } = GradeStack.Cases.First();

    private protected override PixelPass Pass => Stack.Graph;
}
