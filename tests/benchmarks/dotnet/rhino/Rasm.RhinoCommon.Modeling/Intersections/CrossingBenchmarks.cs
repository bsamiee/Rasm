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
public class CrossingBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private IO<Seq<Contact>>? _pairs;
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
            _pairs = new Crossing().Pairs(ModelGrid.Model, meshes, clearance: ModelGrid.Model.Absolute, most: Meshes);
            ulong expected = Digest(RhinoBenchHost.Run(_pairs, cancellation));
            _verify = _pairs.Bind(found => IO.lift(() => DigestValidator.RequireEqual(nameof(Pairs), expected, Digest(found))));
        }, Cancellation).Scope;
    }

    [Benchmark]
    public Seq<Contact> Pairs() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_pairs));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private ulong Digest(Seq<Contact> found) {
        int pairs = Density switch {
            ClashDensity.Paired => Meshes / 2,
            ClashDensity.Disjoint => 0,
        };
        DigestValidator.Require(nameof(Pairs), found.Count == pairs && found.ForAll(static contact => contact.Start.IsValid)
            && found.Map(static contact => (int.Min(contact.Subject, contact.Other), int.Max(contact.Subject, contact.Other))).Order().SequenceEqual(Enumerable.Range(0, pairs).Select(index => (index, index + pairs))));
        return DigestValidator.HashSpan([.. found.Select(static contact => contact.Start).OrderBy(static point => (point.X, point.Y, point.Z))]);
    }
}
