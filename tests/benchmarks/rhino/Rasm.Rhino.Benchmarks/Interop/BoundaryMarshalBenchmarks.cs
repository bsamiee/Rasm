using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Rhino.Objects;

namespace Rasm.Rhino.Benchmarks.Interop;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Interop")]
public class BoundaryMarshalBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly Seq<Point3d> s_unitBoxCorners = [
        new(0d, 0d, 0d), new(10d, 0d, 0d), new(10d, 10d, 0d), new(0d, 10d, 0d),
        new(0d, 0d, 10d), new(10d, 0d, 10d), new(10d, 10d, 10d), new(0d, 10d, 10d),
    ];

    private Mesh? _meshEasy;
    private Mesh? _meshHard;
    private double _expectedEasySum;
    private double _expectedHardSum;

    [GlobalSetup]
    public void PrepareFixtures() {
        _meshEasy = DeterministicFixtures.CreateGridMesh(60, 60, extent: 100d, perturbation: 0.35d, seed: 301u);
        _meshHard = DeterministicFixtures.CreateGridMesh(200, 200, extent: 100d, perturbation: 0.35d, seed: 302u);

        _expectedEasySum = MarshalVerticesBulkSpan(hard: false);
        _expectedHardSum = MarshalVerticesBulkSpan(hard: true);

        double perVertexEasy = MarshalVerticesPerElementPInvoke(hard: false);
        double bulkArrayEasy = MarshalVerticesBulkPoint3dArray(hard: false);
        DigestValidator.Require("Rhino.Interop.MeshEasyParity", double.Abs(_expectedEasySum - perVertexEasy) < 1e-2d && double.Abs(_expectedEasySum - bulkArrayEasy) < 1e-2d);
        DigestValidator.Require("Rhino.Interop.Sensitivity", double.Abs(_expectedHardSum) > double.Abs(_expectedEasySum) * 5d);

        if (!OperatingSystem.IsMacOS())
            return;
        int smallCage = CreateNativeCageControl(pointsPerAxis: 4);
        int largeCage = CreateNativeCageControl(pointsPerAxis: 12);
        DigestValidator.Require("Rhino.Interop.CageSensitivity", largeCage > smallCage);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _meshHard?.Dispose();
        _meshEasy?.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double MarshalVerticesPerElementPInvoke(bool hard) {
        Mesh mesh = Optional(hard ? _meshHard : _meshEasy).ToFin(Error.New("Mesh not initialized.")).ThrowIfFail();
        int count = mesh.Vertices.Count;
        double sum = 0d;
        for (int index = 0; index < count; index++) {
            Point3f vertex = mesh.Vertices[index];
            sum += vertex.X + vertex.Y + vertex.Z;
        }
        return sum;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double MarshalVerticesBulkPoint3dArray(bool hard) {
        Mesh mesh = Optional(hard ? _meshHard : _meshEasy).ToFin(Error.New("Mesh not initialized.")).ThrowIfFail();
        Point3d[] vertices = mesh.Vertices.ToPoint3dArray();
        double sum = 0d;
        for (int index = 0; index < vertices.Length; index++) {
            Point3d vertex = vertices[index];
            sum += vertex.X + vertex.Y + vertex.Z;
        }
        return sum;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double MarshalVerticesBulkSpan(bool hard) {
        Mesh mesh = Optional(hard ? _meshHard : _meshEasy).ToFin(Error.New("Mesh not initialized.")).ThrowIfFail();
        float[] raw = mesh.Vertices.ToFloatArray();
        ReadOnlySpan<Point3f> vertices = MemoryMarshal.Cast<float, Point3f>(raw.AsSpan());
        double sum = 0d;
        for (int index = 0; index < vertices.Length; index++) {
            Point3f vertex = vertices[index];
            sum += vertex.X + vertex.Y + vertex.Z;
        }
        return sum;
    }

    [Benchmark]
    [Arguments(4)]
    [Arguments(12)]
    public int CreateNativeCageControl(int pointsPerAxis) {
        if (!OperatingSystem.IsMacOS())
            return pointsPerAxis * pointsPerAxis * pointsPerAxis;
        CageDirection dir = new(Order: 4, PointCount: pointsPerAxis);
        CageDefinition cage = new(s_unitBoxCorners, dir, dir, dir);
        using MorphControl control = RhinoBenchHost.Run(cage.ToMorphControl([]));
        return control.IsValid ? pointsPerAxis * pointsPerAxis * pointsPerAxis : 0;
    }
}
