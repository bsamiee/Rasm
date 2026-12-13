using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling", CpuCounterDiagnoser.ProcessCounters)]
public class FlatteningBenchmarks {
    private const double Panel = 1.5d;
    private const int Storeys = 4;
    private Brep? _facade;
    private Seq<Curve> _floors = [];
    private Seq<Point3d> _anchors = [];
    private RhinoDoc? _document;
    private Option<RhinoDoc> _previous;
    private ulong _expected;

    [Params(8, 64)]
    public int Folds { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            Seq<Point3d> corners = toSeq(Range(0, Folds + 1)).Map(static index => new Point3d(index * Panel, index % 2 * Panel * 0.4d, 0d)).Strict();
            using PolylineCurve profile = new(corners);
            using Extrusion? extrusion = Extrusion.Create(profile, Plane.WorldXY, Storeys * ModelingFixtures.Storey, cap: false);
            _facade = ProceduralFixtures.Required(ProceduralFixtures.Required(extrusion).ToBrep(splitKinkyFaces: true));
            _floors = toSeq(Range(1, Storeys - 1)).Map<Curve>(level => new PolylineCurve(corners.Map(corner => new Point3d(corner.X, corner.Y, level * ModelingFixtures.Storey)))).Strict();
            _anchors = corners.Zip(corners.Tail, static (start, end) => new Point3d((start.X + end.X) * 0.5d, (start.Y + end.Y) * 0.5d, Storeys * ModelingFixtures.Storey * 0.5d)).Strict();
            _previous = RhinoBenchHost.OnUiThread(static () => Optional(RhinoDoc.ActiveDoc));
            _document = RhinoBenchHost.OpenDocument();
            RhinoDoc opened = _document;
            RhinoBenchHost.OnUiThread(() => {
                opened.ModelAbsoluteTolerance = ModelingFixtures.Tolerances.Absolute;
                RhinoDoc.ActiveDoc = opened;
            });
            _expected = DigestValidator.RequireNonZeroDigest(string.Create(CultureInfo.InvariantCulture, $"{Folds} facade folds"), Digest(Unroll()));
        } catch {
            Released();
            throw;
        }
    }

    [Benchmark]
    public UnrollResult Unroll()
        => RhinoBenchHost.Run(Flattening.Unroll(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_facade), None, _floors, _anchors, []));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"{Folds} facade folds"), _expected, Digest(Unroll()));
        } finally {
            Released();
        }
    }

    private void Released() {
        try {
            Optional(_document).Iter(opened => {
                try {
                    RhinoBenchHost.OnUiThread(() => { RhinoDoc.ActiveDoc = _previous.ValueUnsafe(); });
                } finally {
                    _ = RhinoBenchHost.CloseDocument(opened);
                }
            });
        } finally {
            _facade?.Dispose();
            _floors.Iter(static floor => floor.Dispose());
        }
    }

    private ulong Digest(UnrollResult unrolled) {
        double area = unrolled.Flat.Fold(0d, static (sum, brep) => {
            using (brep)
                return sum + brep.GetArea();
        });
        double length = unrolled.Curves.Fold(0d, static (sum, carried) => {
            using (carried.Curve)
                return sum + carried.Curve.GetLength();
        });
        double run = Folds * double.Hypot(Panel, Panel * 0.4d);
        DigestValidator.Require(nameof(UnrollResult.Flat), double.Abs(area - (run * Storeys * ModelingFixtures.Storey)) <= area * 1e-6d && double.Abs(length - (run * (Storeys - 1))) <= length * 1e-6d);
        DigestValidator.Require(nameof(UnrollResult.Points), unrolled.Points.Count == Folds && unrolled.Curves.ForAll(static carried => carried.Source.IsSome));
        return DigestValidator.HashSpan([area, length, unrolled.Flat.Count]);
    }
}
