using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ClashDensity {
    Disjoint = 0,
    Paired = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class MeshClashesBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private IO<Seq<(int First, int Second, Point3d Point, double Radius)>>? _clashes;
    private IO<Unit>? _verify;

    [Params(64, 256, 1_024, 4_096)]
    public int Meshes { get; init; }

    [ParamsAllValues]
    public ClashDensity Density { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        bool paired = Density is ClashDensity.Paired;
        IO<Seq<Mesh>> setup =
            from originals in Scopes.Acquired(IO.lift(() => toSeq(DeterministicFixtures.CreateClosedMeshBoxes(paired ? Meshes / 2 : Meshes, subdivisions: 2, perturbation: 0d))))
            from copies in paired
                ? originals.MapM(static mesh => use(mesh.DuplicateMesh).Bind(copy =>
                    IO.lift(() => DigestValidator.Require(nameof(Density), copy.Translate(new Vector3d(0.75d, 0.5d, 0.25d)))).Map(_ => copy)))
                : IO.pure(Seq<Mesh>())
            select originals + copies;
        _scope = RhinoBenchHost.OpenSession(setup, (meshes, cancellation) => {
            _clashes = new MeshClashes(ModelGrid.Model.Absolute) { MaximumEvents = Meshes }.Run(new Operands<Mesh>(meshes));
            ulong expected = Digest(RhinoBenchHost.Run(_clashes, cancellation));
            _verify = _clashes.Bind(found => IO.lift(() => DigestValidator.RequireEqual(nameof(Find), expected, Digest(found))));
        }, Cancellation).Scope;
    }

    [Benchmark]
    public Seq<(int First, int Second, Point3d Point, double Radius)> Find() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_clashes));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private ulong Digest(Seq<(int First, int Second, Point3d Point, double Radius)> found) {
        int pairs = Density switch {
            ClashDensity.Paired => Meshes / 2,
            ClashDensity.Disjoint => 0,
        };
        DigestValidator.Require(nameof(Find), found.Count == pairs && found.ForAll(static clash => clash.Point.IsValid)
            && found.Map(static clash => (int.Min(clash.First, clash.Second), int.Max(clash.First, clash.Second))).Order().SequenceEqual(Enumerable.Range(0, pairs).Select(index => (index, index + pairs))));
        return DigestValidator.HashSpan([.. found.Select(static clash => clash.Point).OrderBy(static point => (point.X, point.Y, point.Z))]);
    }
}
