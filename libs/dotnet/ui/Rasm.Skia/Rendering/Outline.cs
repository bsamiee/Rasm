using System.Numerics;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record OutlineKey(Shape Shape, Corners Corners, CornerCurve Curve, SKRect Frame, float Offset, float Inset, float Turn, bool Mirrored, int Weight) {
    internal static OutlineKey Of(Shape shape, LayoutNode layout, SKRect frame, float offset)
        => new(shape, layout.Corners, layout.Style.Curve, frame, offset, layout.Style[LengthProperty.Inset], layout.Style.Cascaded.Turn.IfNone(0f), layout.Mirrors && shape is Shape.Icon { Mirrors: true },
            shape.Weighted ? layout.Style.Type.TextStyle.Combine(layout.Style.TextStyle).Weight.IfNone((int)SKFontStyleWeight.Normal) : (int)SKFontStyleWeight.Normal);

    internal static OutlineKey Glyph(Shape.Icon shape, LayoutNode layout, SKRect box) => Of(shape, layout, box, 0f) with { Inset = 0f, Turn = 0f };
}

internal abstract class Outline : IDisposable {
    private sealed class Rounded(OutlineKey key) : Outline {
        private readonly SKRoundRect _shape = Radii(key.Corners, key.Frame, key.Offset);

        internal override void Draw(SKCanvas canvas, SKPaint paint) => canvas.DrawRoundRect(_shape, paint);

        internal override SKPath Dashed(StrokeLine line) => Built(path => path.AddRoundRect(_shape, SKPathDirection.Clockwise)).Using(line.Fitted);

        internal override void Clip(SKCanvas canvas, SKClipOperation operation) => canvas.ClipRoundRect(_shape, operation, antialias: true);

        internal override void Inset(SKCanvas canvas, SKRect reach, SKPaint paint) {
            using SKRoundRect far = new(reach);
            canvas.DrawRoundRectDifference(far, _shape, paint);
        }

        internal override bool Contains(SKPoint at)
            => Figure.Placeable(at)
                && _shape.Contains(new SKRect(at.X, at.Y, float.BitIncrement(at.X), float.BitIncrement(at.Y)));

        public override void Dispose() => _shape.Dispose();
    }

    internal sealed class Traced(SKPath path) : Outline {
        private readonly Lazy<SKPath> _inverted = new(() => Built(builder => {
            SKPathFillType fill = path.FillType;
            builder.FillType = fill switch {
                SKPathFillType.Winding => SKPathFillType.InverseWinding,
                SKPathFillType.EvenOdd => SKPathFillType.InverseEvenOdd,
                SKPathFillType.InverseWinding => SKPathFillType.Winding,
                SKPathFillType.InverseEvenOdd => SKPathFillType.EvenOdd,
                _ => fill,
            };
            builder.AddPath(path);
        }));

        internal SKPath Path => path;

        internal override void Draw(SKCanvas canvas, SKPaint paint) => canvas.DrawPath(Path, paint);

        internal override SKPath Dashed(StrokeLine line) => line.Fitted(Path);

        internal override void Clip(SKCanvas canvas, SKClipOperation operation) => canvas.ClipPath(Path, operation, antialias: true);

        internal override void Inset(SKCanvas canvas, SKRect reach, SKPaint paint) => canvas.DrawPath(_inverted.Value, paint);

        internal override bool Contains(SKPoint at) => Figure.Placeable(at) && Path.Contains(at.X, at.Y);

        public override void Dispose() => Disposables.DisposeAll(_inverted.IsValueCreated ? Seq(_inverted.Value.Dispose, Path.Dispose) : Seq(Path.Dispose));
    }

    private const float Reach = 1.52866483f;

    private static readonly Seq<Vector2> s_directions = [-Vector2.UnitY, Vector2.UnitX, Vector2.UnitY, -Vector2.UnitX];

