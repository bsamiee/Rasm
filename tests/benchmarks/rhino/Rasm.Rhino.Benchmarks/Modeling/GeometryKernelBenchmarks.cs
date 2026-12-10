using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Modeling;
using Rasm.Rhino.Modeling.Intersections;
using Rasm.Rhino.Modeling.Meshes;
using Rhino.Geometry.MeshRefinements;

namespace Rasm.Rhino.Benchmarks.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshingQuality {
    Fast = 0,
    Quality = 1,
}

public enum MeshGrid {
    Grid40 = 0,
    Grid100 = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Modeling")]
public class GeometryKernelBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly Tolerances s_tolerances = Tolerances.Validated(0.001d, 0.01d, 0.001d).ThrowIfFail();

    private ImmutableArray<Brep> _boxes4 = [];
    private ImmutableArray<Brep> _boxes32 = [];
    private ImmutableArray<Brep> _wavyBreps = [];
    private Mesh? _gridA40;
    private Mesh? _gridB40;
    private Mesh? _gridA100;
    private Mesh? _gridB100;
    private SubD? _subdBase;
    private ImmutableArray<Curve> _sections = [];
    private LineCurve? _rail;

    [GlobalSetup]
    public void PrepareGeometry() {
        _boxes4 = OverlappingBoxes(4, seed: 311u);
        _boxes32 = OverlappingBoxes(32, seed: 312u);
        _wavyBreps = DeterministicFixtures.CreateBrepSurfaces(12, uCount: 12, vCount: 12, extent: 20d, amplitude: 3d, seed: 313u);

        _gridA40 = DeterministicFixtures.CreateGridMesh(40, 40, extent: 60d, perturbation: 1.5d, seed: 314u);
        _gridB40 = DeterministicFixtures.CreateGridMesh(40, 40, extent: 60d, perturbation: 1.5d, seed: 315u);
        ProceduralFixtures.Required(_gridB40).Translate(new Vector3d(1d, 1d, 0.25d));

        _gridA100 = DeterministicFixtures.CreateGridMesh(100, 100, extent: 60d, perturbation: 1.5d, seed: 316u);
        _gridB100 = DeterministicFixtures.CreateGridMesh(100, 100, extent: 60d, perturbation: 1.5d, seed: 317u);
        ProceduralFixtures.Required(_gridB100).Translate(new Vector3d(1d, 1d, 0.25d));

        using Mesh boxMesh = Mesh.CreateFromBox(new BoundingBox(Point3d.Origin, new Point3d(10d, 10d, 10d)), 4, 4, 4);
        _subdBase = SubD.CreateFromMesh(boxMesh);
        _sections = [.. Range(0, 32).Select(static index => new Circle(new Plane(new Point3d(0d, 0d, index * 2d), Vector3d.ZAxis), 4d + double.Sin(index * 0.4d)).ToNurbsCurve())];
        _rail = new LineCurve(Point3d.Origin, new Point3d(0d, 0d, 80d)) { Domain = new Interval(0d, 1d) };

        foreach (int count in new[] { 4, 32 }) {
            Seq<Grouped<Brep, int>> united = Union(count);
            try {
                DigestValidator.RequireEqual("Rhino.Modeling.BooleanUnionConnected", 1, united.Count);
                Grouped<Brep, int> group = united[0];
                DigestValidator.Require("Rhino.Modeling.BooleanUnionSolid", group.Value.IsValid && group.Value.IsSolid);
                DigestValidator.RequireEqual("Rhino.Modeling.BooleanUnionInputCoverage", count, group.From.Distinct().Count);
            } finally {
                united.Iter(static group => group.Value.Dispose());
            }
        }

        DigestValidator.Require("Rhino.Modeling.MeshFromBrep", SdkMeshFromBreps(MeshingQuality.Quality) > SdkMeshFromBreps(MeshingQuality.Fast));
        DigestValidator.Require("Rhino.Modeling.SubD", SdkSubDSubdivide(2) > SdkSubDSubdivide(1));
        DigestValidator.Require("Rhino.Modeling.Refinement", RefineMesh(MeshGrid.Grid100) > RefineMesh(MeshGrid.Grid40));
        DigestValidator.RequireEqual("Rhino.Modeling.SubDChains4", 4, SubDEdgeChains(4));
        DigestValidator.RequireEqual("Rhino.Modeling.SubDChains32", 32, SubDEdgeChains(32));
        DigestValidator.Require("Rhino.Modeling.MeshIntersect", MeshMeshIntersection(MeshGrid.Grid40) > 0 && MeshMeshIntersection(MeshGrid.Grid100) > 0);
        foreach (int count in new[] { 4, 32 }) {
            Seq<Brep> lofted = Lofted(count);
            Seq<Brep> swept = Swept(count);
            try {
                BoundingBox loftBounds = lofted.Fold(BoundingBox.Empty, static (box, brep) => BoundingBox.Union(box, brep.GetBoundingBox(accurate: true)));
                DigestValidator.Require("Rhino.Modeling.LoftExtent", loftBounds.IsValid && double.Abs(loftBounds.Min.Z) <= 0.01d && double.Abs(loftBounds.Max.Z - ((count - 1) * 2d)) <= 0.01d);

                BoundingBox sweepBounds = swept.Fold(BoundingBox.Empty, static (box, brep) => BoundingBox.Union(box, brep.GetBoundingBox(accurate: true)));
                DigestValidator.Require("Rhino.Modeling.SweepExtent", sweepBounds.IsValid && double.Abs(sweepBounds.Min.Z) <= 0.01d && double.Abs(sweepBounds.Max.Z - 80d) <= 0.01d);
                DigestValidator.Require("Rhino.Modeling.SweepSolid", swept.Count > 0 && swept.ForAll(static brep => brep.IsSolid));
            } finally {
                lofted.Iter(static brep => brep.Dispose());
                swept.Iter(static brep => brep.Dispose());
            }
        }
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        foreach (Brep brep in _boxes4) brep.Dispose();
        foreach (Brep brep in _boxes32) brep.Dispose();
        foreach (Brep brep in _wavyBreps) brep.Dispose();
        _gridA40?.Dispose();
        _gridB40?.Dispose();
        _gridA100?.Dispose();
        _gridB100?.Dispose();
        _subdBase?.Dispose();
        _rail?.Dispose();
        foreach (Curve section in _sections) section.Dispose();
    }

