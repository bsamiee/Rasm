using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LutSpaceCase(string Name, LutSpace Space) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", "LutSpace")]
public class LutSpaceBenchmarks {
    private static readonly ColorEncoding s_display = new(Gamut.DisplayP3, Transfer.Gamma.Srgb);

    private ulong _first;
    private ColorTransform? _last;
    private int _grade;

    [Params(33, 65)]
    public int Edge { get; init; }

    [ParamsSource(nameof(Cases))]
    public LutSpaceCase Case { get; init; } = Cases().First();

    public static IEnumerable<LutSpaceCase> Cases() => [new("filmic", LutSpace.Filmic), new("linear", LutSpace.Of(new ColorEncoding(Gamut.Acescg, new Transfer.Linear())))];

    [GlobalSetup]
    public void Prepare() => _first = Lattice(Bake());

    [Benchmark]
    public ColorTransform Bake() {
        _last = PassEncoder.Bake(Case.Space, Edge, Graded(++_grade), Gamut.Acescg, s_display).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers(Case.Space.Into.Steps.IsEmpty ? 1 : 3);
        return _last;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.Require("Metal.Bake.GradeChangesLattice", _first != Lattice(ProceduralFixtures.Required(_last)));

    private static Func<PixelPass, PixelPass> Graded(int grade)
        => ColorTransform.Of([new ColorTransform.Cdl(CdlStyle.FwdNoClamp, new(1.06f + (0.0005f * grade), 1f, 0.95f), new(0.01f), new(1.04f), 1.08f), new ColorTransform.PbrNeutral()]) switch {
            var transform => lattice => new PixelPass.Point(lattice, transform),
        };

    private ulong Lattice(ColorTransform transform)
        => transform.Steps.OfType<ColorTransform.Cube>().Single().Lattice.Data switch {
            var samples when samples.Length == 3 * Edge * Edge * Edge && samples.ContainsAnyExcept(samples[0]) => DigestValidator.HashSpan(samples),
            _ => throw new InvalidDataException(string.Create(CultureInfo.InvariantCulture, $"Baked lattice holds no varying {Edge}^3 cube.")),
        };
}
