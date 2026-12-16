using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

public sealed record GradeStack(int Grades, bool Sharpen) {
    public static IEnumerable<GradeStack> Cases
        => from count in new[] { 2, 6 }
           from sharpen in new[] { false, true }
           select new GradeStack(count, sharpen);

    internal int Passes => Sharpen ? 2 * Grades - 1 : 1;

    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"Grades={Grades},Passes={Passes}");

    internal PixelPass Graph {
        get {
            ColorTransform.Cdl correction = new(CdlStyle.FwdNoClamp, new(1.02f, 1f, 0.98f), new(0.01f), new(1.04f), 1.05f);
            ColorTransform.Affine balance = new(Matrix4x4.CreateScale(0.99f, 1f, 1.01f));
            ImageFilter.Convolution detail = new(3, 3, [0f, -0.1f, 0f, -0.1f, 1.4f, -0.1f, 0f, -0.1f, 0f], WrapMode.Clamp);
            PixelPass frame = new PixelPass.Frame();
            return toSeq(Range(0, Grades)).Fold(frame, (input, index) =>
                new PixelPass.Point(new PixelPass.Point(Sharpen && index > 0 ? new PixelPass.Filtered(input, detail) : input, balance), correction));
        }
    }
}

[BenchmarkCategory("Metal", "PassGraph")]
public class PassGraphBenchmarks {
    private PixelPass? _graph;

    [ParamsSource(typeof(GradeStack), nameof(GradeStack.Cases))]
    public GradeStack Stack { get; init; } = GradeStack.Cases.First();

    [GlobalSetup]
    public void Prepare() {
        _graph = Stack.Graph;
        Verify();
    }

    [Benchmark]
    public int CompileFrame()
        => new PassGraph(static source => throw new InvalidOperationException(source.ToString()), None)
            .Compiled(DigestValidator.Required(_graph), default, static _ => None).ThrowIfFail().Count;

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(CompileFrame), Stack.Passes + 1, CompileFrame());
}