    private static ImmutableArray<Brep> OverlappingBoxes(int count, uint seed) {
        const double Cell = 10d;
        const double Pitch = Cell * 0.75d;
        int columns = (int)double.Ceiling(double.Sqrt(count));
        return new DeterministicLcg(seed).Generate(count, (rng, index) => {
            (Vector3d offset, DeterministicLcg next) = rng.NextVector(0.4d);
            Point3d min = new Point3d(index % columns * Pitch, index / columns * Pitch, 0d) + offset;
            Point3d max = min + new Vector3d(Cell, Cell, Cell);
            return (Brep.CreateFromBox(new BoundingBox(min, max)), next);
        }).Items;
    }

    private Seq<Grouped<Brep, int>> Union(int count) =>
        RhinoBenchHost.Run(Booleans.Solid(s_tolerances, new Boolean<Brep>(SetOperation.Union, toSeq(count switch {
            4 => _boxes4,
            32 => _boxes32,
            _ => throw new ArgumentOutOfRangeException(nameof(count)),
        }), []), manifoldOnly: true));

    private (Mesh A, Mesh B) Grid(MeshGrid grid) => grid switch {
        MeshGrid.Grid40 => (ProceduralFixtures.Required(_gridA40), ProceduralFixtures.Required(_gridB40)),
        MeshGrid.Grid100 => (ProceduralFixtures.Required(_gridA100), ProceduralFixtures.Required(_gridB100)),
    };

    private static int CountFaces(Seq<Brep> breps) =>
        breps.Fold(0, static (count, brep) => {
            using (brep)
                return count + brep.Faces.Count;
        });

    private Seq<Brep> Lofted(int sections) =>
        RhinoBenchHost.Run(new Loft(toSeq(_sections.Take(sections))).ToBreps(s_tolerances));

    private Seq<Brep> Swept(int stations) {
        SweepDefinition sweep = new SweepDefinition.Pipe(ProceduralFixtures.Required(_rail), new Law.Function(static t => 3d + (0.5d * double.Sin(t * double.Tau * 2d))), new Spacing.Count(stations)) {
            Cap = PipeCapMode.Flat,
        };
        return RhinoBenchHost.Run(sweep.ToBreps(s_tolerances));
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(4)]
    [Arguments(32)]
    public int BrepBooleanUnion(int boxCount) =>
        CountFaces(Union(boxCount).Map(static group => group.Value));

