using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PictureCrop(Rectangle3d Sheet, Bound<UnitRect> Area) {
    public required Vector2 Pixels { get; init; }
    public Option<Factor> Proportion { get; init; }
    public Seq<UnitRect> Guides { get; init; }
    public int Divisions { get; init; } = 3;
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 1d);
    public WidgetPaint Shade { get; init; } = new WidgetPaint.Hsv(0d, 0d, 0d, 0.58d);

    public static implicit operator Widget(PictureCrop crop) => crop.Area.Value.Map(crop.Drawn).IfNone(Widget.Empty);

    private Widget Drawn(UnitRect area) {
        Widget lines = new(Fraction.Partition(Divisions + 1).Tail.Init.Map(step => new WidgetPart(
                Line(new UnitPoint(step, Fraction.MinValue), new UnitPoint(step, Fraction.MaxValue)),
                Line(new UnitPoint(Fraction.MinValue, step), new UnitPoint(Fraction.MaxValue, step))) {
            Style = new WidgetStyle { Opacity = Some<Scalar>(0.28d), Stroke = Some<WidgetPaint>(Ink) },
        }) + Guides.Map(guide => new WidgetPart(Sheet.Cropped(new UnitRect(area.At(guide.Low), area.At(guide.High))).Outline()) { Role = WidgetRole.Guide }));
        return Area.Settable ? Shaded(area) + lines + Dragged(area) : lines;

        Primitive.Path Line(UnitPoint from, UnitPoint to) => new(Sheet.PointAt(area.At(from)), Sheet.PointAt(area.At(to)));
    }

    private Widget Shaded(UnitRect area) {
        (UnitPoint low, UnitPoint high) = (area.Low, area.High);
        return new WidgetPart(Seq(
                new UnitRect(UnitPoint.Start, new UnitPoint(Fraction.MaxValue, low.Y)), new UnitRect(new UnitPoint(Fraction.MinValue, high.Y), UnitPoint.BottomTrailing),
                new UnitRect(new UnitPoint(Fraction.MinValue, low.Y), new UnitPoint(low.X, high.Y)), new UnitRect(new UnitPoint(high.X, low.Y), new UnitPoint(Fraction.MaxValue, high.Y)))
            .Map<Primitive>(outside => Sheet.Cropped(outside).Outline())) {
            Style = new WidgetStyle { Fill = Some(Shade), Stroke = Some(WidgetPaint.Transparent) },
        };
    }

    private Widget Dragged(UnitRect area) {
        Rectangle3d cropped = Sheet.Cropped(area);
        Bound<UnitPoint> center = Area.Focused(static held => Some(held.Center), static (held, at) => held.Centered(at));
        return new WidgetPart(cropped.Outline()) {
            Style = new WidgetStyle { Fill = Some(WidgetPaint.Transparent), Stroke = Some(WidgetPaint.Transparent) },
            Input = Sheet.Point(center).Grip.Input,
        }
            + cropped.Brackets(24d, new WidgetStyle { Width = Some<Scalar>(2d), Stroke = Some<WidgetPaint>(Ink) })
            + new Widget(Sheet.Corners(Area, (held, anchor, pointer) => held.Resized(anchor, pointer, Pixels, Proportion))
                .Map(static hand => hand.Grip with { Style = hand.Grip.Style with { PickboxRadius = 10d, Reveal = WidgetReveal.Always } }));
    }
}
