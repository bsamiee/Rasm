using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraFrame(TextureLease Texture) : IDisposable {
    public Option<ToneField.Grid> Tones { get; init; }
    public Option<SKColorSpace> ColorSpace { get; init; }

    public Option<CameraFrame> Retain() => Texture.Retain().Map(texture => this with { Texture = texture });

    public void Dispose() => Texture.Dispose();
}

internal sealed record CameraSample(Guid Viewport, CameraPicture.FrameKey Source, Option<ToneField.Grid> Tones) {
    internal Option<(TextureLease Texture, SKColorSpace ColorSpace, SKRect Frame)> Surface { get; init; }
}

public closed record PictureProjection {
    public sealed record Matched(Option<Guid> Viewport = default) : PictureProjection;
    public sealed record Screen(uint View) : PictureProjection;
    public sealed record Standing : PictureProjection;
    public sealed record Worn(IO<Option<TextureLease>> Depth, float FallbackOpacity, int GridWidth, int GridHeight, float JumpThreshold) : PictureProjection;

    internal bool Flat => this is Matched or Screen;
}

public sealed record CameraPicture(CameraView Camera, object Identity, object Content, Func<Size, IO<CameraFrame>> Render) : Primitive {
    internal static UnitRect FullFrame { get; } = new(UnitPoint.Start, UnitPoint.BottomTrailing);

    public PictureProjection Projection { get; init; } = new PictureProjection.Matched();
    public Option<object> FrameGroup { get; init; }
    public Option<(string Loading, string Failed)> Unavailable { get; init; }
    public Option<UnitLine> Side { get; init; }
    public Option<UnitRect> Clip { get; init; }
    public Option<(TimeProvider Clock, TimingCurve Curve)> Transition { get; init; }
    public Schedule Retry { get; init; } = Schedule.Never;
    public float Opacity { get; init; } = 1f;

    internal readonly record struct Track(PictureProjection Projection, Option<object> Group, object Identity);

    internal readonly record struct FrameKey(Track Track, CameraView Camera, object Content);

    internal FrameKey Frame => new(new Track(Projection, FrameGroup, Identity), Camera, Content);

    internal bool AwaitingAdoption { get; init; }

    internal CameraPicture In(Option<Guid> viewport)
        => viewport.IsSome && Projection is PictureProjection.Matched { Viewport.IsNone: true }
            ? this with { Projection = new PictureProjection.Matched(viewport) } : this;

    internal bool SamePlacement(CameraPicture other)
        => Frame == other.Frame && Opacity == other.Opacity && Clip == other.Clip && Side == other.Side
            && Transition == other.Transition && AwaitingAdoption == other.AwaitingAdoption && Unavailable == other.Unavailable;

    internal CameraPicture Adopted(HashMap<FrameKey, bool> readiness)
        => Unavailable.IsSome && Status(readiness).IsNone ? this with { AwaitingAdoption = true } : this;

    private Option<bool> Status(HashMap<FrameKey, bool> readiness) {
        FrameKey frame = Frame;
        return readiness.Find(frame) || Conversions.Present(FrameGroup.IsNone && readiness.Exists((key, ready) => ready && key.Track == frame.Track), value: true);
    }

    internal static Seq<WidgetPart> WithPlaceholders(WidgetPart part, HashMap<FrameKey, bool> readiness) {
        Option<(CameraPicture Picture, string Label)> Pending(Primitive primitive)
            => from named in Optional(primitive as CameraPicture)
               let picture = named.In(part.Viewport)
               from words in picture.Unavailable
               let status = picture.Status(readiness)
               where status != Some(value: true)
               select (picture, status.IsNone ? words.Loading : words.Failed);

        Seq<(Primitive Primitive, Option<(CameraPicture Picture, string Label)> Wait)> parts = part.Primitives.Map(primitive => (primitive, Pending(primitive))).Strict();
        return parts.ForAll(static row => row.Wait.IsNone) ? [part] : [
            .. parts.Filter(static row => row.Wait.IsNone).Map(static row => row.Primitive).Strict() is { IsEmpty: false } shown
                ? Seq(part with { Primitives = shown }) : [],
            .. parts.Choose(static row => row.Wait).Choose(row => row.Picture.Placeholder(row.Label, part.Viewport)),
        ];
    }

    private Option<WidgetPart> Placeholder(string label, Option<Guid> viewport)
        => Outline is { Count: >= 3 } corners
            ? Some(new WidgetPart(new Primitive.Path(corners.Map(static point => (ScalarPoint)point)) { Closed = true },
                new Primitive.Label(label, Point3d.Origin + corners.Fold(Vector3d.Zero, static (sum, point) => sum + (point - Point3d.Origin)) / corners.Count)) {
                Viewport = Projection is PictureProjection.Matched matched ? matched.Viewport | viewport : viewport,
                Role = WidgetRole.Content,
                Style = new WidgetStyle { Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ground, 0.94d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always },
            })
            : None;

    // --- [PLACEMENT]

    internal Seq<Point3d> Outline => OutlineOn(Camera.Sheet);

