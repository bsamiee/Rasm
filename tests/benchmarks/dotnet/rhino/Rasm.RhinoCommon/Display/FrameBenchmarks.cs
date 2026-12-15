using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Camera;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Benchmarks.Display;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Display", "Interface", "macOS", CpuCounterDiagnoser.ProcessCounters)]
[SupportedOSPlatform("macos")]
public class FrameBenchmarks {
    private EnvIO? _scope;
    private RhinoDoc? _document;
    private RhinoView? _view;
    private CameraView? _camera;
    private Guid _displayMode;
    private Seq<Guid> _visible = [];

    [Params(640, 1_920)]
    public int Width { get; init; }

    private Size Extent => new(Width, Width * 9 / 16);

    [GlobalSetup]
    public void Prepare() {
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(RhinoBenchHost.Native.Scoped(Some(_scope)));
        RhinoDoc document = RhinoBenchHost.OpenDocument();
        _document = document;
        SceneSummary scene = RhinoBenchHost.OnMainThread(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 512, MeshResolution: 96)));
        RhinoView view = DisplayBenchHarness.OpenViewport(document, new ViewportSpec(nameof(FrameBenchmarks), Extent, ViewportDisplayMode.Shaded), scene.Bounds);
        _view = view;
        _ = DisplayBenchHarness.WarmUp(view);
        _camera = RhinoBenchHost.Run(new CameraSource.Port(new ViewportTarget.Serial(view.RuntimeSerialNumber)).Read(document).OnMainThread);
        _displayMode = RhinoBenchHost.OnMainThread(() => view.ActiveViewport.DisplayMode.Id);
        _visible = Visible();
        Validate();
    }

    [Benchmark]
    public Seq<Guid> Visible() => RhinoBenchHost.Run(Viewports.Visible(ProceduralFixtures.Required(_view)).OnMainThread);

    [Benchmark]
    public (int Width, int Height, Option<(int Hits, double Near, double Far)> Range) CaptureDepth()
        => RhinoBenchHost.Run(DepthReading.Read(ProceduralFixtures.Required(_document),
            new DepthSource.Drawn(new ViewportTarget.Serial(ProceduralFixtures.Required(_view).RuntimeSerialNumber), Some(Extent)),
            static reading =>
                from depths in reading.Depths
                from range in reading.Range
                select (depths.Width, depths.Height, range)));

    [Benchmark]
    [BenchmarkCategory("Render")]
    public Memory2D<byte> Overlays() {
        return RhinoBenchHost.Run(FrameOverlay.Draw(ProceduralFixtures.Required(_document), ProceduralFixtures.Required(_camera), _displayMode,
            OverlayFeatures.Curves | OverlayFeatures.MeshWires | OverlayFeatures.Edges, new OverlayFormat.Coverage()));
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
            _ = DisplayBenchHarness.RequireCleanAudit(ProceduralFixtures.Required(_document), nameof(FrameBenchmarks));
        } finally {
            _ = RhinoBenchHost.OnMainThread(() => _scope?.Dispose());
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private void Validate() {
        Memory2D<byte> mask = Overlays();
        DigestValidator.Require(nameof(Overlays), mask.Width == Extent.Width && mask.Height == Extent.Height
            && mask.Span.TryGetSpan(out Span<byte> coverage) && coverage.ContainsAnyExcept((byte)0));
        (int width, int height, Option<(int Hits, double Near, double Far)> range) = CaptureDepth();
        DigestValidator.Require(nameof(CaptureDepth), width >= Extent.Width && height >= Extent.Height && range.Exists(static held => held.Near < held.Far));
        DigestValidator.Require(nameof(Visible), !_visible.IsEmpty && _visible.Order().SequenceEqual(Visible().Order()));
    }
}
