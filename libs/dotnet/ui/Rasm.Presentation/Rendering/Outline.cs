using System.Numerics;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using SkiaSharp;

namespace Rasm.Presentation.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OutlineKey(Shape Shape, Corners Corners, CornerCurve Curve, SKRect Frame, float Offset, float Inset, float Turn, SKFontStyleWeight Weight) {
    internal static OutlineKey Of(Shape shape, LayoutNode layout, SKRect frame, float offset)
        => new(shape, layout.Corners, layout.Style.Curve, frame, offset, layout.Style[StyleLength.Inset], layout.Style.Cascaded.Turn.IfNone(0f),
            shape.Weighted ? layout.Style.Type.Face.Combine(layout.Style.Face).Weight.IfNone(SKFontStyleWeight.Normal) : SKFontStyleWeight.Normal);

    internal static OutlineKey Glyph(Shape.Icon shape, LayoutNode layout, SKRect box) => Of(shape, layout, box, 0f) with { Inset = 0f, Turn = 0f };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Outline : IDisposable {

    // --- [CONSTRUCTION]

    internal static Fin<Outline> Of(Slot<OutlineKey, Outline> outlines, LayoutNode layout, SKRect frame, float offset) => Keyed(outlines, OutlineKey.Of(layout.Style.Shape, layout, frame, offset));

    internal static Traced Of(Action<SKPathBuilder> trace) => new(Built(trace));

    internal static Fin<Outline> Keyed(Slot<OutlineKey, Outline> outlines, OutlineKey key) => outlines.GetOrAdd(key, () => Built(key));

    internal static bool Covers(Slot<OutlineKey, Outline> outlines, LayoutNode layout, SKRect frame, float reach, SKPoint at) {
        OutlineKey key = OutlineKey.Of(layout.Style.Shape, layout, frame, reach);
        return outlines.Use(key, () => Built(key), outline => outline.Contains(at)).IfFail(alternative: false);
    }

    private static Fin<Outline> Built(OutlineKey key)
        => key switch {
            { Shape: Shape.Rounded or Shape.Capsule, Turn: 0f } when key.Curve == CornerCurve.Circular => new Rounded(key),
            { Turn: 0f } => Lowered(key).Map(static path => (Outline)new Traced(path)),
            _ => Lowered(key).Map(path => (Outline)new Traced(path.Using(owned => Built(builder =>
                builder.AddPath(owned, SKMatrix.CreateRotationDegrees(key.Turn, key.Frame.MidX, key.Frame.MidY)))))),
        };

    // --- [DRAWING]

    internal abstract long ApproximateBytes { get; }

    internal abstract void Draw(SKCanvas canvas, SKPaint paint);

    internal abstract void Clip(SKCanvas canvas, SKClipOperation operation);

    internal abstract void Inset(SKCanvas canvas, SKRect reach, SKPaint paint);

    internal abstract bool Contains(SKPoint at);

    public abstract void Dispose();

    // --- [CASES]

    private Outline() { }

    private sealed class Rounded(OutlineKey key) : Outline {
        private readonly SKRoundRect _shape = Radii(key.Corners, key.Frame, key.Offset);

        internal override long ApproximateBytes => 192L;

        internal override void Draw(SKCanvas canvas, SKPaint paint) => canvas.DrawRoundRect(_shape, paint);

        internal override void Clip(SKCanvas canvas, SKClipOperation operation) => canvas.ClipRoundRect(_shape, operation, antialias: true);

        internal override void Inset(SKCanvas canvas, SKRect reach, SKPaint paint) {
            using SKRoundRect far = new(reach);
            canvas.DrawRoundRectDifference(far, _shape, paint);
        }

        internal override bool Contains(SKPoint at) => _shape.Contains(new SKRect(at.X, at.Y, float.BitIncrement(at.X), float.BitIncrement(at.Y)));

        public override void Dispose() => _shape.Dispose();
    }

    internal sealed class Traced : Outline {
        private readonly Lazy<SKPath> _inverted;

        internal Traced(SKPath path) {
            Path = path;
            _inverted = new(() => Built(builder => {
                builder.FillType = SKPathFillType.InverseWinding;
                builder.AddPath(path);
            }));
        }

        internal SKPath Path { get; }

        internal override long ApproximateBytes => Path.PointCount * 8L + Path.VerbCount + 192L;

        internal override void Draw(SKCanvas canvas, SKPaint paint) => canvas.DrawPath(Path, paint);

        internal override void Clip(SKCanvas canvas, SKClipOperation operation) => canvas.ClipPath(Path, operation, antialias: true);

        internal override void Inset(SKCanvas canvas, SKRect reach, SKPaint paint) => canvas.DrawPath(_inverted.Value, paint);

        internal override bool Contains(SKPoint at) => Path.Contains(at.X, at.Y);

        public override void Dispose() => (_inverted.IsValueCreated ? Seq<IDisposable>(_inverted.Value, Path) : Seq<IDisposable>(Path)).Iter(static held => held.Dispose());
    }

    // --- [LOWERING]

    private static Fin<SKPath> Lowered(OutlineKey key)
        => key.Shape switch {
            Shape.Rounded or Shape.Capsule => Curved(key),
            Shape.Outlined outlined => Offset(Built(path => path.AddPath(outlined.Path, ImageFit.Mapping(outlined.Path.Bounds, key.Frame))), key.Offset),
            Shape.Icon icon => Iconed(key, icon, ImageFit.Mapping(icon.Set.Box, ImageFit.Contain.Fitted(SKRect.Inflate(key.Frame, -key.Inset, -key.Inset), icon.Set.Box.Size))),
            Shape.Placed placed => Lowered(key with {
                Shape = placed.Inner,
                Frame = SKRect.Create(key.Frame.Left + placed.Unit.Left * key.Frame.Width, key.Frame.Top + placed.Unit.Top * key.Frame.Height, placed.Unit.Width * key.Frame.Width,
                    placed.Unit.Height * key.Frame.Height),
            }),
            Shape.Combined combined => Combined(key, combined),
        };

    private static SKPath Curved(OutlineKey key) {
        using SKRoundRect radii = Radii(key.Corners, key.Frame, key.Offset);
        return key.Curve.Traced(radii);
    }

    private static Fin<SKPath> Iconed(OutlineKey key, Shape.Icon icon, SKMatrix placed)
        => Offset(Built(path => path.AddPath(icon.Outline.Path, in placed)),
            key.Offset + icon.Set.Stem * placed.ScaleX * ((float)key.Weight / (float)SKFontStyleWeight.Normal - 1f) / 2f);

    private static Fin<SKPath> Combined(OutlineKey key, Shape.Combined combined) {
        Fin<SKPath> first = Lowered(key with { Shape = combined.First, Offset = 0f });
        Fin<SKPath> second = Lowered(key with { Shape = combined.Second, Offset = 0f });
        using SKPath? one = first.ToOption().ValueUnsafe();
        using SKPath? other = second.ToOption().ValueUnsafe();
        return (first, second).Apply((left, right) => Joined(left, right, combined.Op)).As().Bind(identity).Bind(joined => Offset(joined, key.Offset));
    }

    private static Fin<SKPath> Offset(SKPath path, float by)
        => by switch {
            0f => path,
            _ => path.Using(owned => Rimmed(owned, by)),
        };

    private static Fin<SKPath> Rimmed(SKPath owned, float by) {
        using SKPaint rim = new() {
            Style = by > 0f ? SKPaintStyle.StrokeAndFill : SKPaintStyle.Stroke,
            StrokeWidth = 2f * MathF.Abs(by),
            StrokeJoin = SKStrokeJoin.Round,
        };
        return Optional(rim.GetFillPath(owned)).ToFin(Fault.Of(PresentationReason.Refused, (owned.Bounds, by)))
            .Bind(stroked => by > 0f ? stroked : stroked.Using(edge => Joined(owned, edge, SKPathOp.Difference)));
    }

    private static Fin<SKPath> Joined(SKPath first, SKPath second, SKPathOp op) => Optional(first.Op(second, op)).ToFin(Fault.Of(PresentationReason.Refused, (op, first.Bounds, second.Bounds)));

    internal static SKPath Built(Action<SKPathBuilder> trace) {
        using SKPathBuilder builder = new();
        trace(builder);
        return builder.Detach();
    }

    private static SKRoundRect Radii(Corners corners, SKRect frame, float offset) {
        SKRoundRect radii = corners.Rounded(frame);
        radii.Inflate(offset, offset);
        return radii;
    }

    // --- [CONTINUOUS]

    private const float Reach = 1.52866483f;

    private static readonly Seq<Vector2> s_directions = [-Vector2.UnitY, Vector2.UnitX, Vector2.UnitY, -Vector2.UnitX];

    private static readonly Seq<(Vector2 First, Vector2 Second, Vector2 End)> s_corner = [
        (new(1.08849323f, 0f), new(0.86840689f, 0f), new(0.66993427f, 0.06549600f)),
        (new(0.66993427f, 0.06549600f), new(0.63149399f, 0.07491100f), new(0.63149399f, 0.07491100f)),
        (new(0.37282392f, 0.16905899f), new(0.16905899f, 0.37282392f), new(0.07491100f, 0.63149399f)),
        (new(0.07491100f, 0.63149399f), new(0.06549600f, 0.66993427f), new(0.06549600f, 0.66993427f)),
        (new(0f, 0.86840689f), new(0f, 1.08849323f), new(0f, Reach)),
    ];

    internal static SKPath Continuous(SKRoundRect shape) {
        (SKRect frame, Seq<float> radii) = (shape.Rect, toSeq(shape.Radii).Map(static radius => radius.X).Strict());
        Seq<(float Extent, Action<SKPathBuilder> Turn)> corners = radii.Map((radius, corner) => Cornered(frame, corner, radius,
            float.Min(Share(radii, corner, (corner + 1) % 4, Side(frame, corner)), Share(radii, corner, (corner + 3) % 4, Side(frame, (corner + 3) % 4))))).Strict();
        return Built(path => {
            path.MoveTo(At(frame, 0, new Vector2(corners[0].Extent, 0f)));
            corners.AsIterable().Iter((held, corner) => {
                held.Turn(path);
                corners.At(corner + 1).Iter(next => path.LineTo(At(frame, corner + 1, new Vector2(next.Extent, 0f))));
            });
            path.Close();
        });
    }

    private static (float Extent, Action<SKPathBuilder> Turn) Cornered(SKRect frame, int corner, float radius, float budget)
        => (radius, radius * Reach <= budget) switch {
            ( <= 0f, _) => (0f, static _ => { }),
            (_, true) => (radius * Reach, path => s_corner.Iter(row =>
                path.CubicTo(At(frame, corner, row.First * radius), At(frame, corner, row.Second * radius), At(frame, corner, row.End * radius)))),
            (_, false) => (radius, path => path.ArcTo(new SKPoint(radius, radius), 0f, SKPathArcSize.Small, SKPathDirection.Clockwise, At(frame, corner, new Vector2(0f, radius)))),
        };

    private static SKPoint At(SKRect frame, int corner, Vector2 offset)
        => corner switch {
            0 => new SKPoint(frame.Left, frame.Top),
            1 => new SKPoint(frame.Right, frame.Top),
            2 => new SKPoint(frame.Right, frame.Bottom),
            _ => new SKPoint(frame.Left, frame.Bottom),
        } + (SKPoint)(s_directions[(corner + 1) % 4] * offset.Y - s_directions[corner] * offset.X);

    private static float Side(SKRect frame, int corner) => int.IsEvenInteger(corner) ? frame.Width : frame.Height;

    private static float Share(Seq<float> radii, int corner, int adjacent, float side) => radii[corner] + radii[adjacent] is > 0f and var total ? side * radii[corner] / total : 0f;
}
