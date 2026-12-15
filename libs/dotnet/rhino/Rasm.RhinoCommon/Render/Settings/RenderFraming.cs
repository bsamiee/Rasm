using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Render;
using Rhino.Render.DataSources;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RenderView {
    public sealed record Active : RenderView;

    public sealed record Specific(string Viewport) : RenderView;

    public sealed record Named(string View) : RenderView;

    public sealed record Snapshot(string State) : RenderView;

    public Step<RenderSettings> Chosen
        => Step.Write<RenderSettings>(settings => IO.lift(() => this switch {
            Active => ignore(settings.RenderSource = RenderSettings.RenderingSources.ActiveViewport),
            Specific { Viewport: var name } => ignore((settings.RenderSource, settings.SpecificViewport) = (RenderSettings.RenderingSources.SpecificViewport, name)),
            Named { View: var name } => ignore((settings.RenderSource, settings.NamedView) = (RenderSettings.RenderingSources.NamedView, name)),
            Snapshot { State: var name } => ignore((settings.RenderSource, settings.Snapshot) = (RenderSettings.RenderingSources.SnapShot, name)),
        }));

    public ViewportTarget Target
        => this switch {
            Specific { Viewport: var name } => new ViewportTarget.Named(name),
            Active or Named or Snapshot => new ViewportTarget.Active(),
        };

    public static Fin<RenderView> Of(RenderSettings settings)
        => settings.RenderSource switch {
            RenderSettings.RenderingSources.ActiveViewport => new Active(),
            RenderSettings.RenderingSources.SpecificViewport => new Specific(settings.SpecificViewport),
            RenderSettings.RenderingSources.NamedView => new Named(settings.NamedView),
            RenderSettings.RenderingSources.SnapShot => new Snapshot(settings.Snapshot),
            var source => Fault.Of(RhinoReason.Unsupported, source),
        };

    public IO<bool> Exists(RhinoDoc doc)
        => IO.lift(() => this switch {
            Active => doc.Views.ActiveView is not null,
            Specific { Viewport: var name } => doc.Views.Find(name, compareCase: false) is not null,
            Named { View: var name } => doc.NamedViews.FindByName(name) >= 0,
            Snapshot { State: var name } => doc.Snapshots.Names.Contains(name, StringComparer.OrdinalIgnoreCase),
        });
}

public closed record RenderSize {
    public sealed record Viewport : RenderSize;

    public sealed record Fixed(Size Pixels) : RenderSize {
        public Option<(double Density, UnitSystem Unit)> Print { get; init; }
    }

    public Step<RenderSettings> Chosen
        => Step.Write<RenderSettings>(settings => IO.lift(() => this switch {
            Viewport => ignore(settings.UseViewportSize = true),
            Fixed { Pixels: var pixels, Print: var print } => ignore((settings.UseViewportSize, settings.ImageSize, settings.ImageDpi, settings.ImageUnitSystem) = (
                false, pixels, print.Map(static held => held.Density).IfNone(settings.ImageDpi), print.Map(static held => held.Unit).IfNone(settings.ImageUnitSystem))),
        }));

    public static Seq<RenderSize> Offered(RhinoSettings settings) => [new Viewport(), .. toSeq(settings.GetCustomRenderSizes()).Map<RenderSize>(static size => new Fixed(size))];
}

public closed record RenderRegion {
    public sealed record Full : RenderRegion;

    public sealed record Action : RenderRegion;

    public sealed record Title : RenderRegion;

    public sealed record Share(UnitRect Area) : RenderRegion;

    public sealed record Pixels(Rectangle Area) : RenderRegion;

    public Fin<Rectangle> Of(Size extent, SafeFrame frame)
        => (this switch {
            Full => Fin.Succ(new Rectangle(Point.Empty, extent)),
            Action => Guide(extent, frame.Enabled && frame.ActionFrameOn, frame.ActionFrameXScale, frame.ActionFrameLinked switch {
                true => frame.ActionFrameXScale,
                false => frame.ActionFrameYScale,
            }),
            Title => Guide(extent, frame.Enabled && frame.TitleFrameOn, frame.TitleFrameXScale, frame.TitleFrameLinked switch {
                true => frame.TitleFrameXScale,
                false => frame.TitleFrameYScale,
            }),
            Share { Area: var area } => Fin.Succ(Rectangle.FromLTRB(
                Edge(extent.Width, (float)area.Low.X), Edge(extent.Height, (float)area.Low.Y), Edge(extent.Width, (float)area.High.X), Edge(extent.Height, (float)area.High.Y))),
            Pixels { Area: var area } => Fin.Succ(area),
        })
            .Bind(rectangle => Fault.Unless(rectangle is { Width: > 0, Height: > 0 } && new Rectangle(Point.Empty, extent).Contains(rectangle), RhinoReason.OutOfRange, (rectangle, extent))
                .Map(_ => rectangle));

    private Fin<Rectangle> Guide(Size extent, bool on, double across, double down)
        => Fault.Unless(on, RhinoReason.Missing, this).Map(_ => Rectangle.FromLTRB(
            Edge(extent.Width, (1d - across) / 2d), Edge(extent.Height, (1d - down) / 2d), Edge(extent.Width, (1d + across) / 2d), Edge(extent.Height, (1d + down) / 2d)));

    private static int Edge(int side, double fraction) => (int)((float)fraction * side);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderFraming {
    public static ReadModel<Size> Extent { get; } = new(
        DocumentEvents.PropertiesChanged.Marks + DocumentEvents.UndoRedone.Marks,
        static doc => IO.lift(() => RenderPipeline.RenderSize(doc, fromRenderSources: true)));
}