    private static readonly Seq<(Vector2 First, Vector2 Second, Vector2 End)> s_corner = [
        (new(1.08849323f, 0f), new(0.86840689f, 0f), new(0.66993427f, 0.06549600f)),
        (new(0.66993427f, 0.06549600f), new(0.63149399f, 0.07491100f), new(0.63149399f, 0.07491100f)),
        (new(0.37282392f, 0.16905899f), new(0.16905899f, 0.37282392f), new(0.07491100f, 0.63149399f)),
        (new(0.07491100f, 0.63149399f), new(0.06549600f, 0.66993427f), new(0.06549600f, 0.66993427f)),
        (new(0f, 0.86840689f), new(0f, 1.08849323f), new(0f, Reach)),
    ];

    private Outline() { }

    // --- [CONSTRUCTION]

    internal static Traced Of(Action<SKPathBuilder> trace) => new(Built(trace));

    internal static Option<Outline> Keyed(PaintCache cache, ResourceLease resources, OutlineKey key) => cache.Outlines.GetOrAdd(resources, key, () => Built(key)).ToOption();

    internal static bool Covers(ResourceCache<OutlineKey, Outline> outlines, LayoutNode layout, SKRect frame, float reach, SKPoint at) {
        OutlineKey key = OutlineKey.Of(layout.Style.Shape, layout, frame, reach);
        return outlines.Use(key, () => Built(key), outline => outline.Contains(at)).IfFail(alternative: false);
    }

    private static Fin<Outline> Built(OutlineKey key)
        => key switch {
            { Shape: Shape.Rounded or Shape.Capsule, Turn: 0f } when key.Curve == CornerCurve.Circular => new Rounded(key),
            { Turn: 0f, Mirrored: false } => Lowered(key).Map(static path => (Outline)new Traced(path)),
            _ => Lowered(key).Map(path => (Outline)new Traced(path.Using(owned => Built(builder =>
                builder.AddPath(owned, SKMatrix.CreateRotationDegrees(key.Turn, key.Frame.MidX, key.Frame.MidY)
                    .PostConcat(SKMatrix.CreateScale(key.Mirrored ? -1f : 1f, 1f, key.Frame.MidX, key.Frame.MidY))))))),
        };

    // --- [DRAWING]

    internal abstract void Draw(SKCanvas canvas, SKPaint paint);

    internal abstract SKPath Dashed(StrokeLine line);

    internal abstract void Clip(SKCanvas canvas, SKClipOperation operation);

    internal abstract void Inset(SKCanvas canvas, SKRect reach, SKPaint paint);

    internal abstract bool Contains(SKPoint at);

    // --- [LOWERING]

    private static Fin<SKPath> Lowered(OutlineKey key)
        => key.Shape switch {
            Shape.Rounded or Shape.Capsule => Curved(key),
            Shape.Outlined outlined => Offset(Built(path => path.AddPath(outlined.Path, ImageFit.Mapping(outlined.Bounds, key.Frame))), key.Offset),
            Shape.Icon icon => Iconed(key, icon, ImageFit.Mapping(icon.Grid.Box, ImageFit.Contain.Fitted(SKRect.Inflate(key.Frame, -key.Inset, -key.Inset), icon.Grid.Box.Size))),
            Shape.Placed placed => Lowered(key with {
                Shape = placed.Inner,
                Frame = SKRect.Create(key.Frame.Left + placed.Unit.Left * key.Frame.Width, key.Frame.Top + placed.Unit.Top * key.Frame.Height, placed.Unit.Width * key.Frame.Width,
                    placed.Unit.Height * key.Frame.Height),
            }),
            Shape.Combined combined => Lowered(key with { Shape = combined.First, Offset = 0f }).Bind(first => first.Using(one =>
                Lowered(key with { Shape = combined.Second, Offset = 0f }).Bind(second => second.Using(other =>
                    Joined(one, other, combined.Op))))).Bind(joined => Offset(joined, key.Offset)),
        };

    private static SKPath Curved(OutlineKey key) {
        using SKRoundRect radii = Radii(key.Corners, key.Frame, key.Offset);
        return key.Curve.Traced(radii);
    }

    private static Fin<SKPath> Iconed(OutlineKey key, Shape.Icon icon, SKMatrix placed)
        => Offset(Built(path => path.AddPath(icon.Outline.Path, in placed)),
            key.Offset + icon.Grid.Stem * placed.ScaleX * (key.Weight / (float)SKFontStyleWeight.Normal - 1f) / 2f);

