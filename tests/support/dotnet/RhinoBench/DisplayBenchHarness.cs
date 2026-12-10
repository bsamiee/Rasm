using System.Drawing;
using System.Globalization;
using Rasm.Rhino;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;

namespace Rasm.Benchmarks.Rhino;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ViewportDisplayMode {
    Wireframe = 0,
    Shaded = 1,
    Rendered = 2,
    Arctic = 3,
    Ghosted = 4,
    Monochrome = 5,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewportSpec(
    string Title,
    Size Size,
    ViewportDisplayMode Mode = ViewportDisplayMode.Shaded,
    DefinedViewportProjection Projection = DefinedViewportProjection.Perspective);

public sealed record SpeedTestOptions(
    int FrameCount = 100,
    bool FreezeDrawList = false,
    int Direction = 0,
    double AngleDeltaRadians = 0.03,
    int WarmupFrames = 24);

public sealed record SpeedTestResult(int FrameCount, bool FreezeDrawList, double ElapsedSeconds) {
    public double FramesPerSecond => ElapsedSeconds > 0d ? FrameCount / ElapsedSeconds : 0d;

    public double MillisecondsPerFrame => FrameCount > 0 ? ElapsedSeconds * 1000d / FrameCount : 0d;
}

public sealed record AuditReport(bool Valid, string Log);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayBenchHarness {

    // --- [VIEWPORTS]

    public static DisplayModeDescription ResolveDisplayMode(ViewportDisplayMode mode) =>
        DisplayModeDescription.GetDisplayMode(DisplayModeId(mode))
        ?? (mode is ViewportDisplayMode.Arctic ? DisplayModeDescription.FindByName("Arctic") : null)
        ?? throw new InvalidOperationException($"Rhino display mode '{mode}' could not be resolved.");

    private static Guid DisplayModeId(ViewportDisplayMode mode) =>
        mode switch {
            ViewportDisplayMode.Wireframe => DisplayModeDescription.WireframeId,
            ViewportDisplayMode.Shaded => DisplayModeDescription.ShadedId,
            ViewportDisplayMode.Rendered => DisplayModeDescription.RenderedId,
            ViewportDisplayMode.Arctic => DisplayModeDescription.AmbientOcclusionId,
            ViewportDisplayMode.Ghosted => DisplayModeDescription.GhostedId,
            ViewportDisplayMode.Monochrome => DisplayModeDescription.MonochromeId,
        };

    public static RhinoView OpenViewport(RhinoDoc doc, ViewportSpec spec, BoundingBox bounds) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(spec.Size.Width, nameof(spec));
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(spec.Size.Height, nameof(spec));
        return RhinoBenchHost.OnUiThread(() => {
            RhinoView view = Conversions.Required(doc.Views.Add(spec.Title, spec.Projection, new Rectangle(0, 0, spec.Size.Width, spec.Size.Height), floating: true)).ThrowIfFail();
            using DisplayModeDescription mode = ResolveDisplayMode(spec.Mode);
            RhinoViewport viewport = view.MainViewport;
            viewport.DisplayMode = mode;
            if (bounds.IsValid && !viewport.ZoomBoundingBox(bounds))
                throw new InvalidOperationException($"Viewport '{spec.Title}' could not zoom to bounds {bounds}.");
            view.Redraw();
            return view;
        });
    }

    public static double WarmUp(RhinoView view, int warmupFrames = 24, double angleDeltaRadians = 0.03) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(warmupFrames);
        return RhinoBenchHost.OnUiThread(() => view.SpeedTest(warmupFrames, freezeDrawList: false, direction: 0, angleDeltaRadians));
    }

    // --- [SPEED_TEST]

    public static SpeedTestResult RunSpeedTest(RhinoView view, SpeedTestOptions options) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(options.FrameCount, nameof(options));
        ArgumentOutOfRangeException.ThrowIfNegative(options.WarmupFrames, nameof(options));
        return RhinoBenchHost.OnUiThread(() => {
            if (options.WarmupFrames > 0)
                _ = view.SpeedTest(options.WarmupFrames, options.FreezeDrawList, options.Direction, options.AngleDeltaRadians);
            double elapsed = view.SpeedTest(options.FrameCount, options.FreezeDrawList, options.Direction, options.AngleDeltaRadians);
            return double.IsFinite(elapsed) && elapsed > 0d
                ? new SpeedTestResult(options.FrameCount, options.FreezeDrawList, elapsed)
                : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"RhinoView.SpeedTest returned invalid elapsed seconds: {elapsed}."));
        });
    }

    public static (SpeedTestResult Frozen, SpeedTestResult Live) RunPairedSpeedTest(
        RhinoView view,
        int frameCount = 100,
        int direction = 0,
        double angleDeltaRadians = 0.03,
        int warmupFrames = 24) =>
        (RunSpeedTest(view, new SpeedTestOptions(frameCount, FreezeDrawList: true, direction, angleDeltaRadians, warmupFrames)),
         RunSpeedTest(view, new SpeedTestOptions(frameCount, FreezeDrawList: false, direction, angleDeltaRadians, warmupFrames)));

    public static SpeedTestResult RunAuditedSpeedTest(RhinoDoc doc, RhinoView view, SpeedTestOptions options, string phase = "during SpeedTest") {
        SpeedTestResult result = RunSpeedTest(view, options);
        RequireCleanAudit(doc, phase);
        return result;
    }

    // --- [AUDIT]

    public static AuditReport Audit(RhinoDoc doc) =>
        RhinoBenchHost.OnUiThread(() => {
            using TextLog log = new();
            return new AuditReport(doc.Audit(log, attemptRepair: false), log.ToString());
        });

    public static Unit RequireCleanAudit(RhinoDoc doc, string phase = "after benchmark") {
        AuditReport report = Audit(doc);
        RhinoBenchHost.CheckFaults(phase);
        return report.Valid
            ? unit
            : throw new InvalidOperationException($"RhinoDoc.Audit failed {phase}:{Environment.NewLine}{report.Log}");
    }
}
