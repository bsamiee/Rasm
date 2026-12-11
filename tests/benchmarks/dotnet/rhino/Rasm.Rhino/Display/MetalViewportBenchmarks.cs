using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using BenchmarkDotNet.Attributes;
using CommunityToolkit.HighPerformance;
using Rasm.Benchmarking;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document;
using Rasm.Rhino.Viewport;
using Rasm.Rhino.Widgets;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.Rhino.Benchmarks.Display;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DrawListRegime {
    Frozen = 0,
    Live = 1,
}

public enum DepthExtent {
    Square512 = 0,
    FullHd = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rhino", "Interface", "macOS")]
public class MetalViewportBenchmarks {

    // --- [FIXTURES]

    private const int Frames = 60;
    private const int HandleCount = 250;
    internal static SceneSpec ArchitecturalScene { get; } = new(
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
    private EnvIO? _scope;
    private ViewportInfo? _camera;
    private double _lastFrameMilliseconds;
    private bool _prepared;

    [Params(ViewportDisplayMode.Wireframe, ViewportDisplayMode.Shaded, ViewportDisplayMode.Rendered, ViewportDisplayMode.Arctic)]
    public ViewportDisplayMode Mode { get; init; }

    [Params(DrawListRegime.Frozen, DrawListRegime.Live)]
    public DrawListRegime DrawList { get; init; }

    [GlobalSetup]
    [SupportedOSPlatform("macos")]
    public void PrepareViewport() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        RhinoDoc doc = RhinoBenchHost.OpenDocument();
        _doc = doc;
        SceneSummary summary = RhinoBenchHost.OnUiThread(() => DeterministicFixtures.PopulateScene(doc, ArchitecturalScene));
        RhinoView view = DisplayBenchHarness.OpenViewport(doc, new ViewportSpec("RasmBenchMetal", new Size(1_920, 1_080), Mode), summary.Bounds);
        _view = view;
        _scope = EnvIO.New(token: CancellationToken.None);
        BoundingBox handleBounds = RhinoBenchHost.Run(AttachHandles(doc, view, summary.Bounds).OnUiThread().Scoped(_scope));
        DigestValidator.Require("Rhino.Display.HandleBounds", handleBounds.IsValid);
        _ = RhinoBenchHost.OnUiThread(view.Redraw);
        ViewportInfo camera = RhinoBenchHost.OnUiThread(() => new ViewportInfo(view.MainViewport));
        _camera = camera;
        _ = DisplayBenchHarness.RunSpeedTest(view, new SpeedTestOptions(FrameCount: 24, FreezeDrawList: false, WarmupFrames: 0));
        RestoreCamera(view, camera);
        double frozen = MeasureFrame(DrawListRegime.Frozen);
        RestoreCamera(view, camera);
        double live = MeasureFrame(DrawListRegime.Live);
        RestoreCamera(view, camera);
        DigestValidator.RequireFiniteInRange("Rhino.Display.FrozenMs", frozen, 0.001d, 60_000d);
        DigestValidator.RequireFiniteInRange("Rhino.Display.LiveMs", live, 0.001d, 60_000d);
        Console.WriteLine(string.Create(CultureInfo.InvariantCulture, $"Mode={Mode}; frozen_ms={frozen:F6}; live_ms={live:F6}; CPU_drawlist_overhead_ms={live - frozen:F6}"));
        DigestValidator.Require("Rhino.Display.DepthHits", CaptureDepth(view) > 0);
        _ = DisplayBenchHarness.RequireCleanAudit(doc, "after MetalViewportBenchmarks setup");
        _ = DisplayBenchHarness.RunSpeedTest(view, Options(DrawList) with { FrameCount = 24 });
        RestoreCamera(view, camera);
        _lastFrameMilliseconds = DrawList is DrawListRegime.Frozen ? frozen : live;
        _prepared = true;
    }

    [GlobalCleanup]
    public void CloseViewport() {
        try {
            if (_prepared)
                DigestValidator.RequireFiniteInRange("Rhino.Display.FrameMs", _lastFrameMilliseconds, 0.001d, 60_000d);
            if (_doc is not null)
                _ = DisplayBenchHarness.RequireCleanAudit(_doc, "after MetalViewportBenchmarks");
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => {
                _scope?.Dispose();
                _camera?.Dispose();
            });
            if (_doc is not null)
                _ = RhinoBenchHost.CloseDocument(_doc);
        }
    }

