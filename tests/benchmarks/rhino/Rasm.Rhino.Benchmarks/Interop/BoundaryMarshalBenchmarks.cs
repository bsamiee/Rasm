using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Rhino.Objects;
using Rasm.Rhino.Widgets;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.Rhino.Benchmarks.Interop;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Interop")]
public unsafe class BoundaryMarshalBenchmarks : IDisposable {

    // --- [FIXTURES]

    private Mesh? _mesh;
    private Mesh? _pinnedMesh;
    private MeshUnsafeLock? _vertexLock;
    private Point3f* _vertices;
    private int _vertexCount;

    [Params(60, 200)]
    public int GridSide { get; init; }

    [GlobalSetup]
    public void PrepareFixtures() {
        _mesh = DeterministicFixtures.CreateGridMesh(GridSide, GridSide, extent: 100d, perturbation: 0.35d, seed: 301u);
        ProceduralFixtures.Required(_mesh).Vertices.UseDoublePrecisionVertices = false;
        _pinnedMesh = ProceduralFixtures.Required(_mesh).DuplicateMesh();
        int expectedCount = ProceduralFixtures.Required(_mesh).Vertices.Count;
        _vertexLock = _pinnedMesh.GetUnsafeLock(writable: false);
        _vertices = _vertexLock.VertexPoint3fArray(out _vertexCount);

        DigestValidator.Require("Rhino.Interop.PinnedVertexPointer", _vertices is not null);
        DigestValidator.RequireEqual("Rhino.Interop.PinnedVertexCount", expectedCount, _vertexCount);

        double expected = MarshalVerticesPerElementPInvoke();
        DigestValidator.RequireFiniteInRange("Rhino.Interop.VertexSum", expected, double.Epsilon, double.MaxValue);
        DigestValidator.RequireEqual("Rhino.Interop.BulkPoint3dParity", expected, MarshalVerticesBulkPoint3dArray());
        DigestValidator.RequireEqual("Rhino.Interop.BulkFloatParity", expected, MarshalVerticesBulkToFloatArray());
        DigestValidator.RequireEqual("Rhino.Interop.ZeroCopyParity", expected, MarshalVerticesPinnedSpan());

        long before = GC.GetAllocatedBytesForCurrentThread();
        double pinned = MarshalVerticesPinnedSpan();
        long allocated = GC.GetAllocatedBytesForCurrentThread() - before;
        DigestValidator.RequireEqual("Rhino.Interop.ZeroCopyManagedBytes", 0L, allocated);
        DigestValidator.RequireEqual("Rhino.Interop.ZeroCopySum", expected, pinned);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _vertexLock?.Release();
        _pinnedMesh?.Dispose();
        _mesh?.Dispose();
    }

    private static double SumVertices(ReadOnlySpan<Point3f> vertices) {
        double sum = 0d;
        foreach (Point3f vertex in vertices)
            sum += (double)vertex.X + vertex.Y + vertex.Z;
        return sum;
    }

    // --- [BENCHMARKS]

    [Benchmark(Baseline = true)]
    public double MarshalVerticesPerElementPInvoke() {
        Mesh mesh = ProceduralFixtures.Required(_mesh);
        int count = mesh.Vertices.Count;
        double sum = 0d;
        for (int index = 0; index < count; index++) {
            Point3f vertex = mesh.Vertices[index];
            sum += (double)vertex.X + vertex.Y + vertex.Z;
        }
        return sum;
    }

    [Benchmark]
    public double MarshalVerticesBulkPoint3dArray() {
        Point3d[] vertices = ProceduralFixtures.Required(_mesh).Vertices.ToPoint3dArray();
        double sum = 0d;
        foreach (Point3d vertex in vertices)
            sum += vertex.X + vertex.Y + vertex.Z;
        return sum;
    }

    [Benchmark]
    public double MarshalVerticesBulkToFloatArray() {
        float[] raw = ProceduralFixtures.Required(_mesh).Vertices.ToFloatArray();
        return SumVertices(MemoryMarshal.Cast<float, Point3f>(raw.AsSpan()));
    }

    [Benchmark]
    public double MarshalVerticesPinnedSpan() => SumVertices(new ReadOnlySpan<Point3f>(_vertices, _vertexCount));
}

