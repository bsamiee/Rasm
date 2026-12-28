using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A texture the GPU has finished writing, for a viewport to draw. The owner is disposed of once, after the last frame that holds the texture. The viewport's own commands can still read it then, so nobody may write the texture again")]
public sealed class CameraFrame : IDisposable {
    private sealed class Shares(IDisposable owner) {
        private int _held = 1;

        internal bool Taken() {
            int held = Volatile.Read(ref _held);
            while (held > 0 && Interlocked.CompareExchange(ref _held, held + 1, held) is var seen && seen != held)
                held = seen;
            return held > 0;
        }

        internal void Returned() {
            if (Interlocked.Decrement(ref _held) is 0)
                owner.Dispose();
        }
    }

    private Shares? _shares;

    public IMTLTexture Texture { get; }
    public Option<ToneField.Grid> Tones { get; init; }
    public Option<SKColorSpace> ColorSpace { get; init; }

    [Description("Brightest light the colors hold, 1 for reference white. Light above it rolls off to fit the viewport")]
    public float EdrHeadroom { get; init; } = 1f;

    public CameraFrame(IMTLTexture texture, IDisposable owner) : this(texture, new Shares(owner)) { }

    private CameraFrame(IMTLTexture texture, Shares shares) => (Texture, _shares) = (texture, shares);

    public Option<CameraFrame> Retain()
        => Optional(Volatile.Read(ref _shares)).Filter(static shares => shares.Taken())
            .Map(shares => new CameraFrame(Texture, shares) { Tones = Tones, ColorSpace = ColorSpace, EdrHeadroom = EdrHeadroom });

    public void Dispose() => Interlocked.Exchange(ref _shares, value: null)?.Returned();
}

internal sealed record CameraSample(Guid Viewport, CameraPicture.FrameKey Source, Option<ToneField.Grid> Tones) : IDisposable {
    internal Option<(CameraFrame Picture, SKColorSpace ColorSpace, SKRect Frame)> Surface { get; init; }

    internal CameraSample Retained()
        => this with { Surface = Surface.Bind(static surface => surface.Picture.Retain().Map(picture => (picture, surface.ColorSpace, surface.Frame))) };

    internal bool SamePresentation(CameraSample other)
        => Viewport == other.Viewport && Source == other.Source && Tones == other.Tones
            && Surface.Map(static row => (row.Picture.Texture.Handle, row.ColorSpace, row.Frame))
            == other.Surface.Map(static row => (row.Picture.Texture.Handle, row.ColorSpace, row.Frame));

    public void Dispose() => Surface.Iter(static surface => surface.Picture.Dispose());
}

internal sealed record CameraAperture(
    WidgetPart Part, int Primitive, Seq<(Point2d Device, UnitPoint Image, double W, Option<double> Depth)> Vertices, Option<Rectangle3d> Sheet) {
    internal CameraPicture.FrameKey Source { get; init; }
    internal int Ordinal { get; init; }
    internal Option<(object Identity, int Primitive)> Site { get; init; }
}

public closed record PictureProjection {
    public sealed record Matched(Option<Guid> Viewport = default) : PictureProjection;
    public sealed record Screen(uint View) : PictureProjection;
    public sealed record Standing : PictureProjection;
    public sealed record Worn(IO<Option<CameraFrame>> Depth, float FallbackOpacity, int GridWidth, int GridHeight, float JumpThreshold) : PictureProjection;

    internal bool Flat => this is Matched or Screen;
}

public sealed record CameraPicture(CameraView Camera, object Identity, object Content, Func<Size, IO<CameraFrame>> Render) : Primitive {
    internal readonly record struct Track(PictureProjection Projection, Option<object> Group, object Identity);

    internal readonly record struct FrameKey(Track Track, CameraView Camera, object Content) {
        internal bool CanStandInFor(FrameKey requested) => Track == requested.Track && Camera.SameProjection(requested.Camera);
    }

    internal enum Availability {
        Loading,
        Ready,
        Failed,
        Outside,
    }