    // --- [BENCHMARKS]

    [IterationSetup]
    public void ResetCamera() => RestoreCamera(Conversions.Required(_view).ThrowIfFail(), Conversions.Required(_camera).ThrowIfFail());

    [Benchmark(OperationsPerInvoke = Frames)]
    public void SpeedTestDisplayMode() => _lastFrameMilliseconds = MeasureFrame(DrawList);

    // --- [MEASUREMENT]

    private static SpeedTestOptions Options(DrawListRegime regime) =>
        new(FrameCount: Frames, FreezeDrawList: regime is DrawListRegime.Frozen, WarmupFrames: 0);

    private double MeasureFrame(DrawListRegime regime) =>
        DisplayBenchHarness.RunSpeedTest(Conversions.Required(_view).ThrowIfFail(), Options(regime)).MillisecondsPerFrame;

    private static void RestoreCamera(RhinoView view, ViewportInfo camera) =>
        _ = RhinoBenchHost.OnUiThread(() => {
            DigestValidator.Require("Rhino.Display.Camera", view.MainViewport.SetViewProjection(camera, updateTargetLocation: true));
            view.Redraw();
        });

    internal static int CaptureDepth(RhinoView view) {
        Option<(int Hits, float Near, float Far)> range = RhinoBenchHost.Run(
            ZBuffer.Capture(view.MainViewport, static capture => {
                capture.ShowCurves(on: true);
                capture.ShowIsocurves(on: false);
                capture.ShowMeshWires(on: false);
            }, static buffer => buffer.Range).OnUiThread());
        return range.Match(Some: static found => found.Hits, None: static () => 0);
    }

    // --- [OVERLAY]

    [SupportedOSPlatform("macos")]
    private static IO<BoundingBox> AttachHandles(RhinoDoc document, RhinoView view, BoundingBox scene) =>
        from session in Grasshopper2BenchPlugIn.BindNativeSession()
        from positions in atomIO(toSeq(Enumerable.Range(0, HandleCount).Select(index => {
            (int x, int y) = int.DivRem(index, 25);
            return scene.PointAt((x + 0.5d) / 10d, (y + 0.5d) / 25d, 0.5d);
        })).Strict())
        from shown in Hosts.Show(new WidgetBinding<Seq<Point3d>>(positions.ValueIO,
            edit => edit.Applied.Traverse(change => IO.lift(change(positions.Value)).Bind(next => writeIO(positions, next))).As().Map(unit)) {
            Changed = Some(Subscriptions.Changed(positions).Signal),
        }, HandlesOf, new WidgetHost.Overlay { Document = Some(document), Viewport = Some(view.MainViewport.Id) })
        from bounds in shown.Bounds
        from conduit in Conduits.Enable(new ConduitDefinition([ConduitChannel.BoundingBox(_ => Some(bounds))]) {
            Binding = new ConduitBinding.Bound(document, IterableNE.create<ViewportSet>(new ViewportSet.One(new ViewportTarget.Id(view.MainViewport.Id))), Exclusive: true),
            Extents = true,
        }, new RedrawPolicy.Silent())
        select bounds;

    private static Widget HandlesOf(WidgetState<Seq<Point3d>> state) =>
        state.Items(static points => points, static (_, next) => next)
            .Map(static held => Handles.Free(held.Property("Position", Measure.Point, static point => point, static (_, next) => next)))
            .Fold(Widget.Empty, static (all, handle) => all + handle);
}

[BenchmarkCategory("Rhino", "Interface")]
public class ViewportDepthBenchmarks {

    // --- [FIXTURES]

    private RhinoDoc? _doc;
    private RhinoView? _view;

    [GlobalSetup]
    public void PrepareViewport() {
        RhinoDoc doc = RhinoBenchHost.OpenDocument();
        _doc = doc;
        SceneSummary summary = RhinoBenchHost.OnUiThread(() => DeterministicFixtures.PopulateScene(doc, MetalViewportBenchmarks.ArchitecturalScene));
        RhinoView view = DisplayBenchHarness.OpenViewport(doc, new ViewportSpec("RasmBenchDepth", new Size(1_920, 1_080), ViewportDisplayMode.Shaded), summary.Bounds);
        _view = view;
        _ = DisplayBenchHarness.WarmUp(view, warmupFrames: 24);
        DigestValidator.Require("Rhino.Display.DepthHits", CaptureViewportDepthBuffer() > 0);
    }

