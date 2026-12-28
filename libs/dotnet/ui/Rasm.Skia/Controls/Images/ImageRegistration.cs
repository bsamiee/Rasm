using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ImageRegistration {
    private static readonly HashMap<(int XX, int XY, int YX, int YY), SKEncodedOrigin> s_axes = toHashMap(
        Enum.GetValues<SKEncodedOrigin>().Distinct().Select(static origin => (Axes(ImageSource.Encoded.Oriented(origin, new SKSizeI(1, 1)).Matrix), origin)));

    internal static SKRect Unit { get; } = SKRect.Create(1f, 1f);
    internal static Entrance Cut { get; } = new Entrance.Cut();
    internal static ViewStyle Viewport { get; } = ViewStyle.Unpainted with {
        Clips = true,
        Lengths = [(LengthProperty.Radius, new StyleLength(0f))],
    };

    internal static ElementStyle Clipped { get; } = ElementStyle.Styled(new StyleRole(), Viewport);
    internal static ViewStyle IsolatedGroup { get; } = Viewport with { Blend = SKBlender.CreateBlendMode(SKBlendMode.SrcOver) };
    internal static ElementStyle Isolated { get; } = ElementStyle.Styled(new StyleRole(), IsolatedGroup);

    public static ImageRegistration Whole { get; } = new();

    public SKRect Window { get; init => field = value.Standardized; } = Unit;
    public SKEncodedOrigin Orientation { get; init; } = SKEncodedOrigin.TopLeft;
    public Option<SKMatrix> Transform { get; init => field = value.Filter(static matrix => !matrix.IsIdentity); }

    public bool Transposed => Origin.SkewX is not 0f;
    public bool IsIdentity => Window == Unit && Orientation is SKEncodedOrigin.TopLeft && Transform.IsNone;
    public bool IsValid => ImageRules.FinitePositive(Window.Size) && Enum.IsDefined(Orientation)
        && Transform.ForAll(static matrix => InputCoordinates.IsFinite(matrix) && matrix.IsInvertible);

    public Option<SKMatrix> Matrix
        => Some(Transform.Fold(Origin with { TransX = 0f, TransY = 0f }, static (orientation, extra) => orientation.PostConcat(extra)))
            .Filter(static matrix => !matrix.IsIdentity);

    private SKMatrix Origin => ImageSource.Encoded.Oriented(Orientation, new SKSizeI(1, 1)).Matrix;

    // --- [COORDINATES]

    internal static SKRect Bounds(UnitRect bounds)
        => new SKRect(bounds.Low.X, bounds.Low.Y, bounds.High.X, bounds.High.Y).Standardized;

    public static ImageRegistration FromUnit(UnitRect bounds, SKEncodedOrigin orientation = SKEncodedOrigin.TopLeft)
        => new() { Window = Bounds(bounds), Orientation = orientation };

    public static Option<ImageRegistration> FromPixels(SKRect bounds, SKSize sourceSize, SKEncodedOrigin orientation = SKEncodedOrigin.TopLeft)
        => ImageRules.FinitePositive(sourceSize)
            ? Some(new ImageRegistration {
                Window = ImageFit.Mapping(SKRect.Create(sourceSize), Unit).MapRect(bounds.Standardized),
                Orientation = orientation,
            }).Filter(static registration => registration.IsValid)
            : None;

    public Option<Vector2> ToSource(Vector2 displayed, Option<SKSize> displayPoints = default)
        => Projection(displayPoints.IfNone(Unit.Size)).Bind(static projection => projection.Inverse).Bind(matrix => Mapped(matrix, displayed));

    public Option<Vector2> FromSource(Vector2 source, Option<SKSize> displayPoints = default)
        => Projection(displayPoints.IfNone(Unit.Size)).Bind(matrix => Mapped(matrix, source));

    public Option<ImageRegistration> Subregion(SKRect displayed)
        => from projection in Transform.ForAll(static turn => turn is { SkewX: 0f, SkewY: 0f, TransX: 0f, TransY: 0f, Persp0: 0f, Persp1: 0f })
                ? Projection(Unit.Size) : None
           from orientation in s_axes.Find(Axes(projection))
           from inverse in projection.Inverse
           let bounds = displayed.Standardized
           where ImageRules.FinitePositive(bounds.Size)
           let window = inverse.MapRect(bounds)
           where ImageRules.FinitePositive(window.Size)
           select new ImageRegistration { Window = window, Orientation = orientation };

    public Option<ImageRegistration> Slice(PhysicalAxis along, float start, float end)
        => end > start ? Subregion(along.Spanned(Unit, start, end - start)) : None;

    public Option<SKMatrix> Projection(SKSize displayPoints)
        => IsValid && ImageRules.FinitePositive(displayPoints)
            ? Some(Transform.Fold(ImageFit.Mapping(Window, Unit).PostConcat(Origin), (mapped, extra) => {
                SKMatrix centered = SKMatrix.CreateScaleTranslation(displayPoints.Width, displayPoints.Height, -displayPoints.Width / 2f, -displayPoints.Height / 2f);
                return mapped.PostConcat(centered).PostConcat(extra).PostConcat(centered.Invert());
            })).Filter(InputCoordinates.IsFinite)
            : None;

    internal ImageRegistration Cropped(SKRect crop, SKSizeI sourcePixels)
        => !ImageRules.FinitePositive(crop.Size) || crop == SKRect.Create(sourcePixels) ? this
            : this with { Window = ImageFit.Mapping(Unit, ImageFit.Mapping(SKRect.Create(sourcePixels), Unit).MapRect(crop)).MapRect(Window) };

    private static Option<Vector2> Mapped(SKMatrix matrix, Vector2 point)
        => Some(InputCoordinates.Projected(Vector4.Transform(point, (SKMatrix44)matrix))).Filter(InputCoordinates.IsFinite).Map<Vector2>(static at => at);

    private static (int XX, int XY, int YX, int YY) Axes(SKMatrix matrix) {
        int sign = float.Sign(matrix.Persp2);
        return (sign * float.Sign(matrix.ScaleX), sign * float.Sign(matrix.SkewX), sign * float.Sign(matrix.SkewY), sign * float.Sign(matrix.ScaleY));
    }

    // --- [FRAMING]

    public Option<SKRect> SourceCrop(SKSizeI sourcePixels, Option<ImageRules> rules = default)
        => Framing(sourcePixels, rules.IfNone(ImageRules.Default)).Map(static framing => framing.Window);

    public Option<Vector2> DisplayExtent(SKSizeI sourcePixels, Option<ImageRules> rules = default)
        => SourceCrop(sourcePixels, rules).Map(crop => Oriented(crop.Size)).Map(static size => new Vector2(size.Width, size.Height));

    public SKSize NaturalSize(SKSizeI sourcePixels, Option<ImageRules> rules = default)
        => SourceCrop(sourcePixels, rules).Map(crop => Points(Oriented(crop.Size), rules.IfNone(ImageRules.Default).Density)).IfNone(SKSize.Empty);

    public SKRect Fitted(SKRect bounds, SKSizeI sourcePixels, Option<ImageRules> rules = default) {
        ImageRules effective = rules.IfNone(ImageRules.Default);
        SKSize natural = NaturalSize(sourcePixels, effective);
        return !natural.IsEmpty && ImageRules.FinitePositive(bounds.Size) && effective.Fit.Fitted(bounds, natural) is var fit
            && ImageRules.FinitePositive(fit.Size) ? fit : SKRect.Empty;
    }

    public SKSizeI ResolvePixels(SKSize targetPoints, float scale, ImageRules rules, Option<SKSizeI> sourcePixels = default) {
        SKSize target = Oriented(rules.Footprint.IfNone(targetPoints));
        SKSize magnification = Transform.Bind(turn => Magnified(turn, Oriented(target))).Map(Oriented).IfNone(Unit.Size);
        ImageRules placed = rules with { Footprint = None };
        return (sourcePixels.Filter(FootprintPolicy.Positive) || rules.FootprintPolicy.IntrinsicLimit.Filter(FootprintPolicy.Positive)).Match(
            Some: pixels => (from framing in Framing(pixels, rules)
                             from registered in Registered(placed, framing)
                             select magnification == Unit.Size ? registered.ResolvePixels(target, scale, pixels)
                                 : (registered with { Fit = ImageFit.Stretch }).ResolvePixels(Demand(registered.Fitted(SKRect.Create(target), pixels).Size, Unit.Size), scale, pixels))
                .IfNone(SKSizeI.Empty),
            None: () => IsValid && ImageRules.FinitePositive(SKRect.Intersect(Window, Unit).Size)
                ? placed.ResolvePixels(Demand(target, Window.Size), scale) : SKSizeI.Empty);

        SKSize Demand(SKSize size, SKSize window)
            => new((float)double.Min((double)size.Width * magnification.Width / window.Width, float.MaxValue),
                (float)double.Min((double)size.Height * magnification.Height / window.Height, float.MaxValue));
    }

    private static Option<SKSize> Magnified(SKMatrix turn, SKSize shown) {
        Vector2 near = new(float.CopySign(shown.Width / 2f, -turn.Persp0 * turn.Persp2), float.CopySign(shown.Height / 2f, -turn.Persp1 * turn.Persp2));
        Matrix4x4 matrix = (SKMatrix44)turn;
        Vector4 at = Vector4.Transform(near, matrix);
        float Scale(Vector2 axis) => InputCoordinates.ProjectedVector(matrix, at, axis, keepLength: false).Length();
        return at.W * turn.Persp2 > 0f ? Some(new SKSize(Scale(Vector2.UnitX), Scale(Vector2.UnitY))).Filter(ImageRules.FinitePositive) : None;
    }

    private Option<(SKRect Source, SKRect Window)> Framing(SKSizeI pixels, ImageRules rules) {
        SKRect source = rules.SourceCrop(pixels);
        return IsValid && !source.IsEmpty
            ? Some(Window == Unit ? source : ImageFit.Mapping(Unit, source).MapRect(Window))
                .Filter(held => ImageRules.FinitePositive(held.Size)).Map(held => (source, held))
            : None;
    }

    private static Option<ImageRules> Registered(ImageRules rules, (SKRect Source, SKRect Window) framing) {
        SKRect visible = SKRect.Intersect(framing.Source, framing.Window);
        SKSize natural = Points(framing.Window.Size, rules.Density);
        return !ImageRules.FinitePositive(visible.Size) || natural.IsEmpty ? None
            : Some(rules with {
                Source = visible,
                Fit = visible == framing.Window ? rules.Fit : new ImageFit((bounds, _) => {
                    SKRect fitted = rules.Fit.Fitted(bounds, natural);
                    return ImageRules.FinitePositive(fitted.Size) ? ImageFit.Mapping(framing.Window, fitted).MapRect(visible) : SKRect.Empty;
                }),
            });
    }

    private SKSize Oriented(SKSize size) => Transposed ? new SKSize(size.Height, size.Width) : size;

    private static SKSize Points(SKSize pixels, Factor density) {
        SKSize natural = new(pixels.Width / (float)density, pixels.Height / (float)density);
        return ImageRules.FinitePositive(natural) ? natural : SKSize.Empty;
    }

    // --- [PLACEMENT]

    public View Place(View content, Option<SKSize> sourceSize = default)
        => !IsValid ? View.Empty : IsIdentity ? content
            : Turned(Window == Unit ? content : ImageView.Projected(content, Window).IfNone(View.Empty).Grown(),
                sourceSize.Map(size => new SKSize(size.Width * Window.Width, size.Height * Window.Height)).Filter(ImageRules.FinitePositive));

    public View Place(ItemPicture picture, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures, ImageRules rules, Option<ElementStyle> backing = default) {
        return picture switch {
            ItemPicture.Loaded { Content: var content } => content.Current.Map(source => backing.IfNone(ElementStyle.None).Behind(Place(source, rules)))
                .Map(view => content is Content<ImageSource>.Pending ? view.WithState(StyleState.Busy) : view)
                .IfNone(() => backing.IfNone(ImageBacking.Well).Stated(content)),
            ItemPicture.Drawn drawn => Drawn(drawn),
            ItemPicture.Live live => new LivePicture(live) { Shown = pictures(live), Rules = rules, Registration = this, Backing = backing.IfNone(ImageBacking.Well) },
        };

        View Drawn(ItemPicture.Drawn drawn) {
            ImageRules inherited = rules with {
                Footprint = drawn.Footprint.Filter(ImageRules.FinitePositive) || rules.Footprint.Filter(ImageRules.FinitePositive),
                FootprintPolicy = drawn.FootprintPolicy.Inherit(rules.FootprintPolicy),
            };
            return backing.IfNone(ElementStyle.None).Behind(Place(LivePicture.Propagate(drawn.View, inherited, pictures), inherited.Footprint));
        }
    }

    internal View Place(ImageSource source, ImageRules rules, Option<Entrance> entrance = default)
        => (from framing in Framing(source.Info.Size, rules)
            from registered in Registered(rules with { Footprint = rules.Footprint.Map(Oriented) }, framing)
            let image = new View.Image(source) { Rules = registered with { Source = registered.Source.Filter(crop => crop != source.Info.Rect) } }
            let placed = Turned(Transposed || Transform.IsSome ? image with { Entrance = Cut } : image, framing.Window.Size)
            select entrance.Map(entered => placed with { Entrance = entered }).IfNone(placed)).IfNone(View.Empty);

    private View Turned(View content, Option<SKSize> rawSize) {
        View turned = Matrix.Map(turn => content.Styled(ElementStyle.None with { Transform = turn })).IfNone(content);
        return (from raw in rawSize.Filter(_ => Transposed)
                let shown = Oriented(raw)
                let span = new Vector2(raw.Width, raw.Height)
                from plane in PlotPlane.Cartesian.FromBounds(SKRect.Create(shown), PhysicalAxis.Vertical).ToOption()
                select (View)new View.Plotted(plane with { FrameAspect = plane.Proportion },
                    new Pinned((new Vector2(shown.Width, shown.Height) - span) / 2f, turned) { Span = span }) { Style = Clipped })
            .IfNone(() => Transform.IsNone && !Transposed ? turned : new View.Layers(turned.Grown()) { Style = Clipped });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageBacking {
    private static readonly StyleRole s_surface = new();
    private static readonly ColorValue s_light = new ColorValue.Ground();
    private static readonly Seq<Paint> s_checker = [Paint.Effect.Validated(
        """
        uniform float cell;
        layout(color) uniform half4 light;
        layout(color) uniform half4 dark;
        half4 main(float2 p) {
            float2 q = floor(p / (cell > 0.0 ? cell : 1.0));
            half4 c = mod(q.x + q.y, 2.0) < 1.0 ? light : dark;
            return half4(c.rgb * c.a, c.a);
        }
        """,
        colors: [("light", new ColorValue.Current(ContextColor.Text)), ("dark", new ColorValue.Data())],
        lengths: [("cell", LengthProperty.Spacing)]).ThrowIfFail()];

    public static ElementStyle Well { get; } = new(StyleRole.Well);

    public static ElementStyle Filled(params Seq<Paint> fills) => ElementStyle.Styled(s_surface, ImageRegistration.Viewport with { Clips = None, Fills = fills });

    public static ElementStyle Checkerboard(Option<StyleLength> cell = default, Option<ColorValue> light = default, Option<ColorValue> dark = default)
        => ElementStyle.Styled(s_surface, ImageRegistration.Viewport with {
            Clips = None,
            Fills = s_checker,
            Text = light.IfNone(s_light),
            Lengths = ImageRegistration.Viewport.Lengths.Add(LengthProperty.Spacing, cell.IfNone(static () => new StyleLength(8f))),
        }) with {
            Series = new DataSeries(0u) {
                Color = dark.IfNone(() => new ColorValue.Mixed(light.IfNone(s_light), new ColorValue.Ink(Ink.Strong), Fraction.Create(0.14f))),
            },
        };

    extension(ElementStyle backing) {
        internal View Behind(View content) => backing == ElementStyle.None ? content : new View.Layers(backing.Drawn(), content.Grown());

        internal View Drawn(HashSet<StyleState> states = default, params Seq<View> content)
            => new View.Layers(content) { Style = backing with { States = backing.States + states } }.Grown();

        internal View Stated<T>(Content<T> content) where T : notnull {
            Option<string> message = content is Content<T>.Failed failed ? Some(failed.Error.Message) : content.Message;
            return backing.Drawn(content.States, message.Map<View>(static text => new View.Fitted(
                new View.Flex(PhysicalAxis.Vertical, new View.Text(text) { Role = TypeRole.Note, MaxLines = 3 }) { Align = UnitPoint.Center }.Grown(),
                View.Empty) { Along = PhysicalAxis.Vertical }).ToSeq()) with {
                Behavior = Behavior.None with { Help = message.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note }) },
                Spoken = Accessible.Derived with { Role = content is Content<T>.Pending ? AccessRole.ProgressBar : AccessRole.Status, Help = message },
            };
        }
    }
}
