using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Rhino.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class SectionsBenchmarks {
    private const int Floors = 40;
    private const int Terrain = 120;
    private Brep? _tower;
    private SectionSubject? _subject;
    private Frames? _frames;
    private Mesh? _site;
    private MeshField? _field;
    private Seq<double> _levels = [];
    private ulong _expected;

    [Params(16, 256)]
    public int Planes { get; init; }

    [GlobalSetup(Target = nameof(Cut))]
    public void PrepareCut() {
        Seq<Curve> plates = ModelingFixtures.Floors(Floors);
        _tower = ProceduralFixtures.Required(Brep.CreateFromLoft(plates, Point3d.Unset, Point3d.Unset, LoftType.Straight, closed: false) switch {
            [var skin, ..] => skin.CapPlanarHoles(ModelingFixtures.Tolerances.Absolute),
            _ => null,
        });
        plates.Iter(static plate => plate.Dispose());
        _subject = SectionSubject.Shape.Of(_tower).ThrowIfFail();
        double step = (Floors - 1) * ModelingFixtures.Storey / (Planes + 1);
        _frames = new Frames.Linear(new Plane(new Point3d(0d, 0d, step), Vector3d.ZAxis), new Vector3d(0d, 0d, step), Planes);
        _expected = DigestValidator.RequireNonZeroDigest($"cut-{Planes}", Digest(Cut().Map(static section => section.Curves)));
    }

    [GlobalSetup(Target = nameof(Levels))]
    public void PrepareLevels() {
        Mesh site = DeterministicFixtures.CreateGridMesh(Terrain, Terrain, extent: 240d, perturbation: 0d, seed: 326u);
        _site = site;
        DigestValidator.Require($"levels-{Planes}-plan", site.TextureCoordinates.SetTextureCoordinates([.. site.Vertices.Select(static vertex => new Point2f(vertex.X, vertex.Y))]));
        Seq<double> elevations = toSeq(site.Vertices.Select(static vertex => Elevation(vertex))).Strict();
        _field = MeshField.Validated(site, elevations).ThrowIfFail();
        (double low, double high) = (elevations.Min(double.MaxValue), elevations.Max(double.MinValue));
        _levels = toSeq(Range(1, Planes)).Map(step => low + ((high - low) * step / (Planes + 1))).Strict();
        _expected = DigestValidator.RequireNonZeroDigest($"levels-{Planes}", Digest(Levels().Map(static contour => contour.Curves)));
    }

    [Benchmark]
    public Seq<Section> Cut() => RhinoBenchHost.Run(Sections.Cut(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_subject), ProceduralFixtures.Required(_frames), joinCurves: true));

    [Benchmark]
    public Seq<(double Level, Seq<Curve> Curves)> Levels() => RhinoBenchHost.Run(Sections.Levels(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_field), _levels));

    [GlobalCleanup(Target = nameof(Cut))]
    public void VerifyCut() {
        try {
            DigestValidator.RequireEqual($"cut-{Planes}", _expected, Digest(Cut().Map(static section => section.Curves)));
        } finally {
            _tower?.Dispose();
        }
    }

    [GlobalCleanup(Target = nameof(Levels))]
    public void VerifyLevels() {
        try {
            DigestValidator.RequireEqual($"levels-{Planes}", _expected, Digest(Levels().Map(static contour => contour.Curves)));
        } finally {
            _site?.Dispose();
        }
    }

    private static double Elevation(Point3f at) => (6d * double.Sin(at.X * 0.03d) * double.Cos(at.Y * 0.02d)) + (at.X * 0.05d) + (at.Y * 0.02d);

    private ulong Digest(Seq<Seq<Curve>> sections) {
        DigestValidator.Require($"sections-{Planes}", sections.Count == Planes && sections.ForAll(static curves => !curves.IsEmpty));
        return DigestValidator.HashSpan<double>([.. sections.Bind(static curves => curves).Map(static curve => {
            using (curve)
                return curve.GetLength();
        })]);
    }
}
