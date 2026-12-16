using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

[BenchmarkCategory("Deformation")]
public class FlatteningBenchmarks {
    private const double Height = 14.4d;
    private FlatteningSubject? _facade;
    private IO<FlatShapes>? _unroll;
    private FlatShapes? _panels;
    private double _length;

    [Params(8, 32, 128, 512)]
    public int Folds { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<Point3d> corners = toSeq(new DeterministicLcg(323u).Generate(Folds + 1, static (rng, index) => {
            (double offset, DeterministicLcg next) = rng.NextRange(0.4d, 0.8d);
            return (new Point3d(index * 1.5d, int.IsEvenInteger(index) ? 0d : offset, 0d), next);
        }).Items);
        using PolylineCurve profile = new(corners);
        using Extrusion extrusion = DigestValidator.Required(Extrusion.Create(profile, Plane.WorldXY, Height, cap: false));
        _length = profile.GetLength();
        _facade = new FlatteningSubject(DigestValidator.Required(extrusion.ToBrep(splitKinkyFaces: true))) {
            Marks = corners.Zip(corners.Tail, static GeometryBase (start, end) =>
                new Point(new Line(start, end).PointAt(0.5d) + Vector3d.ZAxis * (Height / 2d))).Strict(),
        };
        _unroll = new Flattening.Unrolled { Explode = Some(0d) }.Run(ModelingFixtures.Tolerances, _facade);
    }

    [Benchmark]
    public FlatShapes Unroll() => _panels = RhinoBenchHost.Run(DigestValidator.Required(_unroll));

    [IterationCleanup]
    public void Verify() {
        using FlatShapes panels = DigestValidator.Required(_panels);
        double area = panels.Values.OfType<Brep>().Sum(static panel => panel.GetArea());
        DigestValidator.Require(nameof(Unroll), panels.Marks.Count == Folds && panels.Marks.ForAll(static mark => mark.Mark is Point)
            && double.Abs(area - _length * Height) <= _length * ModelingFixtures.Tolerances.Absolute);
    }

    [GlobalCleanup]
    public void Release() => Optional(_facade).Iter(static facade => facade.Marks.Add(facade.Source).Iter(static piece => piece.Dispose()));
}