    [Benchmark]
    [Arguments(MeshingQuality.Fast)]
    [Arguments(MeshingQuality.Quality)]
    public int SdkMeshFromBreps(MeshingQuality quality) {
        using MeshingParameters parameters = quality switch {
            MeshingQuality.Fast => MeshingParameters.FastRenderMesh,
            MeshingQuality.Quality => MeshingParameters.QualityRenderMesh,
        };
        return (from brep in _wavyBreps
                from mesh in Mesh.CreateFromBrep(brep, parameters) ?? throw new InvalidDataException("Rhino mesh creation failed.")
                select mesh).Sum(static mesh => {
                    using (mesh)
                        return mesh.Vertices.Count;
                });
    }

    [Benchmark]
    [Arguments(1)]
    [Arguments(2)]
    public int SdkSubDSubdivide(int levels) {
        using SubD copy = (SubD)ProceduralFixtures.Required(_subdBase).Duplicate();
        return copy.Subdivide(levels)
            ? copy.Faces.Count
            : throw new InvalidDataException("Rhino SubD subdivision failed.");
    }

    [Benchmark]
    [Arguments(MeshGrid.Grid40)]
    [Arguments(MeshGrid.Grid100)]
    public int RefineMesh(MeshGrid grid) {
        using Mesh refined = RhinoBenchHost.Run(MeshConstruction.Refine(Grid(grid).A, new Refinement.CatmullClark(), 1, CreaseEdges.NakedFixed));
        return refined.Faces.Count;
    }

    [Benchmark]
    [Arguments(4)]
    [Arguments(32)]
    public int SubDEdgeChains(int edges) {
        Seq<uint> ids = toSeq(ProceduralFixtures.Required(_subdBase).Edges.Take(edges).Select(static edge => edge.Id));
        Seq<SubDChain> chains = RhinoBenchHost.Run(SubDs.Chains(ProceduralFixtures.Required(_subdBase), new ChainSeed.Sorted(ids)));
        return chains.Fold(0, static (count, chain) => {
            chain.Curve.Iter(static curve => curve.Dispose());
            chain.LoftCurve.Iter(static curve => curve.Dispose());
            return count + chain.Edges.Count;
        });
    }

    [Benchmark]
    [Arguments(MeshGrid.Grid40)]
    [Arguments(MeshGrid.Grid100)]
    public int MeshMeshIntersection(MeshGrid grid) {
        (Mesh first, Mesh second) = Grid(grid);
        MeshCrossings crossings = RhinoBenchHost.Run(MeshIntersections.MeshMesh(s_tolerances, new Sets<Mesh>.Between([first], [second]), overlaps: false, overlapMesh: false, progress: None));
        crossings.OverlapMesh.Iter(static mesh => mesh.Dispose());
        return crossings.Polylines.Sum(static poly => poly.Count);
    }

    [Benchmark]
    [Arguments(4)]
    [Arguments(32)]
    public int LoftSections(int sections) => CountFaces(Lofted(sections));

    [Benchmark]
    [Arguments(4)]
    [Arguments(32)]
    public int SweepSections(int stations) => CountFaces(Swept(stations));
}

[BenchmarkCategory("Rhino", "Modeling")]
public class SpatialKernelBenchmarks {

    // --- [FIXTURES]

    private readonly EventHandler<RTreeEventArgs> _countHit;
    private int _hits;
    private ImmutableArray<BoundingBox> _boxes = [];
    private ImmutableArray<Sphere> _queries = [];
    private Seq<BoundingBox> _searchBoxes;
    private Seq<SearchRegion> _searchQueries;

    public SpatialKernelBenchmarks() => _countHit = CountHit;

    [Params(1_000, 10_000)]
    public int BoxCount { get; init; }

    [GlobalSetup]
    public void PrepareSearch() {
        _boxes = DeterministicFixtures.CreateBoundingBoxes(BoxCount, spread: 400d, minSize: 2d, maxSize: 20d, seed: 318u);
        _queries = new DeterministicLcg(320u).Generate(5_000, static (rng, _) => {
            (Point3d center, DeterministicLcg s1) = rng.NextPoint(400d);
            (double radius, DeterministicLcg s2) = s1.NextRange(5d, 25d);
            return (new Sphere(center, radius), s2);
        }).Items;
        _searchBoxes = toSeq(_boxes);
        _searchQueries = toSeq(_queries).Map(static query => (SearchRegion)query).Strict();

        int hits = SdkRTreeBuildAndSearch();
        DigestValidator.Require("Rhino.Modeling.RTreeNonEmpty", hits > 0);
        DigestValidator.RequireEqual("Rhino.Modeling.RTreeProductionParity", hits, SearchBoundingBoxes());
    }

