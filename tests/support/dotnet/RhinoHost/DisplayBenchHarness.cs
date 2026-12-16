using System.Drawing;
using System.Globalization;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Host;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class ViewportDisplayMode {
    public static readonly ViewportDisplayMode Wireframe = new(nameof(Wireframe), static () => DisplayModeDescription.WireframeId);
    public static readonly ViewportDisplayMode Shaded = new(nameof(Shaded), static () => DisplayModeDescription.ShadedId);
    public static readonly ViewportDisplayMode Rendered = new(nameof(Rendered), static () => DisplayModeDescription.RenderedId);
    public static readonly ViewportDisplayMode Arctic = new(nameof(Arctic), static () => DisplayModeDescription.AmbientOcclusionId);
    public static readonly ViewportDisplayMode Ghosted = new(nameof(Ghosted), static () => DisplayModeDescription.GhostedId);
    public static readonly ViewportDisplayMode Monochrome = new(nameof(Monochrome), static () => DisplayModeDescription.MonochromeId);

    [UseDelegateFromConstructor]
    public partial Guid Id();
}

public sealed record ViewportSpec(
    string Title,
    Size Size,
    ViewportDisplayMode Mode,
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

    public static DisplayModeDescription ResolveDisplayMode(ViewportDisplayMode mode)
        => DisplayModeDescription.GetDisplayMode(mode.Id())
        ?? (mode == ViewportDisplayMode.Arctic ? DisplayModeDescription.FindByName("Arctic") : null)
        ?? throw new InvalidOperationException($"Rhino display mode '{mode.Id()}' could not be resolved.");

    public static RhinoView OpenViewport(RhinoDoc doc, ViewportSpec spec, BoundingBox bounds) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(spec.Size.Width, nameof(spec));
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(spec.Size.Height, nameof(spec));
        return RhinoBenchHost.OnMainThread(() => {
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
        return RhinoBenchHost.OnMainThread(() => view.SpeedTest(warmupFrames, freezeDrawList: false, direction: 0, angleDeltaRadians));
    }

    // --- [SPEED_TEST]

    public static SpeedTestResult RunSpeedTest(RhinoView view, SpeedTestOptions options) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(options.FrameCount, nameof(options));
        ArgumentOutOfRangeException.ThrowIfNegative(options.WarmupFrames, nameof(options));
        return RhinoBenchHost.Run((
            from _ in when(options.WarmupFrames > 0, IO.lift(() => {
                _ = view.SpeedTest(options.WarmupFrames, options.FreezeDrawList, options.Direction, options.AngleDeltaRadians);
            })).As()
            from elapsed in IO.lift(() => view.SpeedTest(options.FrameCount, options.FreezeDrawList, options.Direction, options.AngleDeltaRadians))
            select double.IsFinite(elapsed) && elapsed > 0d
                ? new SpeedTestResult(options.FrameCount, options.FreezeDrawList, elapsed)
                : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"RhinoView.SpeedTest returned invalid elapsed seconds: {elapsed}."))).OnMainThread);
    }

    // --- [AUDIT]

    public static AuditReport Audit(RhinoDoc doc)
        => RhinoBenchHost.OnMainThread(() => {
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
