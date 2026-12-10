using System.Drawing;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.Display;

namespace Rasm.Rhino.Benchmarks.Display;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Interface")]
public class MetalViewportBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly SceneSpec s_architecturalScene = new(
        LayerCount: 16,
        CurveCount: 250,
        SurfaceCount: 16,
        BrepCount: 40,
        MeshResolution: 120,
        BlockDefinitionCount: 8,
        InstancesPerBlock: 2,
        Seed: 351u);

    private RhinoDoc? _doc;
    private RhinoView? _view;
    private BoundingBox _bounds;

    [GlobalSetup]
    public void PrepareViewport() {
        _doc = RhinoBenchHost.OpenDocument();
        SceneSummary summary = RhinoBenchHost.OnUiThread(() => DeterministicFixtures.PopulateScene(_doc, s_architecturalScene));
        _bounds = summary.Bounds;
        _view = DisplayBenchHarness.OpenViewport(_doc, new ViewportSpec("RasmBenchMetal", new Size(1_920, 1_080), ViewportDisplayMode.Shaded), _bounds);
        _ = DisplayBenchHarness.WarmUp(_view, warmupFrames: 24);

        double frozenMs = SpeedTestDisplayMode(ViewportDisplayMode.Shaded, freezeDrawList: true);
        double liveMs = SpeedTestDisplayMode(ViewportDisplayMode.Shaded, freezeDrawList: false);
        DigestValidator.RequireFiniteInRange("Rhino.Display.FrozenMs", frozenMs, 0.001d, 60_000d);
        DigestValidator.RequireFiniteInRange("Rhino.Display.LiveMs", liveMs, 0.001d, 60_000d);

        int depthHits = CaptureViewportDepthBuffer();
        DigestValidator.Require("Rhino.Display.DepthHits", depthHits > 0);
        _ = DisplayBenchHarness.RequireCleanAudit(_doc, "after MetalViewportBenchmarks setup");
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing || _doc is null)
            return;
        _ = RhinoBenchHost.CloseDocument(_doc);
        _doc = null;
        _view = null;
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(ViewportDisplayMode.Wireframe, true)]
    [Arguments(ViewportDisplayMode.Wireframe, false)]
    [Arguments(ViewportDisplayMode.Shaded, true)]
    [Arguments(ViewportDisplayMode.Shaded, false)]
    [Arguments(ViewportDisplayMode.Rendered, true)]
    [Arguments(ViewportDisplayMode.Rendered, false)]
    [Arguments(ViewportDisplayMode.Arctic, true)]
    [Arguments(ViewportDisplayMode.Arctic, false)]
    public double SpeedTestDisplayMode(ViewportDisplayMode mode, bool freezeDrawList) {
        RhinoView view = Optional(_view).ToFin(Error.New("Metal viewport not initialized.")).ThrowIfFail();
        _ = RhinoBenchHost.OnUiThread(() => {
            using DisplayModeDescription description = DisplayBenchHarness.ResolveDisplayMode(mode);
            view.MainViewport.DisplayMode = description;
            view.Redraw();
        });
        SpeedTestResult result = DisplayBenchHarness.RunSpeedTest(view, new SpeedTestOptions(FrameCount: 60, FreezeDrawList: freezeDrawList, WarmupFrames: 8));
        return result.MillisecondsPerFrame;
    }

    [Benchmark]
    public int CaptureViewportDepthBuffer() {
        RhinoView view = Optional(_view).ToFin(Error.New("Metal viewport not initialized.")).ThrowIfFail();
        Option<(int Hits, float Near, float Far)> range = RhinoBenchHost.Run(
            ZBuffer.Capture(view.MainViewport, static capture => {
                capture.ShowCurves(on: true);
                capture.ShowIsocurves(on: false);
                capture.ShowMeshWires(on: false);
            }, static buffer => buffer.Range).OnUiThread());
        return range.Match(Some: static found => found.Hits, None: static () => 0);
    }
}
