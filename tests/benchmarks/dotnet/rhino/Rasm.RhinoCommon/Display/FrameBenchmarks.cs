using System.Drawing;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Benchmarks.Display;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Display", "Interface", "macOS", CpuCounterDiagnoser.ProcessCounters)]
[SupportedOSPlatform("macos")]
public class FrameBenchmarks {
    private EnvIO? _scope;
    private RhinoDoc? _document;
    private RhinoView? _view;
    private ViewInfo? _camera;
    private Seq<Guid> _visible = [];

    [Params(640, 1_920)]
    public int Width { get; init; }

    private Size Extent => new(Width, Width * 9 / 16);

    [GlobalSetup]
    public void Prepare() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));
        RhinoDoc document = RhinoBenchHost.OpenDocument();
        _document = document;
        SceneSummary scene = RhinoBenchHost.OnUiThread(() => DeterministicFixtures.PopulateScene(document, new SceneSpec(CurveCount: 512, MeshResolution: 96)));
        RhinoView view = DisplayBenchHarness.OpenViewport(document, new ViewportSpec(nameof(FrameBenchmarks), Extent, ViewportDisplayMode.Shaded), scene.Bounds);
        _view = view;
        _ = DisplayBenchHarness.WarmUp(view);
        _camera = RhinoBenchHost.Run(use(() => new ViewInfo(view.ActiveViewport)).OnUiThread().Scoped(_scope));
        _visible = Visible();
        Validate();
    }

    [Benchmark]
    public Seq<Guid> Visible() => RhinoBenchHost.Run(Viewports.Visible(ProceduralFixtures.Required(_view)).OnUiThread());

    [Benchmark]
    public (int Width, int Height, float Min, float Max) CaptureDepth()
        => RhinoBenchHost.Run(Frame.CaptureDepth(ProceduralFixtures.Required(_view), Extent,
            static frame => IO.pure((frame.Depth.Width, frame.Depth.Height, frame.Min, frame.Max))));

    [Benchmark]
    [BenchmarkCategory("Render")]
    public Memory2D<byte> Overlays() {
        ViewInfo camera = ProceduralFixtures.Required(_camera);
        return RhinoBenchHost.Run(RenderWindowScope.Overlays(ProceduralFixtures.Required(_document), camera, camera.DisplayModeId,
            Extent, OverlayFeatures.Curves | OverlayFeatures.MeshWires | OverlayFeatures.Edges, OverlayFormat.Coverage));
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
            _ = DisplayBenchHarness.RequireCleanAudit(ProceduralFixtures.Required(_document), nameof(FrameBenchmarks));
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
            _ = Optional(_document).Map(RhinoBenchHost.CloseDocument);
        }
    }

    private void Validate() {
        Memory2D<byte> mask = Overlays();
        DigestValidator.Require(nameof(Overlays), mask.Width == Extent.Width && mask.Height == Extent.Height
            && mask.Span.TryGetSpan(out Span<byte> coverage) && coverage.ContainsAnyExcept((byte)0));
        (int width, int height, float min, float max) = CaptureDepth();
        DigestValidator.Require(nameof(CaptureDepth), width >= Extent.Width && height >= Extent.Height && min < max);
        DigestValidator.Require(nameof(Visible), !_visible.IsEmpty && _visible.Order().SequenceEqual(Visible().Order()));
    }
}