    internal readonly record struct ReadinessKey(Option<Guid> Viewport, FrameKey Frame, Option<(object Identity, int Primitive)> Site);

    internal readonly record struct Slot(bool Grouped, object Id, PictureProjection Projection, CameraView Camera);

    internal readonly record struct Placement(FrameScreenPort Port, SKRect Frame, SKRect Located, SKRect Surface, Size Size, Vector2 Grid, UnitRect Support) {
        internal Vector2 First => Clip(Frame.Left, Frame.Top);
        internal Vector2 Last => Clip(Frame.Right, Frame.Bottom);

        private Vector2 Clip(float x, float y) {
            Point2d clip = Port.ToMetalClip(new Point2d(x, y));
            return new Vector2((float)clip.X, (float)clip.Y);
        }

        internal Option<(UnitRect Clip, Seq<UnitPoint> Coverage)> ClipFor(CameraPicture picture) {
            UnitRect crop = picture.Clip.IfNone(UnitRect.Unit);
            (Vector2 low, Vector2 high) = (crop.Low.Vector, crop.High.Vector);
            (low, high) = picture is { SnapCropToPixels: true, FrameGroup.IsNone: true } && low.X < high.X && low.Y < high.Y
                ? (Vector2.Round(low * Grid) / Grid, Vector2.Round(high * Grid) / Grid) : (low, high);
            UnitRect clip = new(UnitPoint.Clamped(Vector2.Max(low, Support.Low.Vector)), UnitPoint.Clamped(Vector2.Min(high, Support.High.Vector)));
            Seq<UnitPoint> coverage = picture.Coverage(clip);
            return Conversions.Present(coverage.Count >= 3, (clip, coverage));
        }

        internal Option<CameraAperture> Aperture(CameraPicture picture, FrameKey source, Seq<UnitPoint> coverage, LengthUnit unit,
            Option<Transform> worldToClip, ReadOnlyMemory<Point4d> sections, bool plane) {
            FrameScreenPort screen = Port;
            Rectangle port = screen.Bounds;
            SKRect frame = Frame;
            Option<Rectangle3d> sheet = picture.Projection is PictureProjection.Screen ? None : Some(picture.Camera.In(unit).Sheet);
            Seq<(Point2d Device, UnitPoint Image, double W, Option<double> Depth)> projected = picture.Projection.Flat
                ? coverage.Map(at => (new Point2d(frame.Left - port.Left + (float)at.X * frame.Width,
                    frame.Top - port.Top + (float)at.Y * frame.Height), at, 1d, Option<double>.None)).Strict()
                : (from form in sheet
                   from matrix in worldToClip
                   where plane
                   select ProjectedCoverage(form, matrix, coverage, screen, sections)).IfNone([]);
            return from occurrence in picture.Occurrence
                   where projected.Count >= 3
                   select new CameraAperture(occurrence.Part, occurrence.Primitive, projected, sheet) {
                       Source = source,
                       Ordinal = picture.OrdinalIn(occurrence.Part, occurrence.Primitive),
                       Site = picture.Site,
                   };
        }
    }

    public PictureProjection Projection { get; init; } = new PictureProjection.Matched();
    public Option<object> FrameGroup { get; init; }
    public Option<(string Loading, string Failed)> Unavailable { get; init; }
    public Option<UnitLine> Side { get; init; }
    public Option<UnitRect> Clip { get; init; }
    public bool SnapCropToPixels { get; init; } = true;
    public Option<(TimeProvider Clock, TimingCurve Curve)> Transition { get; init; }
    public Option<Size> MaximumPixels { get; init; }
    public Schedule Retry { get; init; } = Schedule.Never;
    public float Opacity { get; init; } = 1f;

    internal bool Output { get; init; }
    internal Option<(WidgetPart Part, int Primitive)> Occurrence { get; init; }
    internal Func<DisplayPipeline, DrawFrameStages, Seq<CameraAperture>, IO<Unit>>? Published { get; init; }
    internal Func<DisplayPipeline, bool>? Serves { get; init; }

