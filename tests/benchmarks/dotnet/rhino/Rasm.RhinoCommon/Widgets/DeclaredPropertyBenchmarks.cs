using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.Benchmarks.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Widgets")]
public class DeclaredPropertyBenchmarks {
    private static readonly UnitsAndTolerances s_units = UnitsAndTolerances.Validated(LengthUnit.Meters,
        Tolerances.Validated(0.001d, 0.01d, double.DegreesToRadians(1d)).ThrowIfFail(), DistanceDisplayMode.Decimal, 3).ThrowIfFail();
    private Seq<Point3d> _stations = [];
    private Seq<DeclaredProperty<Seq<Point3d>>> _properties = [];
    private Declarations<Seq<Point3d>>? _declared;
    private double[] _shown = [];

    [Params(16, 512)]
    public int Stations { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _stations = toSeq(Range(0, Stations)).Map(static index => {
            (double sin, double cos) = Math.SinCos(index);
            return new Point3d(index, cos, sin);
        }).Strict();
        _properties = Declare();
        Pool<double> values = new(rasm_rhino_display_pool.values);
        _declared = new Declarations<Seq<Point3d>>(_stations, new StateReading(s_units, held: false, refused: None), None, values, (_, _) => (uint)values.Rows.Length);
        _ = Marked(_declared.State);
        _shown = [.. values.Rows];
        Verify();
    }

    [Benchmark]
    public Seq<DeclaredProperty<Seq<Point3d>>> Declare()
        => Hosts.Declare(_stations, s_units, Marked);

    private static Widget Marked(WidgetState<Seq<Point3d>> state)
        => new(state.Items(static points => points, static (_, points) => points)
            .Map(static point => {
                Place place = point.Property(nameof(Point3d), Measure.Point, static held => held, static (_, moved) => moved);
                return new Part(new Primitive.Path(place, place + Vector3d.ZAxis));
            }).Strict());

    [Benchmark]
    public Seq<Point3d> Edit() => _properties[^1].With(2, 3.6d)(_stations).ThrowIfFail();

    [Benchmark]
    public double[] Drag() {
        Declarations<Seq<Point3d>> declared = ProceduralFixtures.Required(_declared);
        double[] moved = [.. _shown];
        moved[^1] = 3.6d;
        return declared.Read(declared.Stepped(moved, _shown, _shown)(_stations).ThrowIfFail(), moved);
    }

    [GlobalCleanup]
    public void Verify() {
        Seq<Point3d> changed = Edit();
        DigestValidator.Require(nameof(Edit), Declare().Count == Stations && changed.Init == _stations.Init
            && changed[^1] == new Point3d(_stations[^1].X, _stations[^1].Y, 3.6d));
        DigestValidator.Require(nameof(Drag), Drag().AsSpan().SequenceEqual([.. _shown[..^1], 3.6d]));
    }
}
