using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Drawings;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Drawings")]
public class SectionBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private IO<SectionShapes>? _section;
    private SectionShapes? _slices;
    private BoundingBox _box;
    private ulong _expected;

    [Params(16, 64, 256)]
    public int Planes { get; init; }

    [Params(32, 128)]
    public int Subdivisions { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(SceneSpec.CreateClosedMeshBoxes(1, Subdivisions, cellSize: 60d, perturbation: 0d).Map(static boxes => boxes[0]), (shell, cancellation) => {
            _box = shell.GetBoundingBox(accurate: true);
            Vector3d step = Vector3d.ZAxis * (_box.Diagonal.Z / (Planes + 1));
            FrameArray.Grid floors = new(new Plane(_box.Min + step, Vector3d.ZAxis), [(step, Planes)]);
            _section = new Section(floors).Run(ModelGrid.Model, [new DrawingSubject(shell)]);
            using SectionShapes probe = RhinoBenchHost.Run(_section, cancellation);
            _expected = Validate(probe);
        }, Cancellation).Scope;

    [Benchmark]
    public SectionShapes Cut() => _slices = DigestValidator.Required(_scope).Run(DigestValidator.Required(_section));

    [IterationCleanup]
    public void Verify() {
        using SectionShapes slices = DigestValidator.Required(Interlocked.Exchange(ref _slices, value: null));
        DigestValidator.RequireEqual(nameof(Cut), _expected, Validate(slices));
    }

    [GlobalCleanup]
    public void Release() {
        using SectionShapes? remaining = Interlocked.Exchange(ref _slices, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private ulong Validate(SectionShapes slices) {
        double tolerance = ModelGrid.Model.Absolute;
        double perimeter = 2d * (_box.Diagonal.X + _box.Diagonal.Y);
        DigestValidator.Require(nameof(Cut), slices.Cuts.Count == Planes && slices.Cuts.ForAll(row =>
            row.Profiles is [{ Curves: [var curve] }] && curve.IsClosed && double.Abs(curve.GetLength() - perimeter) <= tolerance));
        Seq<BoundingBox> bounds = slices.Cuts.Map(static row => row.Profiles[0].Curves[0].GetBoundingBox(accurate: true)).Strict();
        DigestValidator.Require(nameof(Cut), bounds.Index().All(entry => {
            double z = _box.Min.Z + (entry.Index + 1d) * _box.Diagonal.Z / (Planes + 1);
            return double.Abs(slices.Cuts[entry.Index].Station.Frame.OriginZ - z) <= tolerance
                && entry.Item.Min.DistanceTo(new Point3d(_box.Min.X, _box.Min.Y, z)) <= tolerance
                && entry.Item.Max.DistanceTo(new Point3d(_box.Max.X, _box.Max.Y, z)) <= tolerance;
        }));
        return DigestValidator.HashSpan(bounds.AsSpan());
    }
}