    public (CameraPicture Left, CameraPicture Right) Divided(UnitLine edge, CameraPicture right, object group)
        => (this with { FrameGroup = Some(group), Side = Some(edge) },
            right with { FrameGroup = Some(group), Side = Some(new UnitLine(edge.To, edge.From)) });

    internal FrameKey Frame => new(new Track(Projection, FrameGroup, Identity), Camera, Content);

    internal Slot Batch => new(FrameGroup.IsSome, FrameGroup.IfNone(Identity), Projection, Camera);

    internal Option<Guid> ScopedViewport
        => Projection is PictureProjection.Matched matched ? matched.Viewport | Occurrence.Bind(static at => at.Part.Viewport)
            : Occurrence.Bind(static at => at.Part.Viewport);

    internal int OrdinalIn(WidgetPart part, int primitive)
        => part.Primitives.Take(primitive).Count(prior => prior is CameraPicture other && Equals(other.Identity, Identity));

    internal Option<(object Identity, int Primitive)> Site => Occurrence.Map(at => (
        DisplayIdentity.Target(at.Part).Map(static target => (object)target)
            .IfNone(() => at.Part.HoverKey.Map(static key => (object)key).IfNone(Identity)),
        OrdinalIn(at.Part, at.Primitive)));

    internal CameraPicture Mounted(WidgetPart part, int primitive, Func<DisplayPipeline, DrawFrameStages, Seq<CameraAperture>, IO<Unit>>? publish = null)
        => In(part.Viewport) with { Occurrence = Some((part, primitive)), Published = publish, Output = Output || part.Output };

    internal CameraPicture In(Option<Guid> viewport)
        => viewport.IsSome && Projection is PictureProjection.Matched { Viewport.IsNone: true }
            ? this with { Projection = new PictureProjection.Matched(viewport) } : this;

    // --- [AVAILABILITY]

    internal bool ActiveIn(Option<Guid> viewport) {
        Option<Guid> part = Occurrence.Bind(static at => at.Part.Viewport);
        return Opacity > 0f
            && Coverage(Clip.IfNone(UnitRect.Unit)).Count >= 3
            && part.ForAll(id => viewport.ForAll(target => target == id))
            && (Projection is not PictureProjection.Matched matched
                || (part.ForAll(id => matched.Viewport.ForAll(target => target == id))
                    && viewport.ForAll(id => matched.Viewport.ForAll(target => target == id))));
    }

    internal ReadinessKey ReadinessAt(Option<Guid> viewport) => new(viewport, Frame, Site);

    internal bool SamePlacement(CameraPicture other)
        => Frame == other.Frame && Opacity == other.Opacity && Clip == other.Clip && Side == other.Side
            && SnapCropToPixels == other.SnapCropToPixels && Transition == other.Transition && MaximumPixels == other.MaximumPixels
            && Retry == other.Retry && Unavailable == other.Unavailable && Output == other.Output
            && Occurrence.Bind(static at => at.Part.Viewport) == other.Occurrence.Bind(static at => at.Part.Viewport)
            && Site == other.Site && Published == other.Published && Serves == other.Serves;

    private Availability AvailabilityIn(Option<Guid> viewport, HashMap<ReadinessKey, Availability> readiness)
        => (readiness.Find(ReadinessAt(viewport)) || viewport.Bind(_ => readiness.Find(ReadinessAt(None)))).IfNone(Availability.Loading);

    internal static bool ReadyIn(Seq<CameraPicture> pictures, Guid viewport, HashMap<ReadinessKey, Availability> readiness)
        => pictures.Filter(picture => picture.ActiveIn(Some(viewport)))
            .ForAll(picture => picture.AvailabilityIn(Some(viewport), readiness) is Availability.Ready or Availability.Outside);

    internal static Seq<WidgetPart> Placeholders(WidgetPart part, HashMap<ReadinessKey, Availability> readiness)
        => part.Primitives.Map(static (primitive, index) => (Primitive: primitive, Index: index)).Bind(slot =>
            slot.Primitive is CameraPicture named
                ? named.Mounted(part, slot.Index).PlaceholdersFor(part, readiness)
                : []);

