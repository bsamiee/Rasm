using System.Drawing;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Host;

[SmartEnum<string>]
public sealed partial class ViewportDisplayMode {
    public static readonly ViewportDisplayMode Wireframe = new(nameof(Wireframe), static () => DisplayModeDescription.WireframeId);
    public static readonly ViewportDisplayMode Shaded = new(nameof(Shaded), static () => DisplayModeDescription.ShadedId);
    public static readonly ViewportDisplayMode Rendered = new(nameof(Rendered), static () => DisplayModeDescription.RenderedId);

    [UseDelegateFromConstructor]
    public partial Guid Id();
}

public sealed record ViewportSpec(
    string Title,
    Size Size,
    ViewportDisplayMode Mode,
    DefinedViewportProjection Projection = DefinedViewportProjection.Perspective);

public static class DisplayBenchHarness {
    public static RhinoView OpenViewport(RhinoDoc doc, ViewportSpec spec, BoundingBox bounds)
        => RhinoBenchHost.OnMainThread(() => {
            using DisplayModeDescription mode = DisplayModeDescription.GetDisplayMode(spec.Mode.Id())
                ?? throw new InvalidOperationException($"Rhino display mode '{spec.Mode.Key}' could not be resolved.");
            RhinoView view = RhinoProcess.Floating(doc, spec.Title, spec.Projection, spec.Size);
            try {
                RhinoViewport viewport = view.MainViewport;
                viewport.DisplayMode = mode;
                _ = !bounds.IsValid || viewport.ZoomBoundingBox(bounds)
                    ? unit
                    : throw new InvalidOperationException($"Viewport '{spec.Title}' could not zoom to bounds {bounds}.");
                view.Redraw();
                return view;
            } catch {
                _ = view.Close();
                throw;
            }
        });

    public static double WarmUp(RhinoView view, int warmupFrames = 24, double angleDeltaRadians = 0.03) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(warmupFrames);
        return RhinoBenchHost.OnMainThread(() => view.SpeedTest(warmupFrames, freezeDrawList: false, direction: 0, angleDeltaRadians));
    }

    public static Unit RequireCleanAudit(RhinoDoc doc, string phase) {
        (bool valid, string log) = RhinoBenchHost.OnMainThread(() => RhinoProcess.Audit(doc));
        _ = RhinoBenchHost.Run(RhinoFaults.Current.Checked(phase, Console.Error.WriteLine));
        return valid ? unit : throw new InvalidOperationException($"RhinoDoc.Audit failed {phase}:{Environment.NewLine}{log}");
    }
}
