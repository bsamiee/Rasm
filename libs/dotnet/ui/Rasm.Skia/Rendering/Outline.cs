using System.Numerics;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record HitShape;

internal sealed record OutlineKey(Shape Shape, Corners Corners, CornerCurve Curve, SKRect Frame, float Offset, float Inset, float Turn, bool Mirrored, int Weight) : HitShape {
    internal static OutlineKey Of(Shape shape, LayoutNode layout, SKRect frame, float offset)
        => new(shape, layout.Corners, layout.Style.Curve, frame, offset, layout.Style[LengthProperty.Inset], layout.Style.Cascaded.Turn.IfNone(0f), layout.Mirrors && shape is Shape.Icon { Mirrors: true },
            shape.Weighted ? layout.Style.Type.TextStyle.Combine(layout.Style.TextStyle).Weight.IfNone((int)SKFontStyleWeight.Normal) : (int)SKFontStyleWeight.Normal);

    internal static OutlineKey Glyph(Shape.Icon shape, LayoutNode layout, SKRect box) => Of(shape, layout, box, 0f) with { Inset = 0f, Turn = 0f };
}

internal sealed class Outline(SKPath path) : IDisposable {
    private readonly Lazy<SKPath> _inverted = new(() => new SKPath(path) { FillType = path.FillType ^ SKPathFillType.InverseWinding });

    internal SKPath Path => path;
    internal SKPath Inverted => _inverted.Value;

    internal static Outline Of(Action<SKPathBuilder> trace) => new(Built(trace));
    internal static Fin<Outline> Keyed(PaintCache cache, ResourceLease resources, OutlineKey key) => cache.Outlines.GetOrAdd(resources, key, () => Built(key));

    internal static bool Covers(HitShape key, SKPoint at, Option<ResourceCache<HitShape, Outline>> outlines = default) {
        return Figure.Placeable(at) && outlines.Match(
            Some: cache => cache.Use(key, () => Built(key), Contains),
            None: () => Try.lift(() => Built(key)).Run().Map(outline => outline.Using(Contains))).IfFail(alternative: false);

        bool Contains(Outline outline) => outline.Path.Contains(at.X, at.Y);
    }

    internal static SKPath Built(Action<SKPathBuilder> trace) {
        using SKPathBuilder builder = new();
        trace(builder);
        return builder.Detach();
    }

    private static Fin<Outline> Built(HitShape shape)
        => shape switch {
            HitPath hit => hit.Built(),
            OutlineKey key => Lowered(key).Map(path => new Outline(key is { Turn: 0f, Mirrored: false } ? path : path.Using(owned => Built(builder =>
                builder.AddPath(owned, SKMatrix.CreateRotationDegrees(key.Turn, key.Frame.MidX, key.Frame.MidY)
                    .PostConcat(SKMatrix.CreateScale(key.Mirrored ? -1f : 1f, 1f, key.Frame.MidX, key.Frame.MidY))))))),
        };

    // --- [LOWERING]

    private static Fin<SKPath> Lowered(OutlineKey key)
        => key.Shape switch {
            Shape.Rounded or Shape.Capsule => Curved(key),
            Shape.Outlined outlined => Offset(Placed(outlined, ImageFit.Mapping(outlined.Bounds, key.Frame)), key.Offset),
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
        using SKRoundRect radii = key.Corners.Rounded(key.Frame);
        radii.Inflate(key.Offset, key.Offset);
        return key.Curve.Traced(radii);
    }

    private static SKPath Placed(Shape.Outlined shape, SKMatrix placed)
        => shape.Geometry.Drawn().Using(source => Built(path => path.AddPath(source, in placed)));

    private static Fin<SKPath> Iconed(OutlineKey key, Shape.Icon icon, SKMatrix placed)
        => Offset(Placed(icon.Outline, placed),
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

    private static Fin<SKPath> Joined(SKPath first, SKPath second, SKPathOp op) => Optional(first.Op(second, op)).ToFin(Fault.Of(SkiaReason.Refused, (op, first.Bounds, second.Bounds)));

    // --- [CONTINUOUS]

    internal static SKPath Continuous(SKRoundRect shape) {
        const float Reach = 1.52866483f;
        SKRect frame = shape.Rect;
        Seq<Vector2> radii = toSeq(shape.Radii).Map(static (radius, corner) => int.IsEvenInteger(corner)
            ? new Vector2(radius.Y, radius.X) : new Vector2(radius.X, radius.Y)).Strict();
        return Built(path => {
            radii.AsIterable().Iter((radius, corner) => {
                bool even = int.IsEvenInteger(corner);
                bool rounded = radius.X > 0f && radius.Y > 0f;
                bool continuous = rounded && Fits(corner) && Fits((corner + radii.Count - 1) % radii.Count);
                Action<SKPoint> start = corner is 0 ? path.MoveTo : path.LineTo;
                start(At(new(continuous ? Reach : rounded ? 1f : 0f, 0f)));
                if (continuous) {
                    Vector2 outer = new(1.08849323f, 0f);
                    Vector2 inner = new(0.86840689f, 0f);
                    Vector2 shoulder = new(0.66993427f, 0.06549600f);
                    Vector2 bend = new(0.63149399f, 0.07491100f);
                    Vector2 middle = new(0.37282392f, 0.16905899f);
                    path.CubicTo(At(outer), At(inner), At(shoulder));
                    path.LineTo(At(bend));
                    path.CubicTo(At(middle), Mirrored(middle), Mirrored(bend));
                    path.LineTo(Mirrored(shoulder));
                    path.CubicTo(Mirrored(inner), Mirrored(outer), At(new(0f, Reach)));
                } else if (rounded) {
                    path.ArcTo(even ? new SKPoint(radius.Y, radius.X) : (SKPoint)radius, 0f, SKPathArcSize.Small, SKPathDirection.Clockwise, At(Vector2.UnitY));
                }

                SKPoint Mirrored(Vector2 control) => At(new(control.Y, control.X));

                SKPoint At(Vector2 control) {
                    Vector2 offset = control * radius;
                    return corner switch {
                        0 => new(frame.Left + offset.Y, frame.Top + offset.X),
                        1 => new(frame.Right - offset.X, frame.Top + offset.Y),
                        2 => new(frame.Right - offset.Y, frame.Bottom - offset.X),
                        _ => new(frame.Left + offset.X, frame.Bottom - offset.Y),
                    };
                }
            });
            path.Close();
        });

        bool Fits(int corner) => Reach * (radii[corner].Y + radii[(corner + 1) % radii.Count].X) <= (int.IsEvenInteger(corner) ? frame.Width : frame.Height);
    }

    // --- [CLEANUP]

    public void Dispose() => Disposables.DisposeAll(_inverted.IsValueCreated ? Seq(Inverted.Dispose, Path.Dispose) : Seq(Path.Dispose));
}