    private void CountHit(object? sender, RTreeEventArgs args) => _hits++;

    // --- [BENCHMARKS]

    [Benchmark]
    public int SdkRTreeBuildAndSearch() {
        using RTree tree = new();
        for (int index = 0; index < _boxes.Length; index++)
            if (!tree.Insert(_boxes[index], index))
                throw new InvalidDataException("RTree insert failed.");
        _hits = 0;
        foreach (Sphere query in _queries)
            if (!tree.Search(query, _countHit))
                throw new InvalidDataException("RTree search failed.");
        return _hits;
    }

    [Benchmark]
    public int SearchBoundingBoxes() =>
        RhinoBenchHost.Run(Search.Within(_searchBoxes, _searchQueries)).Sum(static found => found.Count);
}

[BenchmarkCategory("Rhino", "Modeling")]
public class CurveCacheBenchmarks : IDisposable {

    // --- [FIXTURES]

    private const int QueryCount = 100_000;
    private NurbsCurve? _singleCurve;
    private ImmutableArray<double> _sortedParams = [];
    private ImmutableArray<NurbsCurve> _curvePool = [];
    private ImmutableArray<(int CurveIndex, double Parameter)> _shuffledQueries = [];
    private ImmutableArray<Point3d> _nearestQueries = [];

    [GlobalSetup]
    public void PrepareCurves() {
        _singleCurve = DeterministicFixtures.CreateNurbsCurve(controlPointCount: 200, degree: 3, span: 100d, seed: 321u);
        Interval domain = ProceduralFixtures.Required(_singleCurve).Domain;
        _sortedParams = [.. Range(0, QueryCount).Select(index => domain.ParameterAt((index + 0.5d) / QueryCount))];
        _curvePool = DeterministicFixtures.CreateNurbsCurves(1_000, controlPointCount: 200, degree: 3, span: 100d, seed: 322u);
        _shuffledQueries = DeterministicFixtures.CreateShuffledCurveQueries(_curvePool, QueryCount, seed: 323u);
        _nearestQueries = [.. Range(0, 1_000).Select(index => ProceduralFixtures.Required(_singleCurve).PointAt(domain.ParameterAt((index + 0.5d) / 1_000d)) + new Vector3d(0d, 0d, 0.5d))];

        double sorted = CurvePointAtSorted();
        double shuffled = CurvePointAtShuffled();
        DigestValidator.RequireFiniteInRange("Rhino.Modeling.CurveEval.Sorted", sorted, -1e12d, 1e12d);
        DigestValidator.RequireFiniteInRange("Rhino.Modeling.CurveEval.Shuffled", shuffled, -1e12d, 1e12d);
        DigestValidator.Require("Rhino.Modeling.CurveEval.WorkingSet", sorted != shuffled);
        double expected = _nearestQueries.Sum(query => ProceduralFixtures.Required(_singleCurve).ClosestPoint(query, out double t)
            ? query.DistanceTo(ProceduralFixtures.Required(_singleCurve).PointAt(t))
            : throw new InvalidDataException("Rhino closest-point oracle failed."));
        DigestValidator.RequireFiniteInRange("Rhino.Modeling.ClosestOnCurve", expected, double.Epsilon, 500.001d);
        DigestValidator.RequireEqual("Rhino.Modeling.ClosestPointParity", expected, ClosestOnCurve(1_000));
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _singleCurve?.Dispose();
        foreach (NurbsCurve curve in _curvePool) curve.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    public double CurvePointAtSorted() {
        NurbsCurve curve = ProceduralFixtures.Required(_singleCurve);
        double sum = 0d;
        foreach (double t in _sortedParams.AsSpan()) {
            Point3d point = curve.PointAt(t);
            sum += point.X + point.Y + point.Z;
        }
        return sum;
    }

    [Benchmark]
    public double CurvePointAtShuffled() {
        double sum = 0d;
        foreach ((int curveIndex, double t) in _shuffledQueries.AsSpan()) {
            Point3d point = _curvePool[curveIndex].PointAt(t);
            sum += point.X + point.Y + point.Z;
        }
        return sum;
    }

    [Benchmark]
    [Arguments(100)]
    [Arguments(1_000)]
    public double ClosestOnCurve(int queries) =>
        _nearestQueries.Take(queries).Sum(query => Proximity.Nearest(ProceduralFixtures.Required(_singleCurve), query, None).ThrowIfFail()
            .Match(Some: found => query.DistanceTo(found.Point), None: static () => throw new InvalidDataException("Closest point missing.")));
}
