using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling", CpuCounterDiagnoser.ProcessCounters)]
public class FlatteningBenchmarks {
    private const double Panel = 1.5d;
    private const int Storeys = 4;
    private FlatteningSubject? _facade;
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
            _facade = new FlatteningSubject(ProceduralFixtures.Required(ProceduralFixtures.Required(extrusion).ToBrep(splitKinkyFaces: true))) {
                Marks = [
                    .. toSeq(Range(1, Storeys - 1)).Map<GeometryBase>(level => new PolylineCurve(corners.Map(corner => new Point3d(corner.X, corner.Y, level * ModelingFixtures.Storey)))),
                    .. corners.Zip(corners.Tail, static (start, end) => new Point(new Point3d((start.X + end.X) * 0.5d, (start.Y + end.Y) * 0.5d, Storeys * ModelingFixtures.Storey * 0.5d))),
                ],
            };
            _previous = RhinoBenchHost.OnMainThread(static () => Optional(RhinoDoc.ActiveDoc));
            _document = RhinoBenchHost.OpenDocument();
            RhinoDoc opened = _document;
            RhinoBenchHost.OnMainThread(() => {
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
    public FlatShapes Unroll() => RhinoBenchHost.Run(new Flattening.Unrolled().Run(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_facade)));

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
                    RhinoBenchHost.OnMainThread(() => { RhinoDoc.ActiveDoc = _previous.ValueUnsafe(); });
                } finally {
                    _ = RhinoBenchHost.CloseDocument(opened);
                }
            });
        } finally {
            Optional(_facade).Iter(static facade => facade.Marks.Add(facade.Source).Iter(static piece => piece.Dispose()));
        }
    }

    private ulong Digest(FlatShapes unrolled) {
        using FlatShapes held = unrolled;
        Seq<(GeometryBase Mark, Option<int> Source)> curves = held.Marks.Filter(static mark => mark.Mark is Curve).Strict();
        double area = held.Values.Sum(static value => value is Brep brep ? brep.GetArea() : 0d);
        double length = curves.Sum(static mark => mark.Mark is Curve curve ? curve.GetLength() : 0d);
        double run = Folds * double.Hypot(Panel, Panel * 0.4d);
        DigestValidator.Require(nameof(FlatShapes.Values), double.Abs(area - run * Storeys * ModelingFixtures.Storey) <= area * 1e-6d && double.Abs(length - run * (Storeys - 1)) <= length * 1e-6d);
        DigestValidator.Require(nameof(FlatShapes.Marks), held.Marks.Filter(static mark => mark.Mark is Point).Count == Folds && curves.ForAll(static mark => mark.Source.IsSome));
        return DigestValidator.HashSpan([area, length, held.Values.Count]);
    }
}