    private Seq<WidgetPart> PlaceholdersFor(WidgetPart owner, HashMap<ReadinessKey, Availability> readiness)
        => (from words in Unavailable
            where ActiveIn(None)
            let frame = Frame
            let site = Site
            select ScopedViewport.Match(
                Some: viewport => Placeholder(owner, words, Some(viewport), AvailabilityIn(Some(viewport), readiness)).ToSeq(),
                None: () => toSeq(readiness.Keys)
                    .Choose(key => key.Viewport.Filter(_ => key.Frame == frame && key.Site == site))
                    .Distinct().Strict() switch {
                        [] => Placeholder(owner, words, None, AvailabilityIn(None, readiness)).ToSeq(),
                        var viewports => viewports.Choose(viewport => Placeholder(owner, words, Some(viewport), AvailabilityIn(Some(viewport), readiness))).Strict(),
                    })).IfNone([]);

    private Option<WidgetPart> Placeholder(WidgetPart owner, (string Loading, string Failed) words, Option<Guid> viewport, Availability status)
        => (status switch {
            Availability.Loading => Some(words.Loading),
            Availability.Failed => Some(words.Failed),
            Availability.Ready or Availability.Outside => None,
        }).Bind(label => OutlineIn(Camera.Unit) is { Count: >= 3 } corners
            ? Some(new WidgetPart(new Path(corners.Map(static point => (ScalarPoint)point)) { Closed = true },
                new Label(label, Point3d.Origin + corners.Fold(Vector3d.Zero, static (sum, point) => sum + (point - Point3d.Origin)) / corners.Count)) {
                Viewport = viewport,
                Output = Output || owner.Output,
                Shown = owner.Shown,
                Role = WidgetRole.Content,
                Style = new WidgetStyle { Fill = WidgetStyleSheet.Tint(ColorBinding.Ground, 0.94d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always },
            })
            : None);

    internal static IO<Ref<HashMap<uint, CameraSample>>> Shown(Atom<Seq<CameraPicture>> pictures, Atom<HashMap<ReadinessKey, Availability>> ready, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? CameraPresentation.Shown(pictures, ready, document)
            : from samples in IO.lift(static () => Ref(HashMap<uint, CameraSample>()))
              from availability in pictures.ValueIO.Bind(held => UnavailableIn(ready, held))
              from watched in HostEvent.Of(pictures).Within(_ => pictures.ValueIO.Bind(held => UnavailableIn(ready, held)).OnMainThread)
              select samples;

    private static IO<Unit> UnavailableIn(Atom<HashMap<ReadinessKey, Availability>> ready, Seq<CameraPicture> held)
        => ready.SwapMaybeIO(prior => {
            HashMap<ReadinessKey, Availability> next = toHashMap(held.Filter(static picture => picture.ActiveIn(None))
                .Map(static picture => (picture.ReadinessAt(picture.ScopedViewport), Availability.Failed)).Distinct());
            return Conversions.Present(prior != next, next);
        }).Map(unit);

    // --- [PLACEMENT]

    internal Seq<Point3d> OutlineIn(LengthUnit unit) {
        Rectangle3d sheet = Camera.In(unit).Sheet;
        return Projection is PictureProjection.Screen ? [] : Coverage(Clip.IfNone(UnitRect.Unit)).Map(point => sheet.PointAt(point)).Strict();
    }

    private Seq<UnitPoint> Coverage(UnitRect crop) {
        Seq<UnitPoint> corners = Opacity > 0f && crop.Low.X < crop.High.X && crop.Low.Y < crop.High.Y ? PictureHandles.CornersOf(crop) : [];
        return Side.Map(edge => Clipped(corners.Map(static at => at.Vector), edge).Map(UnitPoint.Clamped)).IfNone(corners)
            .Distinct().Strict();
    }

    private static Seq<Vector2> Clipped(Seq<Vector2> corners, UnitLine edge) {
        Vector2 start = edge.From.Vector;
        Vector2 delta = edge.To.Vector - start;
        Vector2 normal = new(delta.Y, -delta.X);
        float SideOf(Vector2 point) => Vector2.Dot(normal, point - start);
        return Clipped(corners, point => SideOf(point), static (first, last, at) => Vector2.Lerp(first, last, (float)at));
    }

    private static Seq<T> Clipped<T>(Seq<T> vertices, Func<T, double> distance, Func<T, T, double, T> between)
        => vertices.Zip(vertices.Skip(1) + vertices.Take(1)).Bind(edge => (distance(edge.First), distance(edge.Second)) switch {
            ( >= 0d, >= 0d) => Seq(edge.First),
            ( >= 0d and < double.PositiveInfinity and var first, < 0d and > double.NegativeInfinity and var last)
                => Seq(edge.First, between(edge.First, edge.Second, first / (first - last))),
            ( < 0d and > double.NegativeInfinity and var first, >= 0d and < double.PositiveInfinity and var last)
                => Seq(between(edge.First, edge.Second, first / (first - last))),
            _ => [],
        }).Distinct().Strict();

    private static Seq<(Point2d Device, UnitPoint Image, double W, Option<double> Depth)> ProjectedCoverage(
        Rectangle3d sheet, Transform matrix, Seq<UnitPoint> coverage, FrameScreenPort port, ReadOnlyMemory<Point4d> sections) {
        Transform target = FrameScreenPort.RhinoToMetalClip;
        System.Drawing.Point origin = port.Bounds.Location;
        Seq<Vector2> crop = coverage.Map(static at => at.Vector).Strict();
        foreach (Point4d section in sections.Span)
            crop = Clipped(crop, at => {
                Point3d world = sheet.PointAt(UnitPoint.Clamped(at));
                return -(section.X * world.X + section.Y * world.Y + section.Z * world.Z + section.W);
            }, static (first, last, at) => Vector2.Lerp(first, last, (float)at));
        Seq<(Point4d Position, Vector2 Image)> vertices = crop
            .Map(at => (Homogeneous(sheet.PointAt(UnitPoint.Clamped(at)), matrix), at)).Strict();
        return Seq<Func<Point4d, double>>(static p => p.W + p.X, static p => p.W - p.X, static p => p.W + p.Y, static p => p.W - p.Y,
                static p => p.W + p.Z, static p => p.W - p.Z)
            .Fold(vertices, static (points, distance) => Clipped(points, value => distance(value.Position), Between))
            .Filter(static at => at.Position.W > 0d)
            .Map(at => {
                Point2d screen = port.ToScreen(new Point2d(at.Position.X / at.Position.W, at.Position.Y / at.Position.W));
                Point4d metal = at.Position;
                metal.Transform(target);
                return (new Point2d(screen.X - origin.X, screen.Y - origin.Y), UnitPoint.Clamped(at.Image), at.Position.W, Some(double.Clamp(metal.Z / metal.W, 0d, 1d)));
            }).Strict();

        static (Point4d, Vector2) Between((Point4d Position, Vector2 Image) first, (Point4d Position, Vector2 Image) last, double at)
            => (new Point4d(double.Lerp(first.Position.X, last.Position.X, at), double.Lerp(first.Position.Y, last.Position.Y, at),
                double.Lerp(first.Position.Z, last.Position.Z, at), double.Lerp(first.Position.W, last.Position.W, at)), Vector2.Lerp(first.Image, last.Image, (float)at));
    }

    private static Point4d Homogeneous(Point3d point, Transform matrix) {
        Point4d clip = new(point);
        clip.Transform(matrix);
        return clip;
    }

    [SupportedOSPlatform("macos")]
    internal Option<Placement> Framed(MetalFrameInfo pass, LengthUnit unit, Rectangle logical, Seq<CameraPicture> batch)
        => from port in pass.ScreenPort
           let bounds = port.Bounds
           let buffer = pass.FramebufferSize
           where buffer is { Width: > 0, Height: > 0 } && Camera.Pixels is { Width: > 0, Height: > 0 }
           let region = new SKRect(bounds.Left, bounds.Top, bounds.Right, bounds.Bottom)
           let drawable = SKRect.Intersect(region, SKRect.Create(pass.Pixels.Width, pass.Pixels.Height))
           where !drawable.IsEmpty
           from frame in Projection switch {
               PictureProjection.Screen => Some(region.AspectFit(new SKSize(Camera.Pixels.Width, Camera.Pixels.Height))),
               PictureProjection.Matched => pass.WorldToClip.Bind(matrix => Projected(Camera.In(unit).Sheet, matrix, port)),
               PictureProjection.Standing or PictureProjection.Worn => pass.WorldToClip.Map(_ => region),
           }
           where frame.IntersectsWith(drawable)
           let area = Projection.Flat && FrameGroup.IsNone && SnapCropToPixels
               ? new SKRect(float.Round(frame.Left, MidpointRounding.ToEven), float.Round(frame.Top, MidpointRounding.ToEven), float.Round(frame.Right, MidpointRounding.ToEven), float.Round(frame.Bottom, MidpointRounding.ToEven)) : frame
           where area is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }
           let extent = ExtentFor(area, buffer, batch, pass.Pixels != buffer)
           let grid = Projection.Flat ? new Vector2(area.Width, area.Height) : new Vector2(extent.Width, extent.Height)
           let support = Projection.Flat ? new UnitRect(InPicture(area, drawable.Left, drawable.Top), InPicture(area, drawable.Right, drawable.Bottom)) : UnitRect.Unit
           select new Placement(port, area,
               SKRect.Create(logical.Left + (area.Left - region.Left) * logical.Width / region.Width,
                   logical.Top + (area.Top - region.Top) * logical.Height / region.Height,
                   area.Width * logical.Width / region.Width, area.Height * logical.Height / region.Height),
               SKRect.Create((area.Left + pass.FramebufferOrigin.X) / buffer.Width, (area.Top + pass.FramebufferOrigin.Y) / buffer.Height,
                   area.Width / buffer.Width, area.Height / buffer.Height), extent, grid, support);

    private static Option<SKRect> Projected(Rectangle3d sheet, Transform matrix, FrameScreenPort port) {
        Seq<Point4d> corners = sheet.CornerPoints.Map(point => Homogeneous(point, matrix)).Strict();
        return from covered in Conversions.Present(corners.ForAll(static clip => clip.IsValid && clip.W > 0d), corners)
               let bounds = Box2d.Spanning(covered.Map(clip => port.ToScreen(new Point2d(clip.X / clip.W, clip.Y / clip.W)) - Point2d.Origin))
               select new SKRect((float)bounds.X.T0, (float)bounds.Y.T0, (float)bounds.X.T1, (float)bounds.Y.T1);
    }

    private static UnitPoint InPicture(SKRect picture, float x, float y)
        => UnitPoint.Clamped(new Vector2((x - picture.Left) / picture.Width, (y - picture.Top) / picture.Height));

    private Size ExtentFor(SKRect area, Size pixels, Seq<CameraPicture> batch, bool tiled) {
        (double width, double height) = Projection.Flat && !tiled ? (area.Width, area.Height) : (Camera.Pixels.Width, Camera.Pixels.Height);
        Size limit = batch.Choose(static picture => picture.MaximumPixels).Fold(Projection.Flat ? pixels : Camera.Pixels,
            static (size, bound) => new Size(int.Min(size.Width, bound.Width), int.Min(size.Height, bound.Height)));
        double scale = double.Min(1d, double.Min(limit.Width / width, limit.Height / height));
        return new Size(Pixels(width * scale, limit.Width), Pixels(height * scale, limit.Height));

        static int Pixels(double span, int most) => int.Clamp(int.CreateSaturating(double.Ceiling(span)), 1, most);
    }
}
