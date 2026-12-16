using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

[BenchmarkCategory("Intersections")]
public class MeshClashesBenchmarks {
    private Seq<Mesh> _meshes;
    private IO<Seq<MeshClash>>? _clashes;

    [Params(64, 256, 1_024, 4_096)]
    public int Meshes { get; init; }

    [ParamsAllValues]
    public bool Paired { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _meshes = toSeq(DeterministicFixtures.CreateClosedMeshBoxes(Paired ? Meshes / 2 : Meshes, subdivisions: 2, perturbation: 0d));
        _meshes = Paired ? _meshes + _meshes.Map(static mesh => {
            Mesh copy = mesh.DuplicateMesh();
            DigestValidator.Require(nameof(Paired), copy.Translate(new Vector3d(0.75d, 0.5d, 0.25d)));
            return copy;
        }).Strict() : _meshes;
        _clashes = new MeshClashes(ModelingFixtures.Tolerances.Absolute) { MaximumEvents = Meshes }
            .Run(new Sets<Mesh>.Within(_meshes));
        Validate();
    }

    [Benchmark]
    public Seq<MeshClash> Find() => RhinoBenchHost.Run(DigestValidator.Required(_clashes));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _meshes.Iter(static mesh => mesh.Dispose());
        }
    }

    private void Validate() => DigestValidator.RequireEqual(nameof(Find), Paired ? Meshes / 2 : 0, Find().Count);
}
