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
            _clashes = new MeshClashes(ModelGrid.Model.Absolute) { MaximumEvents = Meshes }
                .Run(new Sets<Mesh>.Within(_meshes));
            _expected = Digest();
        } catch {
            Release();
            throw;
        }
    }

    [Benchmark]
    public Seq<MeshClash> Find() => RhinoBenchHost.Run(DigestValidator.Required(_clashes), CancellationToken.None);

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
        int pairs = Density switch {
            ClashDensity.Paired => Meshes / 2,
            ClashDensity.Disjoint => 0,
        };
        HashMap<Mesh, int> indices = toHashMap(_meshes.Map(static (mesh, index) => (mesh, index)));
        DigestValidator.Require(nameof(Find), found.Count == pairs && found.ForAll(static clash => clash.ClashPoint.IsValid)
            && found.Map(clash => {
                int a = indices[clash.MeshA];
                int b = indices[clash.MeshB];
                return (int.Min(a, b), int.Max(a, b));
            }).Order().SequenceEqual(Enumerable.Range(0, pairs).Select(index => (index, index + pairs))));
        return found.IsEmpty
            ? 0UL
            : DigestValidator.RequireNonZeroDigest(
                nameof(Find),
                DigestValidator.HashSpan([.. found.Select(static clash => clash.ClashPoint).OrderBy(static point => (point.X, point.Y, point.Z))]));
    }
}
