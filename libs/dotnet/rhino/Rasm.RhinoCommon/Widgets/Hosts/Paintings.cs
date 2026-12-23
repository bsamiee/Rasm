using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Riok.Mapperly.Abstractions;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Paintings {
    private sealed record Raster(View View, SolvedTheme Theme, float Width, float Scale, SKSize Size, DisplayImage.Pixels Image, Mount Mount) {
        internal PartInput Input { get; } = new PartInput.Press(new StateEdit((_, at) => Pressed(Mount, new SKPoint((float)at.X * Size.Width, (float)at.Y * Size.Height))));
    }

    internal abstract record Asset(DisplayImage? Source) {
        internal sealed record Image(DisplayImage Value, double Dpi) : Asset(Value);
        internal sealed record Inset(DisplayImage.Pixels Value, int Side, double Zoom, UnitPoint Sample, SKFilterMode Filter,
            Option<LensOutline> Mask, Color Wash, Color Rim, float Width, double Opacity) : Asset(Value);
        internal sealed record Label(object Key, Action<SKCanvas> Draw) : Asset((DisplayImage?)null) {
            public bool Equals([NotNullWhen(true)] Label? other) => other is not null && Key.Equals(other.Key);
            public override int GetHashCode() => Key.GetHashCode();
        }
    }

    internal sealed record RasterArea(Asset Asset, Size Size, Rectangle Crop) {
        internal Fin<DisplayBitmap> Bitmap() => Asset switch {
            Asset.Image { Value: DisplayImage.Pixels pixels } => Source(pixels),
            Asset.Image { Value: DisplayImage.Svg svg } => (svg with { Size = Size }).Raster.Bind(pixels => IO.lift(() => Source(pixels))).RunSafe(),
            Asset.Image { Value: DisplayImage.Path path, Dpi: var dpi } => Render(canvas => Outlined(canvas, path, (float)dpi)),
            Asset.Inset lens => Render(canvas => Clipped(canvas, lens)),
            Asset.Label label => Render(label.Draw),
            _ => Fault.Of(RhinoReason.Unsupported, Asset),
        };

        private Fin<DisplayBitmap> Source(DisplayImage.Pixels pixels) => Crop.Size == Size ? pixels.Bitmap() : Render(canvas => {
            using SKImage source = Copied(pixels);
            canvas.Translate(0f, pixels.BottomUp ? Size.Height : 0f);
            canvas.Scale(1f, pixels.BottomUp ? -1f : 1f);
            canvas.DrawImage(source, SKRect.Create(Size.Width, Size.Height), new SKSamplingOptions(SKFilterMode.Linear));
        });

        private Fin<DisplayBitmap> Render(Action<SKCanvas> draw) => Rasterized(Crop.Size, canvas => {
            canvas.Translate(-Crop.X, -Crop.Y);
            draw(canvas);
        });
    }

    private static readonly Key s_pane = new Key.Named(nameof(Primitive.Painting));
    private readonly ConditionalWeakTable<object, Atom<HashMap<int, Raster>>> _painted = [];

    // --- [MOUNTING]

    internal IO<(Widget Widget, Seq<CameraPicture> Pictures)> Mounted(Widget widget, Option<SolvedTheme> theme, Option<SessionView> session,
        HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability> readiness) {
        float scale = session.Map(static view => view.Stage.Scale).IfNone(1f);
        bool animate = theme.ForAll(static solved => solved.Motion == MotionLevel.Full);
        return !widget.Parts.Exists(static part => part.Primitives.Exists(static primitive => primitive is Primitive.Painting or CameraPicture))
            ? IO.pure((widget, Seq<CameraPicture>()))
            : from placed in widget.Parts.MapM(Place)
              let parts = placed.Bind(static row => row.Parts).Strict()
              let pictures = placed.Bind(static row => row.Pictures).Strict()
              select (widget with { Parts = parts }, pictures);

        IO<(Seq<WidgetPart> Parts, Seq<CameraPicture> Pictures)> Place(WidgetPart part) {
            bool output = widget.Output || part.Output;
            Seq<(Primitive Value, int Index)> slots = part.Primitives.Map(static (value, index) => (value, index));
            Seq<CameraPicture> pictures = slots.Choose(slot => Optional(slot.Value as CameraPicture).Map(picture => picture.Mounted(part, slot.Index) with {
                Output = output,
                Transition = animate ? picture.Transition : None,
            })).Strict();
            Seq<WidgetPart> labels = pictures.IsEmpty ? [] : CameraPicture.Placeholders(part, readiness).Map(label => label with { Output = output });
            Seq<(Primitive.Painting View, int Index)> views = slots.Choose(static slot => Optional(slot.Value as Primitive.Painting).Map(view => (view, slot.Index)));
            Seq<Primitive> kept = part.Primitives.Filter(static primitive => primitive is not Primitive.Painting).Strict();
            Seq<WidgetPart> original = kept.IsEmpty ? [] : [part with { Primitives = kept }];
            return views.IsEmpty ? IO.pure((Seq(part) + labels, pictures))
                : from painted in theme.Traverse(solved => views.MapM(row => Painted(part, row.Index, row.View, solved, scale)
                      .Map(raster => Image(row.View, row.Index, raster)))).As()
                  select (original + labels + painted.IfNone([]), pictures);

            WidgetPart Image(Primitive.Painting view, int index, Raster raster) {
                WidgetPart image = part with {
                    Identity = kept.IsEmpty && index is 0 ? part.Identity : raster.Input,
                    Primitives = [new Primitive.Image(raster.Image, view.At, view.Width, view.Width * (raster.Size.Height / raster.Size.Width))],
                };
                return view.Interactive
                    ? image with { Input = raster.Input, FocusKey = part.StableTarget.Map(key => new Key.Ordinal((uint)index).Under(key)) }
                    : image with {
                        Input = new PartInput.Passive(),
                        FocusKey = None,
                        Secondary = None,
                        Click = None,
                        Step = None,
                        Scroll = None,
                        Tooltip = None,
                        IsMenu = false,
                    };
            }
        }
    }

    internal static bool SamePictures(Seq<CameraPicture> prior, Seq<CameraPicture> next)
        => prior.Count == next.Count && prior.Zip(next).ForAll(static pair =>
            (pair.First with { Published = null, Serves = null }).SamePlacement(pair.Second with { Published = null, Serves = null })
            && pair.First.Occurrence.Map(static item => DisplayIdentity.Site.Of(item.Part)) == pair.Second.Occurrence.Map(static item => DisplayIdentity.Site.Of(item.Part)));

    internal static bool CanEdit(CameraAperture aperture)
        => aperture.Part.Primitives.At(aperture.Primitive).Exists(primitive => primitive is CameraPicture picture
            && picture.In(aperture.Part.Viewport).Frame == aperture.Source);

    private IO<Raster> Painted(WidgetPart part, int index, Primitive.Painting painting, SolvedTheme theme, float scale) {
        float width = (float)painting.Width.Value(ScalarScope.Still);
        Atom<HashMap<int, Raster>> cached = _painted.GetValue(part.Identity, static _ => Atom(HashMap<int, Raster>()));
        return cached.Value.Find(index).Filter(row => ReferenceEquals(row.View, painting.View) && ReferenceEquals(row.Theme, theme)
                && row.Width == width && row.Scale == scale)
            .Match(Some: IO.pure, None: () => Drawn().Bracket());

        Stage StageAt(float height) {
            SKRect area = SKRect.Create(width, height);
            return new Stage(area, scale) { Panel = Some((UnitPoint.Start, area)) };
        }

        IO<Raster> Drawn()
            => from valid in IO.lift(Fault.Unless(width > 0f && float.IsFinite(width), RhinoReason.OutOfRange, width))
               from opened in IO.lift(Mount.Over(StageAt(width), theme, theme.Host.Shaping)
                   .Show([new PaneContent(s_pane, new Place.Panel(), Tier.Body, painting.View) { Width = Sizing.Fill }], NodaTime.Duration.Zero))
               let height = opened.Next.Preferred(s_pane, new SKSize(width, 0f)).Map(static size => size.Height).Filter(static high => high > 0f).IfNone(width)
               let mounted = opened.Next.Measured(StageAt(height), theme, NodaTime.Duration.Zero)
               from pane in IO.lift(mounted.Next.Panes.Head.ToFin(Fault.Of(RhinoReason.Missing, painting.View)))
               let size = pane.Frame.Size
               from texture in use(new Composition(size, (pane.Painting, SKRect.Create(size), pane.Opacity))
                   .Image(new SKImageInfo(0, 0, SKColorType.Bgra8888, SKAlphaType.Premul), scale))
               from image in IO.lift(() => DisplayImage.Pixels.Of(texture))
               let raster = new Raster(painting.View, theme, width, scale, size, image, mounted.Next)
               from saved in cached.SwapIO(held => held.AddOrUpdate(index, raster))
               select raster;
    }

    private static IO<Unit> Pressed(Mount mount, SKPoint point) {
        InputEvent.Pointer At(EditPhase phase) => new(phase, point, PointerButton.Primary, 1);
        (Mount pressed, Dispatch begun) = mount.Receive(s_pane, At(EditPhase.Begin), NodaTime.Duration.Zero);
        (_, Dispatch ended) = pressed.Receive(s_pane, At(EditPhase.Commit), NodaTime.Duration.Zero);
        return begun.Combine(ended).Effects.Fold(unitIO, static (prior, next) => prior >> next);
    }

    // --- [RASTERS]

    private static Fin<DisplayBitmap> Rasterized(Size size, Action<SKCanvas> draw)
        => Try.lift(Fin<DisplayBitmap> () => {
            using SKSurface? surface = SKSurface.Create(new SKImageInfo(size.Width, size.Height, SKColorType.Bgra8888, SKAlphaType.Premul));
            return surface is null ? Fault.Of(RhinoReason.Unavailable, size) : Rendered(surface, draw);
        }).Run();

    private static Fin<DisplayBitmap> Rendered(SKSurface surface, Action<SKCanvas> draw) {
        surface.Canvas.Clear(SKColors.Transparent);
        draw(surface.Canvas);
        using SKImage? snapshot = surface.Snapshot();
        return snapshot is null ? Fault.Of(RhinoReason.Unavailable, surface) : DisplayImage.Pixels.Of(snapshot).Bind(static pixels => pixels.Bitmap());
    }

    private static SKImage Copied(DisplayImage.Pixels pixels)
        => pixels.Storage.Bind(storage => {
            unsafe {
                fixed (byte* bytes = pixels.Data.Span)
                    return Optional(SKImage.FromPixelCopy(new SKImageInfo(pixels.Size.Width, pixels.Size.Height, pixels.Format.Layout, SKAlphaType.Unpremul),
                        (nint)bytes, storage.Stride)).ToFin(Fault.Of(RhinoReason.Unavailable, pixels.Size));
            }
        }).ThrowIfFail();

    private static void Clipped(SKCanvas canvas, Asset.Inset lens) {
        using SKPathBuilder builder = new();
        float center = lens.Side / 2f;
        _ = lens.Mask.Match(
            Some: mask => builder.AddPoly([.. mask.Vertices.Map(at => new SKPoint(center * (1f + (float)at.X), center * (1f - (float)at.Y)))], close: true),
            None: () => builder.AddCircle(center, center, center - lens.Width / 2f));
        using SKPath clip = builder.Detach();
        using SKImage image = Copied(lens.Value);
        using SKPaint paint = new() { IsAntialias = true };
        _ = canvas.Save();
        canvas.ClipPath(clip, SKClipOperation.Intersect, antialias: true);
        canvas.DrawColor(Pigment(lens.Wash));
        float wide = (float)(lens.Zoom * image.Width);
        float high = (float)(lens.Zoom * image.Height);
        float y = (float)lens.Sample.Y;
        paint.Color = SKColors.White.WithAlpha(byte.CreateSaturating(double.Round(lens.Opacity * byte.MaxValue, MidpointRounding.ToEven)));
        canvas.Translate(center, center);
        canvas.Scale(1f, lens.Value.BottomUp ? -1f : 1f);
        canvas.DrawImage(image, SKRect.Create(-(float)lens.Sample.X * wide, -(lens.Value.BottomUp ? 1f - y : y) * high, wide, high),
            new SKSamplingOptions(lens.Filter), paint);
        canvas.Restore();
        paint.Color = Pigment(lens.Rim);
        paint.Style = SKPaintStyle.Stroke;
        paint.StrokeWidth = lens.Width;
        _ = lens.Width > 0f && lens.Rim.A > 0 ? fun(() => canvas.DrawPath(clip, paint))() : unit;
    }

    private static void Outlined(SKCanvas canvas, DisplayImage.Path image, float dpi) {
        using SKPathBuilder builder = new();
        image.Outline.Figures.Iter(figure => {
            builder.MoveTo(figure.Start.X, figure.Start.Y);
            figure.Segments.Iter(segment => {
                Action trace = segment switch {
                    PathSegment.Line { To: var to } => () => builder.LineTo(to.X, to.Y),
                    PathSegment.Quadratic { Control: var at, To: var to } => () => builder.QuadTo(at.X, at.Y, to.X, to.Y),
                    PathSegment.Cubic { First: var first, Second: var second, To: var to } => () => builder.CubicTo(first.X, first.Y, second.X, second.Y, to.X, to.Y),
                };
                trace();
            });
            if (figure.Closed) builder.Close();
        });
        using SKPath path = builder.Detach();
        canvas.Scale(dpi);
        image.Fill.Iter(fill => Filled(canvas, path, fill));
        image.Stroke.Iter(stroke => Stroked(canvas, path, stroke));
    }

    private static Unit Filled(SKCanvas canvas, SKPath path, PathFill fill) {
        using SKImage? image = fill is PathFill.Texture { Image: var pixels } ? Copied(pixels) : null;
        using SKShader? shader = fill switch {
            PathFill.Solid { Color: var color } => SKShader.CreateColor(Pigment(color)),
            PathFill.Gradient { Value: var gradient } => GradientOf(gradient),
            PathFill.Texture { Image.BottomUp: var reverse, Placement: var placed } => image?.ToShader(SKShaderTileMode.Decal, SKShaderTileMode.Decal,
                new SKSamplingOptions(SKFilterMode.Linear), Placed(placed, reverse ? image.Height : 0)),
        };
        byte alpha = fill is PathFill.Texture texture ? byte.CreateSaturating(float.Round(texture.Opacity * byte.MaxValue, MidpointRounding.ToEven)) : byte.MaxValue;
        using SKPaint paint = new() { IsAntialias = true, Shader = shader, Color = SKColors.White.WithAlpha(alpha) };
        return shader is null ? unit : fun(() => canvas.DrawPath(path, paint))();
    }

    private static SKMatrix Placed(Transform transform, int reversed) {
        SKMatrix placed = new((float)transform.M00, (float)transform.M01, (float)transform.M03, (float)transform.M10, (float)transform.M11, (float)transform.M13,
            (float)transform.M30, (float)transform.M31, (float)transform.M33);
        return reversed > 0 ? placed.PreConcat(SKMatrix.CreateScale(1f, -1f).PostConcat(SKMatrix.CreateTranslation(0f, reversed))) : placed;
    }

    private static SKShader? GradientOf(ColorGradient gradient) {
        ColorStop[] stops = gradient.GetColorStops();
        SKColor[] colors = [.. stops.Select(static stop => Pigment(stop.Color))];
        float[] positions = [.. stops.Select(static stop => (float)stop.Position)];
        SKPoint from = new((float)gradient.StartPoint.X, (float)gradient.StartPoint.Y);
        double repeat = gradient.Repeat;
        Point3d end = gradient.StartPoint + (gradient.EndPoint - gradient.StartPoint) / double.Max(1d, double.Abs(repeat));
        SKPoint to = new((float)end.X, (float)end.Y);
        SKShaderTileMode tile = repeat switch { > 1d => SKShaderTileMode.Mirror, < -1d => SKShaderTileMode.Repeat, _ => SKShaderTileMode.Clamp };
        return colors switch {
            [] => null,
            [var color] => SKShader.CreateColor(color),
            _ when from == to => SKShader.CreateColor(colors[0]),
            _ when gradient.GradientType is GradientType.Radial or GradientType.RadialDisabled
                => SKShader.CreateRadialGradient(from, SKPoint.Distance(from, to), colors, positions, tile),
            _ => SKShader.CreateLinearGradient(from, to, colors, positions, tile),
        };
    }

    private static void Stroked(SKCanvas canvas, SKPath path, DisplayPen pen) {
        using SKPaint paint = new() {
            IsAntialias = true,
            Style = SKPaintStyle.Stroke,
            StrokeCap = StrokeStyle.Cap(pen.CapStyle),
            StrokeJoin = StrokeStyle.Join(pen.JoinStyle),
            Color = Pigment(pen.HaloColor),
            StrokeWidth = pen.Thickness + 2f * pen.HaloThickness,
        };
        float[] pattern = pen.PatternAsArray();
        float scale = pen.PatternScale > 0f ? pen.PatternScale : 1f;
        float[] cycle = [.. (int.IsEvenInteger(pattern.Length) ? pattern : pattern.Concat(pattern)).Select(length => length * scale)];
        using SKPathEffect? dash = cycle.Length > 0 && cycle.Any(static length => length > 0f) ? SKPathEffect.CreateDash(cycle,
            pen.PatternOffset == Rhino.RhinoMath.UnsetSingle ? 0f : pen.PatternOffset) : null;
        paint.PathEffect = dash;
        _ = pen.HaloThickness > 0f && pen.HaloColor.A > 0 ? fun(() => canvas.DrawPath(path, paint))() : unit;
        paint.Color = Pigment(pen.Color);
        paint.StrokeWidth = pen.Thickness;
        _ = pen.Thickness > 0f && pen.Color.A > 0 ? fun(() => canvas.DrawPath(path, paint))() : unit;
    }

    private static SKColor Pigment(Color color) => new(color.R, color.G, color.B, color.A);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Mapper]
internal static partial class StrokeStyle {
    [MapEnum(EnumMappingStrategy.ByName)]
    [MapEnumValue(LineCapStyle.Flat, SKStrokeCap.Butt)]
    internal static partial SKStrokeCap Cap(LineCapStyle style);

    [MapEnum(EnumMappingStrategy.ByName)]
    internal static partial SKStrokeJoin Join(LineJoinStyle style);
}
