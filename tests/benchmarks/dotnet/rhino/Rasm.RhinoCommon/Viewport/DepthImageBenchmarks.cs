using System.Collections.Generic;
using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Viewport;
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
    private DepthScene? _scene;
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
        _meshes = DeterministicFixtures.CreateClosedMeshBoxes(Solids, subdivisions: 8, cellSize: 10d, perturbation: 0.25d, seed: 331u);
        BoundingBox bounds = _meshes.Aggregate(BoundingBox.Empty, static (box, mesh) => BoundingBox.Union(box, mesh.GetBoundingBox(accurate: true)));
        ViewportInfo projection = new();
        DigestValidator.Require(Case.Name, projection.ChangeToPerspectiveProjection(bounds.Diagonal.Length, symmetricFrustum: true, lensLength: 50d));
        DigestValidator.Require(Case.Name, projection.SetCameraLocation(bounds.Center + (new Vector3d(-1d, -1.5d, 1d) * bounds.Diagonal.Length)));
        DigestValidator.Require(Case.Name, projection.SetCameraDirection(bounds.Center - projection.CameraLocation));
        DigestValidator.Require(Case.Name, projection.SetCameraUp(Vector3d.ZAxis));
        projection.ScreenPort = new Rectangle(System.Drawing.Point.Empty, Case.Extent);
        DigestValidator.Require(Case.Name, projection.Extents(double.Pi / 8d, bounds));
        _scene = new DepthScene(projection, toSeq(_meshes.Select(static (mesh, index) => new DepthObject((uint)index + 1u, mesh))).Strict()) {
            InwardClippingPlanes = Case.Clipped ? [new Plane(bounds.Center, -Vector3d.XAxis)] : [],
        };
        _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Digest(Render()));
    }

    [Benchmark]
    public DepthImage Render() => RhinoBenchHost.Run(DepthImage.Render(ProceduralFixtures.Required(_scene), Case.Extent, Case.Workers));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(Case.Name, _expected, Digest(Render()));
        } finally {
            _scene?.Projection.Dispose();
            toSeq(_meshes).Iter(static mesh => mesh.Dispose());
        }
    }

    private ulong Digest(DepthImage image) {
        DigestValidator.Require(Case.Name, (image.Depth.Width, image.Depth.Height) == (Case.Extent.Width, Case.Extent.Height)
            && (image.Ids.Width, image.Ids.Height) == (image.Depth.Width, image.Depth.Height));
        return image.Depth.TryGetMemory(out ReadOnlyMemory<double> depth) && image.Ids.TryGetMemory(out ReadOnlyMemory<uint> ids) && ids.Span.ContainsAnyExcept(0u)
            ? DigestValidator.HashSpan(depth.Span) ^ DigestValidator.HashSpan(ids.Span)
            : throw new InvalidDataException("Depth image has noncontiguous planes or no visible geometry.");
    }
}