    [GlobalCleanup]
    public void Close() {
        if (_doc is not { } doc)
            return;
        try {
            _ = DisplayBenchHarness.RequireCleanAudit(doc, "after viewport depth capture");
        } finally {
            _ = RhinoBenchHost.CloseDocument(doc);
        }
    }

    // --- [BENCHMARKS]

    [Benchmark]
    public int CaptureViewportDepthBuffer() => MetalViewportBenchmarks.CaptureDepth(Conversions.Required(_view).ThrowIfFail());
}

[BenchmarkCategory("Rhino", "Interface", "macOS")]
public class NativeFrameDepthBenchmarks {

    // --- [FIXTURES]

    private RhinoDoc? _doc;
    private RhinoView? _view;
    private EnvIO? _scope;
    private (Memory2D<float> Depth, float Min, float Max) _last;
    private bool _prepared;

    [Params(DepthExtent.Square512, DepthExtent.FullHd)]
    public DepthExtent Extent { get; init; }

    private Size Pixels => Extent switch {
        DepthExtent.Square512 => new Size(512, 512),
        DepthExtent.FullHd => new Size(1_920, 1_080),
    };

    [GlobalSetup]
    [SupportedOSPlatform("macos")]
    public void PrepareNativeFrame() {
        _ = Grasshopper2BenchPlugIn.EnsureLoaded();
        RhinoDoc doc = RhinoBenchHost.OpenDocument();
        _doc = doc;
        SceneSummary summary = RhinoBenchHost.OnUiThread(() => DeterministicFixtures.PopulateScene(doc, MetalViewportBenchmarks.ArchitecturalScene));
        RhinoView view = DisplayBenchHarness.OpenViewport(doc, new ViewportSpec("RasmBenchNativeDepth", Pixels, ViewportDisplayMode.Shaded), summary.Bounds);
        _view = view;
        _scope = EnvIO.New(token: CancellationToken.None);
        _ = RhinoBenchHost.Run(Grasshopper2BenchPlugIn.BindNativeSession().OnUiThread().Scoped(_scope));
        _ = DisplayBenchHarness.WarmUp(view, warmupFrames: 24);
        CaptureNativeFrameDepth();
        VerifyDepth();
        _prepared = true;
    }

    [GlobalCleanup]
    public void CloseNativeFrame() {
        try {
            if (_prepared)
                VerifyDepth();
            if (_doc is not null)
                _ = DisplayBenchHarness.RequireCleanAudit(_doc, "after native frame depth capture");
        } finally {
            _ = RhinoBenchHost.OnUiThread(() => _scope?.Dispose());
            if (_doc is not null)
                _ = RhinoBenchHost.CloseDocument(_doc);
            _last = default;
        }
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [SupportedOSPlatform("macos")]
    public void CaptureNativeFrameDepth() => _last = RhinoBenchHost.Run(Frame.CaptureDepth(Conversions.Required(_view).ThrowIfFail(), Pixels,
        static captured => IO.pure((captured.Depth, captured.Min, captured.Max))));

    // --- [ORACLES]

    private void VerifyDepth() {
        Size size = Pixels;
        DigestValidator.Require("Rhino.Display.NativeDepthSize", _last.Depth.Width == size.Width && _last.Depth.Height == size.Height);
        DigestValidator.RequireFiniteInRange("Rhino.Display.NativeDepthMin", _last.Min, 0d, 1d);
        DigestValidator.RequireFiniteInRange("Rhino.Display.NativeDepthMax", _last.Max, _last.Min, 1d);
        DigestValidator.Require("Rhino.Display.NativeDepthContiguous", _last.Depth.TryGetMemory(out Memory<float> memory));
        (float low, float high) = MemoryMarshal.ToEnumerable<float>(memory)
            .Aggregate((Low: float.PositiveInfinity, High: float.NegativeInfinity), static (range, depth) => (float.Min(range.Low, depth), float.Max(range.High, depth)));
        DigestValidator.RequireFiniteInRange("Rhino.Display.NativeDepthSamplesMin", low, 0d, 1d);
        DigestValidator.RequireFiniteInRange("Rhino.Display.NativeDepthSamplesMax", high, low, 1d);
        DigestValidator.Require("Rhino.Display.NativeDepthVariation", high > low && _last.Max > _last.Min);
    }
}
