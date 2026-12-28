using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Booleans;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Booleans")]
public class SolidBooleanShapesBenchmarks {
    private const double Length = 600d;
    private const double Width = 300d;
    private const double Height = 250d;
    private const double Joint = 6d;
    private const double Shift = 2d;

    private RhinoBenchHost.Scope? _scope;
    private Seq<Operands<Brep>> _joints;
    private Partial<SolidBooleanShapes>? _cut;
    private int _place;

    [Params(45, 180)]
    public int Stones { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        int moved = Stones / 2;
        (_joints, _scope) = RhinoBenchHost.OpenSession(
            from stones in toSeq(Range(0, Stones)).MapM(static at => use(() => Brep.CreateFromBox(new BoundingBox(at * Length, 0d, 0d, (at + 1) * Length, Width, Height))))
            from joints in toSeq(Range(1, Stones - 1)).MapM(static at => use(() => Slab(at * Length)))
            from shifted in use(() => Slab(moved * Length + Shift))
            select Seq(new Operands<Brep>(stones, Some(joints)), new Operands<Brep>(stones, Some(joints.Map((joint, at) => at == moved - 1 ? shifted : joint).Strict()))),
            cancellationToken: Cancellation);
        _cut = DigestValidator.Required(_scope).Run(new SolidBoolean(SetOperation.Difference).Attempt(ModelGrid.Model, _joints[0]));
        Verify();
    }

    [Benchmark]
    public Partial<SolidBooleanShapes> Updated() {
        _place = 1 - _place;
        return _cut = DigestValidator.Required(_scope).Run(DigestValidator.Required(_cut).Made.Updated(ModelGrid.Model, _joints[_place]));
    }

    [IterationCleanup]
    public void Verify() {
        Partial<SolidBooleanShapes> cut = DigestValidator.Required(_cut);
        double section = Width * Height;
        DigestValidator.Require(nameof(Updated), cut.Refused.IsEmpty && cut.Made.Pieces.Count == Stones
            && toSeq(Range(0, Stones)).ForAll(at => {
                double length = Length - Joint / 2d * ((at > 0 ? 1 : 0) + (at < Stones - 1 ? 1 : 0))
                    + _place * Shift * (at == Stones / 2 - 1 ? 1d : at == Stones / 2 ? -1d : 0d);
                return cut.Made.From(at) is [var stone] && stone.IsSolid && double.Abs(stone.GetVolume() - length * section) <= length * section * 1e-6d;
            }));
    }

    [GlobalCleanup]
    public void Release() {
        using Partial<SolidBooleanShapes>? remaining = Interlocked.Exchange(ref _cut, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private static Brep Slab(double center) => Brep.CreateFromBox(new BoundingBox(center - Joint / 2d, -Joint, -Joint, center + Joint / 2d, Width + Joint, Height + Joint));
}
