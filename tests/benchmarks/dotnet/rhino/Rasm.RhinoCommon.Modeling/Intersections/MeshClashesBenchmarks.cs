using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ClashDensity {
    Disjoint = 0,
    Paired = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class MeshClashesBenchmarks {
    private Seq<Mesh> _meshes;
    private IO<Seq<MeshClash>>? _clashes;
    private ulong _expected;

    [Params(64, 256, 1_024, 4_096)]
    public int Meshes { get; init; }

    [ParamsAllValues]
    public ClashDensity Density { get; init; }

    [GlobalSetup]
    public void Prepare() {
        bool paired = Density is ClashDensity.Paired;
        _meshes = toSeq(DeterministicFixtures.CreateClosedMeshBoxes(paired ? Meshes / 2 : Meshes, subdivisions: 2, perturbation: 0d));
        try {
            _meshes = paired ? _meshes + _meshes.Map(static mesh => {
                Mesh copy = mesh.DuplicateMesh();
                DigestValidator.Require(nameof(Density), copy.Translate(new Vector3d(0.75d, 0.5d, 0.25d)));
                return copy;
            }).Strict() : _meshes;
            _clashes = new MeshClashes(ModelingFixtures.Tolerances.Absolute) { MaximumEvents = Meshes }
                .Run(new Sets<Mesh>.Within(_meshes));
            _expected = Digest();
        } catch {
            Release();
            throw;
        }
    }

    [Benchmark]
    public Seq<MeshClash> Find() => RhinoBenchHost.Run(DigestValidator.Required(_clashes));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Find), _expected, Digest());
        } finally {
            Release();
        }
    }

    private void Release() {
        _meshes.Iter(static mesh => mesh.Dispose());
        _meshes = [];
    }

    private ulong Digest() {
        Seq<MeshClash> found = Find();
        int expectedCount = Density switch {
            ClashDensity.Disjoint => 0,
            ClashDensity.Paired => Meshes / 2,
        };
        DigestValidator.RequireEqual(nameof(Find), expectedCount, found.Count);
        DigestValidator.Require(nameof(Find), found.ForAll(static clash => clash.ClashPoint.IsValid));
        return found.IsEmpty
            ? 0UL
            : DigestValidator.RequireNonZeroDigest(
                nameof(Find),
                DigestValidator.HashSpan<Point3d>([.. found.Select(static clash => clash.ClashPoint).OrderBy(static point => (point.X, point.Y, point.Z))]));
    }
}
