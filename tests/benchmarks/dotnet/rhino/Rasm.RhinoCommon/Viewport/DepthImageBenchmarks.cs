using System.Collections.Generic;
using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Benchmarks.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DepthImageCase(string Name, Size Extent, int? Workers, bool Clipped) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Viewport", "macOS", CpuCounterDiagnoser.ProcessCounters)]
[SupportedOSPlatform("macos")]
public class DepthImageBenchmarks {
    private const int Solids = 64;
    private RhinoDoc? _document;
    private DepthSource.Computed? _source;
    private ImmutableArray<Mesh> _meshes = [];
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public DepthImageCase Case { get; init; } = Cases().First();

    public static IEnumerable<DepthImageCase> Cases()
        => from extent in new[] { (Label: "hd", Size: new Size(1_920, 1_080)), (Label: "uhd", Size: new Size(3_840, 2_160)) }
           from workers in new[] { (Label: "serial", Count: 1), (Label: "parallel", Count: (int?)null) }
           from clipped in new[] { (Label: "open", On: false), (Label: "clipped", On: true) }
           select new DepthImageCase($"{extent.Label}-{workers.Label}-{clipped.Label}", extent.Size, workers.Count, clipped.On);

    [GlobalSetup]
    public void Prepare() {
        _document = RhinoBenchHost.OpenDocument();
        _meshes = DeterministicFixtures.CreateClosedMeshBoxes(Solids, subdivisions: 8, cellSize: 10d, perturbation: 0.25d, seed: 331u);
        BoundingBox bounds = _meshes.Aggregate(BoundingBox.Empty, static (box, mesh) => BoundingBox.Union(box, mesh.GetBoundingBox(accurate: true)));
        ViewportInfo projection = new();
        DigestValidator.Require(Case.Name, projection.ChangeToPerspectiveProjection(bounds.Diagonal.Length, symmetricFrustum: true, lensLength: 50d));
        DigestValidator.Require(Case.Name, projection.SetCameraLocation(bounds.Center + new Vector3d(-1d, -1.5d, 1d) * bounds.Diagonal.Length));
        DigestValidator.Require(Case.Name, projection.SetCameraDirection(bounds.Center - projection.CameraLocation));
        DigestValidator.Require(Case.Name, projection.SetCameraUp(Vector3d.ZAxis));
        projection.ScreenPort = new Rectangle(System.Drawing.Point.Empty, Case.Extent);
        DigestValidator.Require(Case.Name, projection.Extents(double.Pi / 8d, bounds));
        _source = new DepthSource.Computed(projection, toSeq(_meshes.Select(static (mesh, index) => new DepthObject((uint)index + 1u, mesh))).Strict(), Case.Extent) {
            InwardClippingPlanes = Case.Clipped ? [new Plane(bounds.Center, -Vector3d.XAxis)] : [],
            Workers = Optional(Case.Workers),
        };
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Render()));
    }

    [Benchmark]
    public (ReadOnlyMemory2D<double> Depths, Option<ReadOnlyMemory2D<uint>> Ids) Render()
        => RhinoBenchHost.Run(DepthReading.Read(ProceduralFixtures.Required(_document), ProceduralFixtures.Required(_source), static reading =>
            from depths in reading.Depths
            from ids in reading.Ids
            select (depths, ids)));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Render()));
        } finally {
            _source?.Projection.Dispose();
            toSeq(_meshes).Iter(static mesh => mesh.Dispose());
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private ulong Digest((ReadOnlyMemory2D<double> Depths, Option<ReadOnlyMemory2D<uint>> Ids) image) {
        ReadOnlyMemory2D<uint> ids = image.Ids.IfNone(() => throw new InvalidDataException("Depth reading holds no object ids."));
        DigestValidator.Require(Case.Name, (image.Depths.Width, image.Depths.Height) == (Case.Extent.Width, Case.Extent.Height) && (ids.Width, ids.Height) == (image.Depths.Width, image.Depths.Height));
        return image.Depths.TryGetMemory(out ReadOnlyMemory<double> depth) && ids.TryGetMemory(out ReadOnlyMemory<uint> marks) && marks.Span.ContainsAnyExcept(0u)
            ? DigestValidator.HashSpan(depth.Span) ^ DigestValidator.HashSpan(marks.Span)
            : throw new InvalidDataException("Depth reading has noncontiguous planes or no visible geometry.");
    }
}
