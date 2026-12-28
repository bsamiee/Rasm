using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Metal;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Styling;
using Rhino;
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

    internal static bool Readable(IMTLTexture texture)
        => OperatingSystem.IsMacOS() && texture is {
            TextureType: MTLTextureType.k2D, FramebufferOnly: false,
            StorageMode: MTLStorageMode.Shared or MTLStorageMode.Managed or MTLStorageMode.Private, Usage: var usage
        }
            && (usage is MTLTextureUsage.Unknown || usage.HasFlag(MTLTextureUsage.ShaderRead));

    internal bool ReadableOn(nint device) => OperatingSystem.IsMacOS() && Readable(Texture) && Texture.Device.Handle == device;

    internal unsafe rhino_picture_frame Lowered(Option<CameraFrame> depth) {
        (rhino_picture_primaries primaries, bool linear) = (from space in ColorSpace
                                                            from gamut in space.ToColorSpaceXyz() switch {
                                                                var matrix when matrix == SKColorSpaceXyz.Srgb => Some(rhino_picture_primaries.srgb),
                                                                var matrix when matrix == SKColorSpaceXyz.DisplayP3 => Some(rhino_picture_primaries.display_p3),
                                                                _ => Option<rhino_picture_primaries>.None,
                                                            }
                                                            where space.GammaIsLinear || space.GammaIsCloseToSrgb
                                                            select (gamut, space.GammaIsLinear)).IfNone((rhino_picture_primaries.target, false));
        return new() {
            texture = (void*)(nint)Texture.Handle, depth = (void*)depth.Map(static held => (nint)held.Texture.Handle).IfNone(0),
            primaries = primaries, headroom = EdrHeadroom, linear = linear,
        };
    }

    public void Dispose() => Interlocked.Exchange(ref _shares, value: null)?.Returned();
}

[Description("What a widget last drew of a camera picture in one view, for an interface that lies over it")]
public sealed record CameraSample(Guid Viewport, Option<ToneField.Grid> Tones) : IDisposable {
    internal CameraPicture.FrameKey Source { get; init; }

    public Option<(CameraFrame Picture, SKColorSpace ColorSpace, SKRect Frame)> Surface { get; init; }

    internal CameraSample Retained()
        => this with { Surface = Surface.Bind(static surface => surface.Picture.Retain().Map(picture => (picture, surface.ColorSpace, surface.Frame))) };

    internal bool SamePresentation(CameraSample other)
        => Viewport == other.Viewport && Source == other.Source && Tones == other.Tones
            && Surface.Map(static row => (row.Picture.Texture.Handle, row.ColorSpace, row.Frame))
            == other.Surface.Map(static row => (row.Picture.Texture.Handle, row.ColorSpace, row.Frame));

    public void Dispose() => Surface.Iter(static surface => surface.Picture.Dispose());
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

    public PictureProjection Projection { get; init; } = new PictureProjection.Matched();
    public Option<object> FrameGroup { get; init; }
    public Option<(string Loading, string Failed)> Unavailable { get; init; }
    public Option<UnitLine> Side { get; init; }
    public Option<UnitRect> Clip { get; init; }
    public bool SnapCropToPixels { get; init; } = true;
    public Option<Size> MaximumPixels { get; init; }
    public Schedule Retry { get; init; } = Schedule.Never;
    public float Opacity { get; init; } = 1f;

    internal Option<(WidgetPart Part, int Primitive)> Occurrence { get; init; }

    public (CameraPicture Left, CameraPicture Right) Divided(UnitLine edge, CameraPicture right, object group)
        => (this with { FrameGroup = Some(group), Side = Some(edge) },
            right with { FrameGroup = Some(group), Side = Some(new UnitLine(edge.To, edge.From)) });

    internal FrameKey Frame => new(new Track(Projection, FrameGroup, Identity), Camera, Content);

    internal Slot Batch => new(FrameGroup.IsSome, FrameGroup.IfNone(() => (Identity, SnapCropToPixels, MaximumPixels)), Projection, Camera);

    internal bool Fills => this is { Projection: PictureProjection.Matched, Opacity: >= 1f, Clip.IsNone: true, Side.IsNone: true };

