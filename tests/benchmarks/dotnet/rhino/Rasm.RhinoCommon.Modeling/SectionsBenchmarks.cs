using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class SectionsBenchmarks {
    private const int Floors = 40;
    private const int Terrain = 120;
    private Brep? _tower;
    private SectionSubject? _subject;
    private FrameArray? _frames;
    private Mesh? _site;
    private MeshField? _field;
    private Seq<double> _levels = [];
    private ulong _expected;

    [Params(16, 256)]
    public int Planes { get; init; }

    [GlobalSetup(Target = nameof(Cut))]
    public void PrepareCut() {
        Seq<Curve> plates = ModelingFixtures.Floors(Floors);
        try {
            Seq<Brep> skins = Conversions.Rows(Brep.CreateFromLoft(plates, Point3d.Unset, Point3d.Unset, LoftType.Straight, closed: false));
            try {
                Brep skin = skins.Head.IfNone(static () => throw new InvalidDataException("Rhino could not loft the tower's floor plates."));
                _tower = ProceduralFixtures.Required(skin.CapPlanarHoles(ModelingFixtures.Tolerances.Absolute));
            } finally {
                skins.Iter(static skin => skin.Dispose());
            }
        } finally {
            plates.Iter(static plate => plate.Dispose());
        }

        _subject = new SectionSubject.Shape(_tower);
        double step = (Floors - 1) * ModelingFixtures.Storey / (Planes + 1);
        _frames = new FrameArray.Linear(new Plane(new Point3d(0d, 0d, step), Vector3d.ZAxis), new Vector3d(0d, 0d, step), Planes);
        _expected = DigestValidator.RequireNonZeroDigest(string.Create(CultureInfo.InvariantCulture, $"{Planes} cut planes"), Cut());
    }

    [GlobalSetup(Target = nameof(Levels))]
    public void PrepareLevels() {
        Mesh site = DeterministicFixtures.CreateGridMesh(Terrain, Terrain, extent: 240d, perturbation: 0d, seed: 326u);
        _site = site;
        Seq<double> elevations = toSeq(site.Vertices.Select(static at => 6d * double.Sin(at.X * 0.03d) * double.Cos(at.Y * 0.02d) + at.X * 0.05d + at.Y * 0.02d)).Strict();
        _field = MeshField.Validated(site, MeshVertexSpace.Vertex, elevations).ThrowIfFail();
        (double low, double high) = (elevations.Min(double.MaxValue), elevations.Max(double.MinValue));
        _levels = toSeq(Range(1, Planes)).Map(step => low + (high - low) * step / (Planes + 1)).Strict();
        _expected = DigestValidator.RequireNonZeroDigest(string.Create(CultureInfo.InvariantCulture, $"{Planes} contour levels"), Levels());
    }

    [Benchmark]
    public ulong Cut()
        => Digest(RhinoBenchHost.Run(new Section(ProceduralFixtures.Required(_frames)).Run(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_subject)))
            .Cuts.Map(static cut => cut.Curves));

    [Benchmark]
    public ulong Levels()
        => Digest(RhinoBenchHost.Run(ProceduralFixtures.Required(_field).Levels(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_site), _levels))
            .Map(static contour => contour.Curves));

    [GlobalCleanup(Target = nameof(Cut))]
    public void VerifyCut() {
        try {
            DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"{Planes} cut planes"), _expected, Cut());
        } finally {
            _tower?.Dispose();
        }
    }

    [GlobalCleanup(Target = nameof(Levels))]
    public void VerifyLevels() {
        try {
            DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"{Planes} contour levels"), _expected, Levels());
        } finally {
            _site?.Dispose();
        }
    }

    private ulong Digest(Seq<Seq<Curve>> sections) {
        try {
            DigestValidator.Require(nameof(Planes), sections.Count == Planes && sections.ForAll(static curves => !curves.IsEmpty));
            return DigestValidator.HashSpan([.. sections.Bind(static curves => curves).Map(static curve => curve.GetLength())]);
        } finally {
            sections.Iter(static curves => curves.Iter(static curve => curve.Dispose()));
        }
    }
}
