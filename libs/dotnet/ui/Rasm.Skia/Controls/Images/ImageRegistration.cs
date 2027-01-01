using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ImageRegistration {
    private static readonly FrozenDictionary<SKEncodedOrigin, SKMatrix> s_origins = Enum.GetValues<SKEncodedOrigin>().Distinct()
        .ToFrozenDictionary(static origin => origin, static origin => ImageSource.Encoded.Oriented(origin, new SKSizeI(1, 1)).Matrix);
    private static readonly HashMap<(int XX, int XY, int YX, int YY), SKEncodedOrigin> s_axes = toHashMap(s_origins.Select(static pair => (Axes(pair.Value), pair.Key)));

    internal static Entrance Cut { get; } = new Entrance.Cut();

    internal static ViewStyle Viewport { get; } = ViewStyle.Unpainted with {
        Clips = true,
        Lengths = [(LengthProperty.Radius, new StyleLength(0f))],
    };

    internal static ElementStyle Clipped { get; } = ElementStyle.Styled(new StyleRole(), Viewport);
    internal static ViewStyle IsolatedGroup { get; } = Viewport with { Blend = SKBlender.CreateBlendMode(SKBlendMode.SrcOver) };
    internal static ElementStyle Isolated { get; } = ElementStyle.Styled(new StyleRole(), IsolatedGroup);

    public static ImageRegistration Whole { get; } = new();

    public SKRect Window { get; init => field = value.Standardized; } = ImageFit.Unit;
    public SKEncodedOrigin Orientation { get; init; } = SKEncodedOrigin.TopLeft;
    public Option<SKMatrix> Transform { get; init => field = value.Filter(static matrix => !matrix.IsIdentity); }

    public bool Transposed => Origin.SkewX is not 0f;
    public bool IsIdentity => Window == ImageFit.Unit && Orientation is SKEncodedOrigin.TopLeft && Transform.IsNone;

    public bool IsValid => ImageRules.FinitePositive(Window.Size) && s_origins.ContainsKey(Orientation)
        && Transform.ForAll(static matrix => matrix.Finite && matrix.IsInvertible);

    public Option<SKMatrix> Matrix
        => Some(Transform.Fold(Origin with { TransX = 0f, TransY = 0f }, static (orientation, extra) => orientation.PostConcat(extra)))
            .Filter(static matrix => !matrix.IsIdentity);

    private SKMatrix Origin => s_origins.TryGetValue(Orientation, out SKMatrix matrix) ? matrix : SKMatrix.Identity;

    // --- [COORDINATES]

    public static ImageRegistration FromUnit(UnitRect bounds) => new() { Window = Bounds(bounds) };

    public static Option<ImageRegistration> FromPixels(SKRect bounds, SKSize sourceSize)
        => ImageRules.FinitePositive(sourceSize)
            ? Some(new ImageRegistration { Window = ImageFit.Mapping(SKRect.Create(sourceSize), ImageFit.Unit).MapRect(bounds.Standardized) })
                .Filter(static registration => registration.IsValid)
            : None;

    public Option<Vector2> ToSource(Vector2 displayed, Option<SKSize> displayPoints = default)
        => Projection(displayPoints.IfNone(ImageFit.Unit.Size)).Bind(static projection => projection.Inverse).Bind(matrix => Mapped(matrix, displayed));

    public Option<Vector2> FromSource(Vector2 source, Option<SKSize> displayPoints = default)
        => Projection(displayPoints.IfNone(ImageFit.Unit.Size)).Bind(matrix => Mapped(matrix, source));

    public Option<ImageRegistration> Subregion(SKRect displayed)
        => from projection in Transform.ForAll(static turn => turn is { SkewX: 0f, SkewY: 0f, TransX: 0f, TransY: 0f, Persp0: 0f, Persp1: 0f })
                ? Projection(ImageFit.Unit.Size) : None
           from orientation in s_axes.Find(Axes(projection))
           from inverse in projection.Inverse
           let bounds = displayed.Standardized
           where ImageRules.FinitePositive(bounds.Size)
           let window = inverse.MapRect(bounds)
           where ImageRules.FinitePositive(window.Size)
           select new ImageRegistration { Window = window, Orientation = orientation };

    public Option<SKMatrix> Projection(SKSize displayPoints)
        => IsValid && ImageRules.FinitePositive(displayPoints)
            ? Some(Transform.Fold(ImageFit.Mapping(Window, ImageFit.Unit).PostConcat(Origin), (mapped, extra) => {
                SKMatrix centered = SKMatrix.CreateScaleTranslation(displayPoints.Width, displayPoints.Height, -displayPoints.Width / 2f, -displayPoints.Height / 2f);
                return mapped.PostConcat(centered).PostConcat(extra).PostConcat(centered.Invert());
            })).Filter(static matrix => matrix.Finite)
            : None;

    internal static SKRect Bounds(UnitRect bounds)
        => new SKRect(bounds.Low.X, bounds.Low.Y, bounds.High.X, bounds.High.Y).Standardized;

    internal ImageRegistration Cropped(SKRect crop, SKSizeI sourcePixels)
        => !ImageRules.FinitePositive(crop.Size) || crop == SKRect.Create(sourcePixels) ? this
            : this with { Window = ImageFit.Mapping(ImageFit.Unit, ImageFit.Mapping(SKRect.Create(sourcePixels), ImageFit.Unit).MapRect(crop)).MapRect(Window) };

    private static Option<Vector2> Mapped(SKMatrix matrix, Vector2 point)
        => Some<Vector2>(InputCoordinates.Projected(Vector4.Transform(point, (SKMatrix44)matrix))).Filter(Figure.Placeable);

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
        => SourceCrop(sourcePixels, rules).Map(crop => rules.IfNone(ImageRules.Default).Points(Oriented(crop.Size))).IfNone(SKSize.Empty);

    public SKRect Fitted(SKRect bounds, SKSizeI sourcePixels, Option<ImageRules> rules = default)
        => rules.IfNone(ImageRules.Default).Placed(bounds, NaturalSize(sourcePixels, rules));

    public SKSizeI ResolvePixels(SKSize targetPoints, float scale, ImageRules rules, Option<SKSizeI> sourcePixels = default) {
        SKSize shown = rules.Footprint.IfNone(targetPoints);
        return IsValid ? rules.ResolvePixels(Oriented(shown), scale, sourcePixels,
            Transform.Bind(turn => Magnified(turn, shown)).Map(Oriented).IfNone(ImageFit.Unit.Size), Window) : SKSizeI.Empty;
    }

    private static Option<SKSize> Magnified(SKMatrix turn, SKSize shown) {
        Vector2 near = new(float.CopySign(shown.Width / 2f, -turn.Persp0 * turn.Persp2), float.CopySign(shown.Height / 2f, -turn.Persp1 * turn.Persp2));
        Matrix4x4 matrix = (SKMatrix44)turn;
        Vector4 at = Vector4.Transform(near, matrix);
        float Scale(Vector2 axis) => InputCoordinates.ProjectedVector(matrix, at, axis, keepLength: false).Length();
        return at.W * turn.Persp2 > 0f ? Some(new SKSize(Scale(Vector2.UnitX), Scale(Vector2.UnitY))).Filter(ImageRules.FinitePositive) : None;
    }

    private Option<(SKRect Window, SKRect Visible)> Framing(SKSizeI pixels, ImageRules rules)
        => IsValid ? Some(rules.Framed(pixels, Window)).Filter(static framing => ImageRules.FinitePositive(framing.Window.Size)) : None;

    private SKSize Oriented(SKSize size) => Transposed ? new SKSize(size.Height, size.Width) : size;

    // --- [PLACEMENT]

    public View Place(View content, Option<SKSize> sourceSize = default)
        => !IsValid ? View.Empty : IsIdentity ? content
            : Turned(Window == ImageFit.Unit ? content : ImageView.Projected(content, Window).IfNone(View.Empty).Grown(),
                sourceSize.Map(size => new SKSize(size.Width * Window.Width, size.Height * Window.Height)).Filter(ImageRules.FinitePositive));

    internal View Place(ItemPicture picture, ImageRules rules, Option<ElementStyle> backing = default) {
        return picture switch {
            ItemPicture.Loaded { Content: var content } => content.Current.Map(source => backing.IfNone(ElementStyle.None).Behind(Place(source, rules)))
                .Map(view => content is Content<ImageSource>.Pending ? view.WithState(StyleState.Busy) : view)
                .IfNone(() => backing.IfNone(StyleRole.Well).Stated(content)),
            ItemPicture.Drawn drawn => Drawn(drawn),
            ItemPicture.Live live => new LivePicture(live) { Rules = rules, Registration = this, Backing = backing.IfNone(StyleRole.Well) },
        };

        View Drawn(ItemPicture.Drawn drawn) {
            ImageRules inherited = (rules with { Footprint = drawn.Footprint, FootprintPolicy = drawn.FootprintPolicy }).Inherit(rules);
            return backing.IfNone(ElementStyle.None).Behind(Place(LivePicture.Propagate(drawn.View, inherited), inherited.Footprint));
        }
    }

    internal View Place(ImageSource source, ImageRules rules, Option<Entrance> entrance = default)
        => (from framing in Framing(source.Info.Size, rules)
            where ImageRules.FinitePositive(framing.Visible.Size) && !rules.Points(framing.Window.Size).IsEmpty
            let image = new View.Image(source) {
                Rules = rules with {
                    Footprint = rules.Footprint.Map(Oriented),
                    Source = Some(framing.Visible).Filter(crop => crop != source.Info.Rect),
                    Fit = framing.Visible == framing.Window ? rules.Fit : new ImageFit((bounds, _) => rules.Placed(bounds, framing)),
                }
            }
            let placed = Turned(Transposed || Transform.IsSome ? image with { Entrance = Cut } : image, framing.Window.Size)
            select entrance.Map(entered => placed with { Entrance = entered }).IfNone(placed)).IfNone(View.Empty);

    private View Turned(View content, Option<SKSize> rawSize) {
        View turned = Matrix.Map(turn => content.Styled(ElementStyle.None with { Transform = turn })).IfNone(content);
        return (from raw in rawSize.Filter(_ => Transposed)
                let shown = Oriented(raw)
                let span = new Vector2(raw.Width, raw.Height)
                from plane in PlotPlane.Cartesian.FromBounds(SKRect.Create(shown), PhysicalAxis.Vertical).ToOption()
                select (View)new View.Plotted(plane with { FrameAspect = plane.Proportion },
                    new Positioned((new Vector2(shown.Width, shown.Height) - span) / 2f, turned) { Span = span }) { Style = Clipped })
            .IfNone(() => Transform.IsNone && !Transposed ? turned : new View.Layers(turned.Grown()) { Style = Clipped });
    }
}
