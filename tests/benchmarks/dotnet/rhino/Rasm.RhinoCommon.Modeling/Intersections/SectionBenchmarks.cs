using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

[BenchmarkCategory("Intersections")]
public class SectionBenchmarks {
    private Mesh? _shell;
    private IO<SectionShapes>? _section;
    private SectionShapes? _slices;
    private double _perimeter;

    [Params(16, 64, 256)]
    public int Planes { get; init; }

    [Params(32, 128)]
    public int Subdivisions { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _shell = DeterministicFixtures.CreateClosedMeshBoxes(1, Subdivisions, cellSize: 60d, perturbation: 0d)[0];
        BoundingBox box = _shell.GetBoundingBox(accurate: true);
        _perimeter = 2d * (box.Diagonal.X + box.Diagonal.Y);
        Vector3d step = Vector3d.ZAxis * (box.Diagonal.Z / (Planes + 1));
        FrameArray.Linear floors = new(new Plane(box.Min + step, Vector3d.ZAxis), step, Planes);
        _section = new Section(floors).Run(ModelingFixtures.Tolerances, new SectionSubject.Shape(_shell));
    }

    [Benchmark]
    public SectionShapes Cut() => _slices = RhinoBenchHost.Run(DigestValidator.Required(_section));

    [IterationCleanup]
    public void Verify() {
        using SectionShapes slices = DigestValidator.Required(_slices);
        DigestValidator.Require(nameof(Cut), slices.Cuts.Count == Planes && slices.Cuts.ForAll(row =>
            double.Abs(row.Curves.Sum(static curve => curve.GetLength()) - _perimeter) <= ModelingFixtures.Tolerances.Absolute));
    }

    [GlobalCleanup]
    public void Release() => _shell?.Dispose();
}