    private Seq<Point3d> OutlineOn(Rectangle3d sheet) {
        UnitRect crop = Clip.IfNone(FullFrame);
        Seq<UnitPoint> corners = Projection is not PictureProjection.Screen && Opacity > 0f && crop.Low.X < crop.High.X && crop.Low.Y < crop.High.Y
            ? PictureHandles.CornersOf(crop) : [];
        return Side.Map(edge => Clipped(corners.Map(static at => at.Vector), edge).Map(UnitPoint.Clamped)).IfNone(corners)
            .Map(point => sheet.PointAt(point)).Distinct().Strict();
    }

    private static Seq<Vector2> Clipped(Seq<Vector2> corners, UnitLine edge) {
        Vector2 start = edge.From.Vector;
        Vector2 delta = edge.To.Vector - start;
        Vector2 normal = new(delta.Y, -delta.X);
        float SideOf(Vector2 point) => Vector2.Dot(normal, point - start);
        return corners.Zip(corners.Skip(1) + corners.Take(1)).Bind(pair => (SideOf(pair.First), SideOf(pair.Second)) switch {
            ( >= 0f, >= 0f) => Seq(pair.First),
            ( < 0f, < 0f) => Seq<Vector2>(),
            var (from, to) => (from >= 0f ? Seq(pair.First) : Seq<Vector2>()).Add(Vector2.Lerp(pair.First, pair.Second, from / (from - to))),
        });
    }

    [SupportedOSPlatform("macos")]
    internal readonly record struct Placement(MTLViewport Region, MTLViewport Picture, SKRect Located, SKRect Surface, Size Size);

    [SupportedOSPlatform("macos")]
    internal Option<Placement> Framed(RhinoViewport viewport, LengthUnit unit, Size client, System.Drawing.Point origin, Size pixels) {
        if (client is not { Width: > 0, Height: > 0 } || pixels is not { Width: > 0, Height: > 0 }) return None;
        SKRect drawable = SKRect.Create(viewport.Bounds.Width, viewport.Bounds.Height);
        Rectangle3d surface = Camera.In(unit).Sheet;
        bool screen = Projection is PictureProjection.Screen;
        bool grouped = FrameGroup.IsSome;
        SKRect picture = screen ? drawable.AspectFit(new SKSize(Camera.Pixels.Width, Camera.Pixels.Height))
            : viewport.ProjectBounds(surface.CornerPoints).IfNone(SKRect.Empty);
        SKRect bounds = screen || grouped || (Clip.IsNone && Side.IsNone) ? picture : viewport.ProjectBounds(OutlineOn(surface)).IfNone(SKRect.Empty);
        SKRect area = Physical(picture);
        float resolution = float.Min(1f, float.Min(pixels.Width / area.Width, pixels.Height / area.Height));
        return !drawable.IntersectsWith(bounds) || area is not { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity } ? None
            : new Placement(Viewport(Physical(drawable, round: false)), Viewport(area), SKRect.Create(bounds.Left + origin.X, bounds.Top + origin.Y, bounds.Width, bounds.Height),
                SKRect.Create(area.Left / pixels.Width, area.Top / pixels.Height, area.Width / pixels.Width, area.Height / pixels.Height),
                Projection.Flat ? new Size(Fitted(area.Width), Fitted(area.Height)) : Camera.Pixels);

        SKRect Physical(SKRect frame, bool round = true) {
            float x = (float)pixels.Width / client.Width;
            float y = (float)pixels.Height / client.Height;
            SKRect scaled = new((origin.X + frame.Left) * x, (origin.Y + frame.Top) * y, (origin.X + frame.Right) * x, (origin.Y + frame.Bottom) * y);
            return grouped || !round ? scaled : new SKRect(
                float.Round(scaled.Left), float.Round(scaled.Top), float.Round(scaled.Right), float.Round(scaled.Bottom));
        }

        int Fitted(float extent) => int.Max(1, int.CreateSaturating(float.Ceiling(extent * resolution)));

        static MTLViewport Viewport(SKRect frame) => new(frame.Left, frame.Top, frame.Width, frame.Height, 0d, 1d);
    }

    internal readonly record struct Slot(bool Grouped, object Id, PictureProjection Projection);

    internal Slot Batch => new(FrameGroup.IsSome, FrameGroup.IfNone(Identity), Projection);

    internal static IO<Atom<HashMap<uint, CameraSample>>> Shown(Atom<Seq<CameraPicture>> pictures, Atom<HashMap<FrameKey, bool>> ready, RhinoDoc document)
        => OperatingSystem.IsMacOS()
            ? from scope in IO.env
              from tolerances in Tolerances.Read(document)
              from samples in Scopes.Acquired(atomIO(HashMap<uint, CameraSample>()), static held => held.SwapIO(static _ => []).Map(unit))
              from progressed in MainLoop.Mailbox<CameraPresentation.SlotKey, IO<Unit>>(static rows => Calls.Each(toSeq(rows.Values)).Map(unit).OnMainThread)
              from enabled in new CameraPresentation(pictures, ready, document, samples, tolerances, scope, progressed).Enabled
              select samples
            : pictures.ValueIO.Bind(static held => held.IsEmpty
                ? atomIO(HashMap<uint, CameraSample>())
                : IO.fail<Atom<HashMap<uint, CameraSample>>>(Fault.Of(RhinoReason.Unavailable, typeof(CameraPicture))));
}
