using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Intersections")]
public class SectionBenchmarks {
    private Mesh? _shell;
    private IO<SectionShapes>? _section;
    private SectionShapes? _slices;
    private double _perimeter;
    private ulong _expectedCounts;

    [Params(16, 64, 256)]
    public int Planes { get; init; }

    [Params(32, 128)]
    public int Subdivisions { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mesh shell = DeterministicFixtures.CreateClosedMeshBoxes(1, Subdivisions, cellSize: 60d, perturbation: 0d)[0];
        _shell = shell;
        try {
            BoundingBox box = shell.GetBoundingBox(accurate: true);
            _perimeter = 2d * (box.Diagonal.X + box.Diagonal.Y);
            Vector3d step = Vector3d.ZAxis * (box.Diagonal.Z / (Planes + 1));
            FrameArray.Linear floors = new(new Plane(box.Min + step, Vector3d.ZAxis), step, Planes);
            _section = new Section(floors).Run(ModelingFixtures.Tolerances, new SectionSubject.Shape(shell));
            using SectionShapes probe = RhinoBenchHost.Run(_section);
            _expectedCounts = Validate(probe);
        } catch {
            Release();
            throw;
        }
    }

    [Benchmark]
    public SectionShapes Cut() => _slices = RhinoBenchHost.Run(DigestValidator.Required(_section));

    [IterationCleanup]
    public void Verify() {
        using SectionShapes slices = DigestValidator.Required(_slices);
        _slices = null;
        DigestValidator.RequireEqual(nameof(Cut), _expectedCounts, Validate(slices));
    }

    [GlobalCleanup]
    public void Release() {
        using Mesh? shell = Interlocked.Exchange(ref _shell, value: null);
    }

    private ulong Validate(SectionShapes slices) {
        DigestValidator.Require(nameof(Cut), slices.Cuts.Count == Planes && slices.Cuts.ForAll(row =>
            !row.Curves.IsEmpty
            && row.Curves.ForAll(static curve => curve.IsClosed)
            && double.Abs(row.Curves.Sum(static curve => curve.GetLength()) - _perimeter) <= ModelingFixtures.Tolerances.Absolute));
        int[] counts = [.. slices.Cuts.Map(static row => row.Curves.Count)];
        return DigestValidator.RequireNonZeroDigest(nameof(Cut), DigestValidator.HashSpan<int>(counts));
    }
}
