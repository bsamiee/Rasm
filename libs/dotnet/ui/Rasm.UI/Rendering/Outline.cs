using System.Numerics;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Rendering;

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

    internal static Fin<Outline> Of(Slot<OutlineKey, Outline> outlines, LayoutNode layout, SKRect frame, float offset)
        => Keyed(outlines, OutlineKey.Of(layout.Style.Shape, layout, frame, offset));

    internal static Traced Of(Action<SKPathBuilder> trace) => new(Built(trace));

    internal static Fin<Outline> Keyed(Slot<OutlineKey, Outline> outlines, OutlineKey key)
        => outlines.GetOrAdd(key, () => key switch {
            { Shape: Shape.Rounded or Shape.Capsule, Turn: 0f } when key.Curve.Map(circular: true, continuous: false) => new Rounded(Radii(key.Corners, key.Frame, key.Offset)),
            { Turn: 0f } => Lowered(key).Map(static path => (Outline)new Traced(path)),
            _ => Lowered(key).Map(path => (Outline)new Traced(path.Using(owned => Built(builder => builder.AddPath(owned, SKMatrix.CreateRotationDegrees(key.Turn, key.Frame.MidX, key.Frame.MidY)))))),
        });

    // --- [DRAWING]

    internal abstract void Draw(SKCanvas canvas, SKPaint paint);

    internal abstract void Clip(SKCanvas canvas, SKClipOperation operation);

    internal abstract void Inset(SKCanvas canvas, SKRect reach, SKPaint paint);

    internal abstract bool Contains(SKPoint at);

    public abstract void Dispose();

    // --- [CASES]

    private Outline() { }

    private sealed class Rounded(SKRoundRect shape) : Outline {
        internal override void Draw(SKCanvas canvas, SKPaint paint) => canvas.DrawRoundRect(shape, paint);

        internal override void Clip(SKCanvas canvas, SKClipOperation operation) => canvas.ClipRoundRect(shape, operation, antialias: true);

        internal override void Inset(SKCanvas canvas, SKRect reach, SKPaint paint) {
            using SKRoundRect far = new(reach);
            canvas.DrawRoundRectDifference(far, shape, paint);
        }

        internal override bool Contains(SKPoint at) => shape.Contains(new SKRect(at.X, at.Y, float.BitIncrement(at.X), float.BitIncrement(at.Y)));

        public override void Dispose() => shape.Dispose();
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

        internal override void Draw(SKCanvas canvas, SKPaint paint) => canvas.DrawPath(Path, paint);

        internal override void Clip(SKCanvas canvas, SKClipOperation operation) => canvas.ClipPath(Path, operation, antialias: true);

        internal override void Inset(SKCanvas canvas, SKRect reach, SKPaint paint) => canvas.DrawPath(_inverted.Value, paint);

        internal override bool Contains(SKPoint at) => Path.Contains(at.X, at.Y);

        public override void Dispose() => (_inverted.IsValueCreated ? Seq<IDisposable>(_inverted.Value, Path) : Seq<IDisposable>(Path)).Iter(static held => held.Dispose());
    }

    // --- [LOWERING]

    private static Fin<SKPath> Lowered(OutlineKey key)
        => key.Shape switch {
            Shape.Rounded or Shape.Capsule => Built(path => {
                using SKRoundRect radii = Radii(key.Corners, key.Frame, key.Offset);
                key.Curve.Map<Action<SKPathBuilder>>(circular: held => held.AddRoundRect(radii, SKPathDirection.Clockwise), continuous: held => Continuous(held, radii))(path);
            }),
            Shape.Outlined outlined => Offset(Built(path => path.AddPath(outlined.Path, ImageFit.Mapping(outlined.Path.Bounds, key.Frame))), key.Offset),
            Shape.Icon icon => Iconed(key, icon, ImageFit.Mapping(icon.Set.Box, ImageFit.Contain.Fitted(SKRect.Inflate(key.Frame, -key.Inset, -key.Inset), icon.Set.Box.Size))),
            Shape.Placed placed => Lowered(key with {
                Shape = placed.Inner,
                Frame = SKRect.Create(key.Frame.Left + placed.Unit.Left * key.Frame.Width, key.Frame.Top + placed.Unit.Top * key.Frame.Height, placed.Unit.Width * key.Frame.Width,
                    placed.Unit.Height * key.Frame.Height),
            }),
            Shape.Combined combined => Combined(key, combined),
        };

    private static Fin<SKPath> Iconed(OutlineKey key, Shape.Icon icon, SKMatrix placed)
        => Offset(Built(path => path.AddPath(icon.Outline.Path, in placed)), key.Offset + icon.Set.Stem * placed.ScaleX * ((float)key.Weight / (float)SKFontStyleWeight.Normal - 1f) / 2f);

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
        using SKPaint rim = new() { Style = SKPaintStyle.Stroke, StrokeWidth = 2f * MathF.Abs(by), StrokeJoin = SKStrokeJoin.Round };
        using SKPath? edge = rim.GetFillPath(owned);
        return Optional(edge).ToFin(Fault.Of(UIReason.Refused, (owned.Bounds, by))).Bind(stroked => Joined(owned, stroked, by > 0f ? SKPathOp.Union : SKPathOp.Difference));
    }

    private static Fin<SKPath> Joined(SKPath first, SKPath second, SKPathOp op)
        => Optional(first.Op(second, op)).ToFin(Fault.Of(UIReason.Refused, (op, first.Bounds, second.Bounds)));

    private static SKPath Built(Action<SKPathBuilder> trace) {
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

    private static readonly Seq<Vector2> s_directions = [-Vector2.UnitY, Vector2.UnitX, Vector2.UnitY, -Vector2.UnitX];

    private static void Continuous(SKPathBuilder path, SKRoundRect shape) {
        (SKRect frame, Seq<float> radii) = (shape.Rect, toSeq(shape.Radii).Map(static radius => radius.X));
        Seq<SKPoint> vertices = [new(frame.Left, frame.Top), new(frame.Right, frame.Top), new(frame.Right, frame.Bottom), new(frame.Left, frame.Bottom)];
        Seq<(float P, float A, float B, float C, float D, float Arc)> shapes = radii.Map((radius, corner) => radius <= 0f ? default : Smoothed(radius,
            float.Min(Share(radii, corner, (corner + 1) % 4, Side(frame, corner)), Share(radii, corner, (corner + 3) % 4, Side(frame, (corner + 3) % 4))))).Strict();
        path.MoveTo(vertices[0] - (SKPoint)(s_directions[0] * shapes[0].P));
        shapes.AsIterable().Iter((shape, corner) => {
            (Vector2 along, Vector2 turned) = (s_directions[corner], s_directions[(corner + 1) % 4]);
            SKPoint origin = vertices[corner] - (SKPoint)(along * shape.P);
            Some(radii[corner]).Filter(static radius => radius > 0f).Iter(arc => {
                SKPoint At(float u, float v) => origin + (SKPoint)(along * u + turned * v);
                path.CubicTo(At(shape.A, 0f), At(shape.A + shape.B, 0f), At(shape.A + shape.B + shape.C, shape.D));
                path.ArcTo(new SKPoint(arc, arc), 0f, SKPathArcSize.Small, SKPathDirection.Clockwise, At(shape.A + shape.B + shape.C + shape.Arc, shape.D + shape.Arc));
                path.CubicTo(At(shape.A + shape.B + shape.C + shape.Arc + shape.D, shape.D + shape.Arc + shape.C), At(shape.A + shape.B + shape.C + shape.Arc + shape.D, shape.D + shape.Arc + shape.B + shape.C), At(shape.P, shape.P));
            });
            shapes.At(corner + 1).Iter(next => path.LineTo(vertices[corner + 1] - (SKPoint)(turned * next.P)));
        });
        path.Close();
    }

    private static (float P, float A, float B, float C, float D, float Arc) Smoothed(float radius, float budget) {
        float kept = float.Clamp(budget / radius - 1f, 0f, 0.6f);
        float extent = float.Min((1f + kept) * radius, budget);
        float sweep = MathF.PI / 2f * (1f - kept);
        float arc = MathF.Sin(sweep / 2f) * radius * MathF.Sqrt(2f);
        float bend = MathF.PI / 4f * kept;
        float c = radius * MathF.Tan((MathF.PI / 2f - sweep) / 4f) * MathF.Cos(bend);
        float d = c * MathF.Tan(bend);
        float b = (extent - arc - c - d) / 3f;
        return (extent, 2f * b, b, c, d, arc);
    }

    private static float Side(SKRect frame, int corner) => int.IsEvenInteger(corner) ? frame.Width : frame.Height;

    private static float Share(Seq<float> radii, int corner, int adjacent, float side) => side * radii[corner] / (radii[corner] + radii[adjacent]);
}
