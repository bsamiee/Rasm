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
using Rhino.FileIO;
using Rhino.Geometry.Intersect;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The view a render draws, as the render settings of a model name it")]
public sealed record RenderView(RenderSettings.RenderingSources Source, string Name = "") {
    public static RenderView Active { get; } = new(RenderSettings.RenderingSources.ActiveViewport);

    public static RenderView Viewport(string title) => new(RenderSettings.RenderingSources.SpecificViewport, title);

    public static RenderView Named(string name) => new(RenderSettings.RenderingSources.NamedView, name);

    public static RenderView Snapshot(string name) => new(RenderSettings.RenderingSources.SnapShot, name);

    public static RenderView Of(RenderSettings settings)
        => new(settings.RenderSource, settings.RenderSource switch {
            RenderSettings.RenderingSources.ActiveViewport => "",
            RenderSettings.RenderingSources.SpecificViewport => settings.SpecificViewport,
            RenderSettings.RenderingSources.NamedView => settings.NamedView,
            RenderSettings.RenderingSources.SnapShot => settings.Snapshot,
        });

    public Step<RenderSettings> Chosen
        => Step.Write<RenderSettings>(settings => IO.lift(() => {
            settings.RenderSource = Source;
            return Source switch {
                RenderSettings.RenderingSources.ActiveViewport => unit,
                RenderSettings.RenderingSources.SpecificViewport => ignore(settings.SpecificViewport = Name),
                RenderSettings.RenderingSources.NamedView => ignore(settings.NamedView = Name),
                RenderSettings.RenderingSources.SnapShot => ignore(settings.Snapshot = Name),
            };
        }));

    [Description("The camera Rhino's Render command draws with now")]
    public static IO<CameraView> Rendering(RhinoDoc doc)
        => (from source in use(() => new RenderSourceView(doc))
            from view in use(Calls.Of(source.GetViewInfo))
            from camera in IO.lift(() => CameraView.Of(view, doc))
            select camera).Bracket().OnMainThread;

    public IO<CameraView> Camera(RhinoDoc doc)
        => Source switch {
            RenderSettings.RenderingSources.ActiveViewport or RenderSettings.RenderingSources.SpecificViewport => CameraView.Read(doc, Target),
            RenderSettings.RenderingSources.NamedView => CameraView.Read(doc, new NamedViewState(Name)),
            RenderSettings.RenderingSources.SnapShot => RenderSettingsSource.Within(doc, [Chosen], Rendering(doc)),
        };

    [Description("The viewport the view is drawn in. A named view and a snapshot borrow the active one")]
    public ViewportTarget Target => Source is RenderSettings.RenderingSources.SpecificViewport ? Name : ViewportTarget.Active;

    public IO<Size> ViewportSize(RhinoDoc doc)
        => Source is RenderSettings.RenderingSources.NamedView or RenderSettings.RenderingSources.SnapShot
            ? Camera(doc).Map(static camera => camera.Pixels)
            : Viewports.With(doc, Target, static port => IO.pure(port.Viewport.Size)).OnMainThread;

    internal IO<Size> Extent(RhinoDoc doc, RenderSettings settings) => settings.UseViewportSize ? ViewportSize(doc) : IO.pure(settings.ImageSize);

    public IO<bool> Exists(RhinoDoc doc)
        => IO.lift(() => Source switch {
            RenderSettings.RenderingSources.ActiveViewport => doc.Views.ActiveView is not null,
            RenderSettings.RenderingSources.SpecificViewport => doc.Views.Find(Name, compareCase: false) is not null,
            RenderSettings.RenderingSources.NamedView => doc.NamedViews.FindByName(Name) >= 0,
            RenderSettings.RenderingSources.SnapShot => doc.Snapshots.Names.Contains(Name, StringComparer.OrdinalIgnoreCase),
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

[Description("Pixels of a picture, those of its view where none are stated, and how densely it prints")]
public sealed record RenderSize(Option<Size> Pixels = default) {
    public Option<PrintResolution> Print { get; init; }

    [Description("The size Rhino's Render command draws at now")]
    public static ReadModel<Size> Rendering { get; } = new(
        DocumentEvents.PropertiesChanged.Marks() + DocumentEvents.UndoRedone.Marks(),
        static doc => IO.lift(() => RenderPipeline.RenderSize(doc, fromRenderSources: true)));

    public static RenderSize Of(RenderSettings settings)
        => settings.UseViewportSize ? new() : new(settings.ImageSize) { Print = Some(PrintResolution.Of(settings)) };

    public Step<RenderSettings> Chosen
        => Step.Write<RenderSettings>(settings => IO.lift(() => {
            settings.UseViewportSize = Pixels.IsNone;
            _ = Pixels.Iter(pixels => settings.ImageSize = pixels);
            _ = Print.Iter(print => (settings.ImageDpi, settings.ImageUnitSystem) = (print.PerInch, print.Unit));
        }));

    public static Seq<RenderSize> Offered(IEnumerable<Size> presets) => [new(), .. toSeq(presets).Map(static size => new RenderSize(size))];

    public static IO<Seq<RenderSize>> Offered(RenderSettingsSource source) => source switch {
        RhinoDoc doc => IO.lift(() => Offered(doc.CustomRenderSizes)).OnMainThread,
        ICollapsibleSection section => SectionModels.Read(section, Provider.RhinoSettings, static data => IO.lift(() => Offered(data.GetCustomRenderSizes()))),
        File3dm or RenderSettings => RenderSettingsSource.Read(source, static settings => IO.lift(() => Offered([settings.ImageSize]))),
    };
}

[Description("A part of a view: one of Rhino's safe frames, a share of the picture or pixels of the viewport")]
public closed record RenderRegion {
    public sealed record SafeFrameArea(bool IsTitle) : RenderRegion;
    public sealed record Share(UnitRect Area) : RenderRegion;
    public sealed record Pixels(Rectangle Area) : RenderRegion;

    public static RenderRegion ActionFrame { get; } = new SafeFrameArea(IsTitle: false);

    public static RenderRegion TitleFrame { get; } = new SafeFrameArea(IsTitle: true);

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
            SafeFrameArea { IsTitle: false } => Guide(extent, frame.Enabled && frame.ActionFrameOn, frame.ActionFrameXScale, frame.ActionFrameYScale, frame.ActionFrameLinked),
            SafeFrameArea => Guide(extent, frame.Enabled && frame.TitleFrameOn, frame.TitleFrameXScale, frame.TitleFrameYScale, frame.TitleFrameLinked),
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
