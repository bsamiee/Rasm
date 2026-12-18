using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Deformation", "macOS")]
[SupportedOSPlatform("macos")]
public class CageDefinitionBenchmarks {
    private EnvIO? _scope;
    private IO<CageDefinition>? _refine;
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
            int degree = direction.Order - 1;
            Seq<double> knots = cage.R.Knots;
            double knot = (knots[degree - 1] + knots[degree]) / 2d;
            _refine = cage.Refine(CageAxis.R, knot).OnMainThread;
            CageDefinition refined = Refine();
            int layer = cage.S.PointCount * cage.T.PointCount;
            DigestValidator.Require(nameof(Refine), refined.R.PointCount == PointsPerAxis + 1 && refined.R.Order == direction.Order
                && refined.S == cage.S && refined.T == cage.T && refined.R.Knots.SequenceEqual(knots.Append(knot).Order())
                && refined.Points.Count == cage.Points.Count + layer && refined.Points.Index().All(entry => {
                    int r = entry.Index / layer;
                    Point3d point = entry.Item.Location;
                    return entry.Item.Weight is 1d && r switch {
                        0 => point == cage.Points[entry.Index].Location,
                        _ when r > degree => point == cage.Points[entry.Index - layer].Location,
                        _ => point.DistanceTo(new Line(cage.Points[entry.Index - layer].Location, cage.Points[entry.Index].Location)
                            .PointAt((knot - knots[r - 1]) / (knots[r + degree - 1] - knots[r - 1]))) <= RhinoMath.ZeroTolerance,
                    };
                }));
            _expected = DigestValidator.HashSpan(refined.Points.AsSpan());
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
            DigestValidator.RequireEqual(nameof(Refine), _expected, DigestValidator.HashSpan(Refine().Points.AsSpan()));
        } finally {
            _ = Optional(Interlocked.Exchange(ref _scope, value: null)).Map(static scope => RhinoBenchHost.OnMainThread(scope.Dispose));
        }
    }
}