[BenchmarkCategory("Rhino", "Interop", "macOS")]
public class NativeBoundaryBenchmarks {

    // --- [FIXTURES]

    private static readonly Seq<Point3d> s_unitBoxCorners = [
        new(0d, 0d, 0d), new(10d, 0d, 0d), new(10d, 10d, 0d), new(0d, 10d, 0d),
        new(0d, 0d, 10d), new(10d, 0d, 10d), new(10d, 10d, 10d), new(0d, 10d, 10d),
    ];
    private EnvIO? _scope;

    [GlobalSetup]
    public void ValidateCages() {
        if (!OperatingSystem.IsMacOS())
            throw new PlatformNotSupportedException("Native Rhino cage controls require macOS.");

        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));

        foreach (int pointsPerAxis in new[] { 4, 12 }) {
            using MorphControl control = RhinoBenchHost.Run(Cage(pointsPerAxis).ToMorphControl([]));
            CageState actual = RhinoBenchHost.Run(CageState.Read(control));
            DigestValidator.RequireEqual("Rhino.Interop.CageControlPoints", pointsPerAxis * pointsPerAxis * pointsPerAxis, actual.Points.Count);
            DigestValidator.RequireEqual("Rhino.Interop.CageAxis", pointsPerAxis, actual.Definition.R.PointCount);
        }
    }

    private static CageDefinition Cage(int pointsPerAxis) {
        CageDirection direction = new(Order: 4, PointCount: pointsPerAxis);
        return new(s_unitBoxCorners, direction, direction, direction);
    }

    [GlobalCleanup]
    public void CloseSession() => RhinoBenchHost.OnUiThread(() => _scope?.Dispose());

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(4)]
    [Arguments(12)]
    public ObjectType CreateNativeCageControl(int pointsPerAxis) {
        if (!OperatingSystem.IsMacOS())
            throw new PlatformNotSupportedException("Native Rhino cage controls require macOS.");

        using MorphControl control = RhinoBenchHost.Run(Cage(pointsPerAxis).ToMorphControl([]));
        return control.ObjectType;
    }
}

[BenchmarkCategory("Rhino", "Interop", "Interface", "macOS")]
public class DisplayListUploadBenchmarks : IDisposable {

    // --- [FIXTURES]

    private RhinoDoc? _document;
    private Widget? _widget;
    private WidgetHost.Overlay? _host;
    private EnvIO? _scope;

    [Params(100, 5_000)]
    public int Parts { get; init; }

    [GlobalSetup]
    public void PrepareDisplayList() {
        if (!OperatingSystem.IsMacOS())
            throw new PlatformNotSupportedException("Native Rhino display lists require macOS.");

        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));

        _document = RhinoBenchHost.OpenDocument();
        _host = new WidgetHost.Overlay { Document = Some(ProceduralFixtures.Required(_document)) };
        _widget = new Widget(toSeq(Range(0, Parts)).Map(static index =>
            new Part([new Primitive.Path(new Place(index, 0d, 0d), new Place(index, 1d, 0d))])).Strict());

        BoundingBox bounds = RhinoBenchHost.Run(Show().Bind(static shown => shown.Bounds).Bracket());
        DigestValidator.Require("Rhino.Interop.DisplayListBounds",
            bounds.IsValid && bounds.Min.X <= 0d && bounds.Max.X >= Parts - 1 && bounds.Max.Y >= 1d);
        _ = DisplayBenchHarness.RequireCleanAudit(ProceduralFixtures.Required(_document), "display list upload fixture");
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
        if (_document is not null)
            _ = RhinoBenchHost.CloseDocument(ProceduralFixtures.Required(_document));
    }

    private IO<ShownWidget> Show() => OperatingSystem.IsMacOS()
        ? Hosts.Show(new WidgetBinding<Unit>(IO.pure(unit), static _ => IO.pure(unit)), _ => ProceduralFixtures.Required(_widget), ProceduralFixtures.Required(_host))
        : throw new PlatformNotSupportedException("Native Rhino display lists require macOS.");

    // --- [BENCHMARKS]

    [Benchmark]
    public void LowerUploadAndReleaseDisplayList() => RhinoBenchHost.Run(Show().Map(static _ => unit).Bracket());
}
