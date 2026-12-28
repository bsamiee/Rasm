using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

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

    [Description("The camera Rhino's Render command draws with now")]
    public static IO<CameraView> Rendering(RhinoDoc doc)
        => (from source in use(() => new RenderSourceView(doc))
            from view in use(Calls.Of(source.GetViewInfo))
            from camera in IO.lift(() => CameraView.Of(view, doc))
            select camera).Bracket().OnMainThread;

    public IO<CameraView> Camera(RhinoDoc doc)
        => this switch {
            Active or Specific => CameraView.Read(doc, Target),
            Named { View: var name } => CameraView.Read(doc, new NamedViewState(name)),
            Snapshot => RenderSettingsSource.Within(doc, [Chosen], Rendering(doc)),
        };

    public ViewportTarget Target
        => this switch {
            Specific { Viewport: var name } => name,
            Active or Named or Snapshot => ViewportTarget.Active,
        };

    public IO<Size> ViewportSize(RhinoDoc doc)
        => this switch {
            Active or Specific => Viewports.With(doc, Target, static port => IO.pure(port.Viewport.Size)).OnMainThread,
            Named or Snapshot => Camera(doc).Map(static camera => camera.Pixels),
        };

    public static Fin<RenderView> Of(RenderSettings settings)
        => settings.RenderSource switch {
            RenderSettings.RenderingSources.ActiveViewport => new Active(),
            RenderSettings.RenderingSources.SpecificViewport => new Specific(settings.SpecificViewport),
            RenderSettings.RenderingSources.NamedView => new Named(settings.NamedView),
            RenderSettings.RenderingSources.SnapShot => new Snapshot(settings.Snapshot),
        };

    public IO<bool> Exists(RhinoDoc doc)
        => IO.lift(() => this switch {
            Active => doc.Views.ActiveView is not null,
            Specific { Viewport: var name } => doc.Views.Find(name, compareCase: false) is not null,
            Named { View: var name } => doc.NamedViews.FindByName(name) >= 0,
            Snapshot { State: var name } => doc.Snapshots.Names.Contains(name, StringComparer.OrdinalIgnoreCase),
        }).OnMainThread;
}

public sealed record PrintResolution(double PerInch, UnitSystem Unit) {
    public static PrintResolution Of(RenderSettings settings) => new(settings.ImageDpi, settings.ImageUnitSystem);

    public Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Paper(Size pixels)
        => (PerInch, Unit) switch {
            ( > 0d and < double.PositiveInfinity, not (UnitSystem.None or UnitSystem.Unset or UnitSystem.CustomUnits))
                => Some((UnitsNet.Length.FromInches(pixels.Width / PerInch), UnitsNet.Length.FromInches(pixels.Height / PerInch))),
            _ => None,
        };

    [Description("Pixels that cover a paper of this size")]
    public Size Pixels((UnitsNet.Length Width, UnitsNet.Length Height) paper) {
        return new(Dots(paper.Width), Dots(paper.Height));

        int Dots(UnitsNet.Length side) => int.CreateChecked(double.Round(side.Inches.ToDouble() * PerInch, MidpointRounding.AwayFromZero));
    }
}

public closed record RenderSize {
    public sealed record Viewport : RenderSize;
    public sealed record Fixed(Size Pixels) : RenderSize {
        public Option<PrintResolution> Print { get; init; }
    }

    public static RenderSize Of(RenderSettings settings)
        => settings.UseViewportSize
            ? new Viewport()
            : new Fixed(settings.ImageSize) { Print = Some(PrintResolution.Of(settings)) };

    public Step<RenderSettings> Chosen
        => Step.Write<RenderSettings>(settings => IO.lift(() => this switch {
            Viewport => ignore(settings.UseViewportSize = true),
            Fixed { Pixels: var pixels, Print: var print } => ignore((settings.UseViewportSize, settings.ImageSize, settings.ImageDpi, settings.ImageUnitSystem) = (
                false, pixels, print.Map(static held => held.PerInch).IfNone(settings.ImageDpi), print.Map(static held => held.Unit).IfNone(settings.ImageUnitSystem))),
        }));

    public static Seq<RenderSize> Offered(IEnumerable<Size> presets) => [new Viewport(), .. toSeq(presets).Map<RenderSize>(static size => new Fixed(size))];

    public static IO<Seq<RenderSize>> Offered(RenderSettingsSource source) => source switch {
        RenderSettingsSource.Live { Document: var doc } => IO.lift(() => Offered(doc.CustomRenderSizes)).OnMainThread,
        RenderSettingsSource.Section { Host: var host } => SectionModels.Read(host, Provider.RhinoSettings, static data => IO.lift(() => Offered(data.GetCustomRenderSizes()))),
        RenderSettingsSource.Archive or RenderSettingsSource.Detached => RenderSettingsSource.Read(source, static settings => IO.lift(() => Offered([settings.ImageSize]))),
    };
}