    internal Option<Guid> ScopedViewport
        => Projection is PictureProjection.Matched matched ? matched.Viewport | Occurrence.Bind(static at => at.Part.Viewport)
            : Occurrence.Bind(static at => at.Part.Viewport);

    internal Option<(object Identity, int Primitive)> Site => Occurrence.Map(at => (
        DisplayIdentity.Target(at.Part).Map(static target => (object)target)
            .IfNone(() => at.Part.HoverKey.Map(static key => (object)key).IfNone(Identity)),
        at.Part.Primitives.Take(at.Primitive).Count(prior => prior is CameraPicture other && Equals(other.Identity, Identity))));

    internal CameraPicture Mounted(WidgetPart part, int primitive)
        => this with {
            Occurrence = Some((part, primitive)),
            Projection = part.Viewport.IsSome && Projection is PictureProjection.Matched { Viewport.IsNone: true } ? new PictureProjection.Matched(part.Viewport) : Projection,
        };

    // --- [AVAILABILITY]

    internal bool ActiveIn(Option<Guid> viewport) {
        Option<Guid> part = Occurrence.Bind(static at => at.Part.Viewport);
        return Opacity > 0f && Camera.Pixels is { Width: > 0, Height: > 0 }
            && Coverage(Clip.IfNone(UnitRect.Unit)).Count >= 3
            && part.ForAll(id => viewport.ForAll(target => target == id))
            && (Projection is not PictureProjection.Matched matched
                || (part.ForAll(id => matched.Viewport.ForAll(target => target == id))
                    && viewport.ForAll(id => matched.Viewport.ForAll(target => target == id))));
    }

    internal ReadinessKey ReadinessAt(Option<Guid> viewport) => new(viewport, Frame, Site);

    private Availability AvailabilityIn(Option<Guid> viewport, HashMap<ReadinessKey, Availability> readiness)
        => (readiness.Find(ReadinessAt(viewport)) || viewport.Bind(_ => readiness.Find(ReadinessAt(None)))).IfNone(Availability.Loading);

    internal static bool ReadyIn(Seq<CameraPicture> pictures, Guid viewport, HashMap<ReadinessKey, Availability> readiness)
        => pictures.Filter(picture => picture.ActiveIn(Some(viewport)))
            .ForAll(picture => picture.AvailabilityIn(Some(viewport), readiness) is Availability.Ready or Availability.Outside);

    internal static Seq<WidgetPart> Placeholders(WidgetPart part, HashMap<ReadinessKey, Availability> readiness)
        => toSeq(part.Primitives.OfType<CameraPicture>()).Bind(picture => picture.PlaceholdersFor(part, readiness));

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
                Output = owner.Output,
                Shown = owner.Shown,
                Role = WidgetRole.Content,
                Style = new WidgetStyle { Fill = WidgetStyleSheet.Tint(ColorBinding.Ground, 0.94d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always },
            })
            : None);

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
        return corners.Zip(corners.Skip(1) + corners.Take(1)).Bind(side => (SideOf(side.First), SideOf(side.Second)) switch {
            ( >= 0f, >= 0f) => Seq(side.First),
            ( >= 0f and var first, < 0f and var last) => Seq(side.First, Vector2.Lerp(side.First, side.Second, first / (first - last))),
            ( < 0f and var first, >= 0f and var last) => Seq(Vector2.Lerp(side.First, side.Second, first / (first - last))),
            _ => [],
        });

        float SideOf(Vector2 point) => Vector2.Dot(normal, point - start);
    }

    internal Size ExtentFor(Vector2 area, Size pixels, Seq<CameraPicture> batch, bool tiled) {
        (double width, double height) = Projection.Flat && !tiled ? (area.X, area.Y) : (Camera.Pixels.Width, Camera.Pixels.Height);
        Size limit = batch.Choose(static picture => picture.MaximumPixels).Fold(Projection.Flat ? pixels : Camera.Pixels,
            static (size, bound) => new Size(int.Min(size.Width, bound.Width), int.Min(size.Height, bound.Height)));
        double scale = double.Min(1d, double.Min(limit.Width / width, limit.Height / height));
        return new Size(Pixels(width * scale, limit.Width), Pixels(height * scale, limit.Height));

        static int Pixels(double span, int most) => int.Clamp(int.CreateSaturating(double.Ceiling(span)), 1, most);
    }
}
