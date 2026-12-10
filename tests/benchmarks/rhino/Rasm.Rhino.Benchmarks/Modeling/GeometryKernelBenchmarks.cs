using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Modeling;
using Rhino.Geometry.Intersect;

namespace Rasm.Rhino.Benchmarks.Modeling;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Modeling")]
public class GeometryKernelBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly Tolerances s_tolerances = Tolerances.Validated(0.001d, 0.01d, 0.001d).ThrowIfFail();

    private ImmutableArray<Brep> _boxesEasy = [];
    private ImmutableArray<Brep> _boxesHard = [];
    private ImmutableArray<Brep> _wavyBreps = [];
    private Mesh? _gridA40;
    private Mesh? _gridB40;
    private Mesh? _gridA100;
    private Mesh? _gridB100;
    private SubD? _subdBase;
    private ImmutableArray<BoundingBox> _rtreeBoxesEasy = [];
    private ImmutableArray<BoundingBox> _rtreeBoxesHard = [];
    private ImmutableArray<Sphere> _rtreeQueries = [];
    private NurbsCurve? _singleCurve;
    private ImmutableArray<double> _sortedParams = [];
    private ImmutableArray<NurbsCurve> _curvePool = [];
    private ImmutableArray<(int CurveIndex, double Parameter)> _shuffledQueries = [];

    [GlobalSetup]
    public void PrepareGeometry() {
        _boxesEasy = DeterministicFixtures.CreateBrepBoxes(4, cellSize: 10d, jitter: 4d, seed: 311u);
        _boxesHard = DeterministicFixtures.CreateBrepBoxes(24, cellSize: 10d, jitter: 5d, seed: 312u);
        _wavyBreps = DeterministicFixtures.CreateBrepSurfaces(12, uCount: 12, vCount: 12, extent: 20d, amplitude: 3d, seed: 313u);

        _gridA40 = DeterministicFixtures.CreateGridMesh(40, 40, extent: 60d, perturbation: 1.5d, seed: 314u);
        _gridB40 = DeterministicFixtures.CreateGridMesh(40, 40, extent: 60d, perturbation: 1.5d, seed: 315u);
        _gridB40.Translate(new Vector3d(1d, 1d, 0.25d));

        _gridA100 = DeterministicFixtures.CreateGridMesh(100, 100, extent: 60d, perturbation: 1.5d, seed: 316u);
        _gridB100 = DeterministicFixtures.CreateGridMesh(100, 100, extent: 60d, perturbation: 1.5d, seed: 317u);
        _gridB100.Translate(new Vector3d(1d, 1d, 0.25d));

        using Mesh boxMesh = Mesh.CreateFromBox(new BoundingBox(Point3d.Origin, new Point3d(10d, 10d, 10d)), 4, 4, 4);
        _subdBase = SubD.CreateFromMesh(boxMesh);

        _rtreeBoxesEasy = DeterministicFixtures.CreateBoundingBoxes(1_000, spread: 400d, minSize: 2d, maxSize: 20d, seed: 318u);
        _rtreeBoxesHard = DeterministicFixtures.CreateBoundingBoxes(10_000, spread: 400d, minSize: 2d, maxSize: 20d, seed: 319u);
        DeterministicLcg rng = new(320u);
        (_rtreeQueries, _) = rng.Generate(5_000, static (cursor, _) => {
            (Point3d center, DeterministicLcg s1) = cursor.NextPoint(400d);
            (double radius, DeterministicLcg s2) = s1.NextRange(5d, 25d);
            return (new Sphere(center, radius), s2);
        });

        _singleCurve = DeterministicFixtures.CreateNurbsCurve(controlPointCount: 200, degree: 3, span: 100d, seed: 321u);
        Interval domain = _singleCurve.Domain;
        _sortedParams = [.. toSeq(Range(0, 50_000)).Map(index => domain.ParameterAt((index + 0.5d) / 50_000d))];
        _curvePool = DeterministicFixtures.CreateNurbsCurves(1_000, controlPointCount: 200, degree: 3, span: 100d, seed: 322u);
        _shuffledQueries = DeterministicFixtures.CreateShuffledCurveQueries(_curvePool, 50_000, seed: 323u);

        DigestValidator.Require("Rhino.Modeling.BooleanUnion", BrepBooleanUnion(hard: false) > 0);
        DigestValidator.Require("Rhino.Modeling.MeshFromBrep", MeshFromBreps(quality: true) > MeshFromBreps(quality: false));
        DigestValidator.Require("Rhino.Modeling.SubD", SubDSubdivide(levels: 2) > SubDSubdivide(levels: 1));
        DigestValidator.Require("Rhino.Modeling.MeshIntersect", MeshMeshIntersection(hard: false) > 0);
        DigestValidator.Require("Rhino.Modeling.RTree", RTreeBuildAndSearch(hard: true) > RTreeBuildAndSearch(hard: false));
        DigestValidator.RequireFiniteInRange("Rhino.Modeling.CurveEval.Sorted", CurvePointAtCacheRegime(shuffled: false), -1e12d, 1e12d);
        DigestValidator.RequireFiniteInRange("Rhino.Modeling.CurveEval.Shuffled", CurvePointAtCacheRegime(shuffled: true), -1e12d, 1e12d);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        foreach (Brep brep in _boxesEasy) brep.Dispose();
        foreach (Brep brep in _boxesHard) brep.Dispose();
        foreach (Brep brep in _wavyBreps) brep.Dispose();
        _gridA40?.Dispose();
        _gridB40?.Dispose();
        _gridA100?.Dispose();
        _gridB100?.Dispose();
        _subdBase?.Dispose();
        _singleCurve?.Dispose();
        foreach (NurbsCurve curve in _curvePool) curve.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int BrepBooleanUnion(bool hard) {
        ImmutableArray<Brep> source = hard ? _boxesHard : _boxesEasy;
        Seq<Grouped<Brep, int>> united = RhinoBenchHost.Run(Booleans.Solid(s_tolerances, new Boolean<Brep>(SetOperation.Union, toSeq(source), []), manifoldOnly: false));
        int faces = 0;
        foreach (Grouped<Brep, int> group in united) {
            using Brep brep = group.Value;
            DigestValidator.Require("Rhino.Modeling.BooleanBrepValid", brep.IsValid);
            faces += brep.Faces.Count;
        }
        return faces;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int MeshFromBreps(bool quality) {
        MeshingParameters parameters = quality ? MeshingParameters.QualityRenderMesh : MeshingParameters.FastRenderMesh;
        int vertices = 0;
        foreach (Brep brep in _wavyBreps) {
            Mesh[]? meshes = Mesh.CreateFromBrep(brep, parameters);
            if (meshes is null)
                continue;
            foreach (Mesh mesh in meshes) {
                using (mesh)
                    vertices += mesh.Vertices.Count;
            }
        }
        return vertices;
    }

    [Benchmark]
    [Arguments(1)]
    [Arguments(2)]
    public int SubDSubdivide(int levels) {
        SubD source = Optional(_subdBase).ToFin(Error.New("SubD not initialized.")).ThrowIfFail();
        using SubD copy = (SubD)source.Duplicate();
        DigestValidator.Require("Rhino.Modeling.SubD.Subdivide", copy.Subdivide(levels));
        return copy.Faces.Count;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int MeshMeshIntersection(bool hard) {
        Mesh first = Optional(hard ? _gridA100 : _gridA40).ToFin(Error.New("Mesh A not initialized.")).ThrowIfFail();
        Mesh second = Optional(hard ? _gridB100 : _gridB40).ToFin(Error.New("Mesh B not initialized.")).ThrowIfFail();
        Polyline[]? intersections = Intersection.MeshMeshAccurate(first, second, s_tolerances.Absolute);
        return intersections?.Sum(static poly => poly.Count) ?? 0;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int RTreeBuildAndSearch(bool hard) {
        ImmutableArray<BoundingBox> boxes = hard ? _rtreeBoxesHard : _rtreeBoxesEasy;
        using RTree tree = new();
        for (int index = 0; index < boxes.Length; index++)
            _ = tree.Insert(boxes[index], index);
        int hits = 0;
        foreach (Sphere query in _rtreeQueries)
            _ = tree.Search(query, (_, _) => hits++);
        return hits;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double CurvePointAtCacheRegime(bool shuffled) {
        if (!shuffled) {
            NurbsCurve curve = Optional(_singleCurve).ToFin(Error.New("Single curve not initialized.")).ThrowIfFail();
            ReadOnlySpan<double> parameters = _sortedParams.AsSpan();
            double sum = 0d;
            for (int index = 0; index < parameters.Length; index++) {
                Point3d pt = curve.PointAt(parameters[index]);
                sum += pt.X + pt.Y + pt.Z;
            }
            return sum;
        }
        ReadOnlySpan<(int CurveIndex, double Parameter)> queries = _shuffledQueries.AsSpan();
        double coldSum = 0d;
        for (int index = 0; index < queries.Length; index++) {
            (int curveIndex, double t) = queries[index];
            Point3d pt = _curvePool[curveIndex].PointAt(t);
            coldSum += pt.X + pt.Y + pt.Z;
        }
        return coldSum;
    }
}