public closed record RenderRegion {
    public sealed record Full : RenderRegion;
    public sealed record Action : RenderRegion;
    public sealed record Title : RenderRegion;
    public sealed record Share(UnitRect Area) : RenderRegion;
    public sealed record Pixels(Rectangle Area) : RenderRegion;

    public static Option<Share> Around(CameraView camera, Seq<BoundingBox> bounds, int padPixels, int minimumPixels)
        => camera.Pixels is { Width: > 0, Height: > 0 } size && padPixels >= 0 && minimumPixels >= 0
            ? camera.Map(CoordinateSystem.World, CoordinateSystem.Clip,
                depth: Some(bounds.Filter(static box => box.IsValid).Fold(BoundingBox.Empty, BoundingBox.Union))).ToOption().Bind(toClip => {
                    BoundingBox cube = new(new Point3d(-1d, -1d, -1d), new Point3d(1d, 1d, 1d));
                    Seq<Line> frustum = toClip.TryGetInverse(out Transform inverse)
                        ? toSeq(cube.GetEdges()).Map(edge => new Line(inverse * edge.From, inverse * edge.To)).Strict()
                        : [];
                    BoundingBox projected = new(bounds.Filter(static box => box.IsValid).Bind(box =>
                        toSeq(box.GetEdges()).Bind(edge => Clipped(edge, toClip))
                        + frustum.Bind(edge => Clipped(edge, box))).Map(point => toClip * point));
                    return Conversions.Present(projected).Map(box => {
                        (Fraction left, Fraction right) = Padded(box.Min.X, box.Max.X, size.Width, padPixels, minimumPixels);
                        (Fraction top, Fraction bottom) = Padded(-box.Max.Y, -box.Min.Y, size.Height, padPixels, minimumPixels);
                        return new Share(new UnitRect(new UnitPoint(left, top), new UnitPoint(right, bottom)));
                    });
                })
            : None;

    private static (Fraction Low, Fraction High) Padded(double low, double high, int pixels, int padPixels, int minimumPixels) {
        double start = double.Floor((low + 1d) * pixels / 2d) - padPixels;
        double end = double.Ceiling((high + 1d) * pixels / 2d) + padPixels;
        double width = double.Clamp(end - start, int.Min(pixels, int.Max(1, minimumPixels)), pixels);
        double first = double.Clamp(double.Floor((start + end - width) / 2d), 0d, pixels - width);
        float left = (float)(first / pixels);
        float right = (float)((first + width) / pixels);
        return (Fraction.Clamped(Edge(pixels, left) > first ? float.BitDecrement(left) : left),
            Fraction.Clamped(Edge(pixels, right) < first + width ? float.BitIncrement(right) : right));
    }

    private static Seq<Point3d> Clipped(Line edge, BoundingBox box)
        => Intersection.LineBox(edge, box, 0d, out Interval span) && Interval.FromIntersection(span, new Interval(0d, 1d)) is { IsValid: true } inside
            ? [edge.PointAt(inside.Min), edge.PointAt(inside.Max)]
            : [];

    private static Seq<Point3d> Clipped(Line edge, Transform toClip) {
        static Seq<double> Distances(Point4d point) => [point.W + point.X, point.W - point.X, point.W + point.Y, point.W - point.Y, point.W + point.Z, point.W - point.Z];

        Point4d start = new(edge.From);
        Point4d end = new(edge.To);
        start.Transform(toClip);
        end.Transform(toClip);
        (double low, double high) = Distances(start).Zip(Distances(end)).Fold((Low: 0d, High: 1d), static (span, pair) => pair switch {
            ( < 0d, < 0d) => (1d, 0d),
            ( < 0d, _) => (double.Max(span.Low, pair.First / (pair.First - pair.Second)), span.High),
            (_, < 0d) => (span.Low, double.Min(span.High, pair.First / (pair.First - pair.Second))),
            _ => span,
        });
        return low <= high ? [edge.PointAt(low), edge.PointAt(high)] : [];
    }

    public static Fin<Rectangle> Within(Size extent, Option<Rectangle> region = default) {
        Rectangle area = region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, extent));
        return Viewports.Fits(area, extent) ? area : Fault.Of(RhinoReason.OutOfRange, (area, extent));
    }

    public Fin<Rectangle> Of(Size extent, SafeFrame frame)
        => (this switch {
            Full => new Rectangle(System.Drawing.Point.Empty, extent),
            Action => Guide(extent, frame.Enabled && frame.ActionFrameOn, frame.ActionFrameXScale, frame.ActionFrameYScale, frame.ActionFrameLinked),
            Title => Guide(extent, frame.Enabled && frame.TitleFrameOn, frame.TitleFrameXScale, frame.TitleFrameYScale, frame.TitleFrameLinked),
            Share { Area: var area } => Rectangle.FromLTRB(
                Edge(extent.Width, (float)area.Low.X), Edge(extent.Height, (float)area.Low.Y), Edge(extent.Width, (float)area.High.X), Edge(extent.Height, (float)area.High.Y)),
            Pixels { Area: var area } => area,
        }).Bind(rectangle => Within(extent, rectangle));

    private Fin<Rectangle> Guide(Size extent, bool visible, double across, double down, bool linked)
        => from enabled in Fault.Unless(visible, RhinoReason.Missing, this)
           let vertical = linked ? across : down
           select Rectangle.FromLTRB(Edge(extent.Width, (1d - across) / 2d), Edge(extent.Height, (1d - vertical) / 2d),
               Edge(extent.Width, (1d + across) / 2d), Edge(extent.Height, (1d + vertical) / 2d));

    private static int Edge(int side, double fraction) => fraction is 1d ? side : int.CreateSaturating((float)fraction * side);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderFraming {
    public static ReadModel<Size> Extent { get; } = new(
        DocumentEvents.PropertiesChanged.Marks() + DocumentEvents.UndoRedone.Marks(),
        static doc => IO.lift(() => RenderPipeline.RenderSize(doc, fromRenderSources: true)));
}
