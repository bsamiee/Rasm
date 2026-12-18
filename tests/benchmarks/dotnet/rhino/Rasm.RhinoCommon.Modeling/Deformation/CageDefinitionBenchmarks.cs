using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Deformation", "macOS")]
[SupportedOSPlatform("macos")]
public class CageDefinitionBenchmarks {
    private EnvIO? _scope;
    private IO<CageDefinition>? _refine;
    private double _knot;
    private ulong _expected;

    [Params(4, 8, 16, 32)]
    public int PointsPerAxis { get; init; }

    [GlobalSetup]
    public void Prepare() {
        BoundingBox bounds = DeterministicFixtures.CreateBoundingBoxes(1)[0];
        Vector3d extent = bounds.Diagonal;
        Transform frame = Transform.Translation(bounds.Min - Point3d.Origin) * Transform.Scale(Plane.WorldXY, extent.X, extent.Y, extent.Z);
        CageDirection direction = CageDirection.Validated(order: 4, pointCount: PointsPerAxis).ThrowIfFail();
        CageDefinition volume = CageDefinition.Validated(frame, direction, direction, direction).ThrowIfFail();
        (CageDefinition cage, _scope) = RhinoBenchHost.OpenSession(
            RhinoBenchHost.Native >> new CageControl.Volume(volume).Create().Bind(static control => CageDefinition.Read(control)).Bracket());
        try {
            _knot = (cage.R.Knots[direction.Order - 2] + cage.R.Knots[direction.Order - 1]) / 2d;
            _refine = cage.Refine(CageAxis.R, _knot).OnMainThread;
            _expected = Digest();
        } catch {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
            throw;
        }
    }

    [Benchmark]
    public CageDefinition Refine() => RhinoBenchHost.Run(DigestValidator.Required(_refine));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Refine), _expected, Digest());
        } finally {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
        }
    }

    private ulong Digest() {
        CageDefinition refined = Refine();
        DigestValidator.Require(nameof(Refine), refined.R.PointCount == PointsPerAxis + 1 && refined.R.Knots.Exists(knot => knot == _knot)
            && refined.Points.Count == (PointsPerAxis + 1) * PointsPerAxis * PointsPerAxis);
        Point3d[] locations = [.. refined.Points.Map(static point => point.Location)];
        return DigestValidator.RequireNonZeroDigest(nameof(Refine), DigestValidator.HashSpan<Point3d>(locations));
    }
}