    private static Fin<SKPath> Offset(SKPath path, float by)
        => float.IsFinite(by) && by is not 0f
            ? path.Using(owned => Rimmed(owned, by))
            : path;

    private static Fin<SKPath> Rimmed(SKPath owned, float by) {
        using SKPaint rim = new() {
            Style = by > 0f ? SKPaintStyle.StrokeAndFill : SKPaintStyle.Stroke,
            StrokeWidth = 2f * MathF.Abs(by),
            StrokeJoin = SKStrokeJoin.Round,
        };
        using SKPathBuilder dst = new();
        return (rim.GetFillPath(owned, dst) ? Optional(dst.Detach()) : None)
            .ToFin(Fault.Of(SkiaReason.Refused, (owned.Bounds, by)))
            .Bind(stroked => by > 0f ? stroked : stroked.Using(edge => Joined(owned, edge, SKPathOp.Difference)));
    }

    private static Fin<SKPath> Joined(SKPath first, SKPath second, SKPathOp op)
        => Optional(first.Op(second, op)).ToFin(Fault.Of(SkiaReason.Refused, (op, first.Bounds, second.Bounds)));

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

    internal static SKPath Continuous(SKRoundRect shape) {
        SKRect frame = shape.Rect;
        Seq<Vector2> radii = toSeq(shape.Radii).Map(static radius => new Vector2(radius.X, radius.Y)).Strict();
        Seq<(float Extent, Action<SKPathBuilder> Turn)> corners = radii.Map((radius, corner) => {
            bool even = int.IsEvenInteger(corner);
            float incoming = even ? radius.Y : radius.X;
            float outgoing = even ? radius.X : radius.Y;
            Vector2 prev = radii[(corner + 3) % 4];
            Vector2 next = radii[(corner + 1) % 4];
            float incomingBudget = Share(incoming, even ? prev.Y : prev.X, Side(frame, (corner + 3) % 4));
            float outgoingBudget = Share(outgoing, even ? next.X : next.Y, Side(frame, corner));
            return Cornered(frame, corner, radius, incoming, outgoing, incomingBudget, outgoingBudget);
        }).Strict();
        return Built(path => {
            path.MoveTo(At(frame, 0, new Vector2(corners[0].Extent, 0f)));
            corners.AsIterable().Iter((held, corner) => {
                held.Turn(path);
                corners.At(corner + 1).Iter(next => path.LineTo(At(frame, corner + 1, new Vector2(next.Extent, 0f))));
            });
            path.Close();
        });
    }

    private static (float Extent, Action<SKPathBuilder> Turn) Cornered(SKRect frame, int corner, Vector2 radius,
        float incoming, float outgoing, float incomingBudget, float outgoingBudget)
        => (incoming > 0f && outgoing > 0f, incoming * Reach <= incomingBudget && outgoing * Reach <= outgoingBudget) switch {
            (false, _) => (0f, static _ => { }),
            (true, true) => (incoming * Reach, path => {
                Vector2 scale = new(incoming, outgoing);
                s_corner.Iter(row => path.CubicTo(At(frame, corner, row.First * scale), At(frame, corner, row.Second * scale), At(frame, corner, row.End * scale)));
            }

            ),
            (true, false) => (incoming, path => path.ArcTo(new SKPoint(radius.X, radius.Y), 0f, SKPathArcSize.Small, SKPathDirection.Clockwise,
                At(frame, corner, new Vector2(0f, outgoing)))),
        };

    private static SKPoint At(SKRect frame, int corner, Vector2 offset)
        => corner switch {
            0 => new SKPoint(frame.Left, frame.Top),
            1 => new SKPoint(frame.Right, frame.Top),
            2 => new SKPoint(frame.Right, frame.Bottom),
            _ => new SKPoint(frame.Left, frame.Bottom),
        } + (SKPoint)(s_directions[(corner + 1) % 4] * offset.Y - s_directions[corner] * offset.X);

    private static float Side(SKRect frame, int corner) => int.IsEvenInteger(corner) ? frame.Width : frame.Height;

    private static float Share(float current, float adjacent, float side) => current + adjacent is > 0f and var total ? side * current / total : 0f;

    // --- [CLEANUP]

    public abstract void Dispose();
}
