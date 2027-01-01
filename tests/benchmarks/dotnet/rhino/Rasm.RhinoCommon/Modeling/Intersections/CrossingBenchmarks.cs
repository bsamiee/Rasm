using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Intersections;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ClashDensity {
    Disjoint = 0,
    Paired = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class CrossingBenchmarks : OperationBenchmark<Seq<Contact>> {
    [Params(64, 256, 1_024, 4_096)]
    public int Meshes { get; init; }

    [ParamsAllValues]
    public ClashDensity Density { get; init; }

    [GlobalSetup]
    public void Prepare() {
        bool paired = Density is ClashDensity.Paired;
        IO<Seq<Mesh>> setup =
            from originals in SceneSpec.CreateClosedMeshBoxes(paired ? Meshes / 2 : Meshes, subdivisions: 2, perturbation: 0d)
            from copies in paired
                ? originals.MapM(static mesh => use(mesh.DuplicateMesh).Bind(copy =>
                    IO.lift(() => DigestValidator.Require(nameof(Density), copy.Translate(new Vector3d(0.75d, 0.5d, 0.25d)))).Map(_ => copy)))
                : IO.pure(Seq<Mesh>())
            select originals + copies;
        _ = Open(setup, (meshes, cancellation) => {
            PrepareWork(new Crossing().Pairs(ModelGrid.Model, meshes, clearance: ModelGrid.Model.Absolute, most: Meshes), nameof(Pairs), Digest, cancellation);
        });
    }

    [Benchmark]
    public Seq<Contact> Pairs() => Measure();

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
