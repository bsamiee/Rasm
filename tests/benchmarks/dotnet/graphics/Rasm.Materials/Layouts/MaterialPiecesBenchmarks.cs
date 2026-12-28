using System.Numerics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry.Curves;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;

namespace Rasm.Materials.Benchmarks.Layouts;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Layouts", CpuCounterDiagnoser.ProcessCounters)]
public class MaterialPiecesBenchmarks {
    private const float Length = 0.225f;
    private const float Height = 0.075f;

    private MaterialLibrary? _library;
    private MaterialDesign? _design;
    private MaterialPieces? _last;
    private int _step;

    [Params(500, 5_000, 50_000)]
    public int Bricks { get; init; }

    private LayoutRequest Wall(float shift) {
        float courses = float.Round(float.Sqrt(Bricks), MidpointRounding.ToEven);
        return new() {
            Instance = MaterialInstance.Of(new LayoutWall {
                Origin = new Vector3(shift, 0f, 0f), High = new Vector3(float.Round(Bricks / courses, MidpointRounding.ToEven) * Length, courses * Height, 0.1f), Along = MaterialLanding.Joint,
            }),
        };
    }

    [GlobalSetup]
    public void Prepare() {
        _library = MaterialLibrary.Default.Run();
        _design = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded, _library).ThrowIfFail();
        Verify();
    }

    [Benchmark]
    public VectorPath Dragged() {
        _step = (_step + 1) % 200;
        _last = MaterialPieces.Of(DigestValidator.Required(_design), Wall(_step * 0.001f), _last).Run();
        return _last.Drawing();
    }

    [Benchmark]
    public MaterialOrder Ordered() => MaterialOrder.Of(DigestValidator.Required(_design), Wall(0f)).Run();

    [GlobalCleanup]
    public void Verify() {
        VectorPath drawing = Dragged();
        MaterialPieces listed = DigestValidator.Required(_last);
        DigestValidator.RequireFiniteInRange(nameof(Bricks), (double)listed.Pieces.Count / Bricks, 0.9, 1.2);
        DigestValidator.RequireEqual(nameof(Dragged), listed.Pieces.Count, drawing.Subpaths.Count);
        MaterialOrder order = Ordered();
        DigestValidator.RequireEqual(nameof(Ordered), MaterialPieces.Of(DigestValidator.Required(_design), Wall(0f)).Run().Pieces.Count, order.Laid.Sum(static laid => laid.Whole + laid.Cut));
    }
}
