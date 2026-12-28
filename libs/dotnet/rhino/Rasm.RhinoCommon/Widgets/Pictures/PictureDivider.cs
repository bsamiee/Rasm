using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Styling;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PictureDivider(Rectangle3d Sheet, Bound<UnitLine> Across) {
    public required (string First, string Second) Labels { get; init; }
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 1d);
    public WidgetPaint Shade { get; init; } = new WidgetPaint.Hsv(0d, 0d, 0d, 0.72d);

    public static bool IsVertical(UnitLine across)
        => float.Abs(across.To.Vector.Y - across.From.Vector.Y) >= float.Abs(across.To.Vector.X - across.From.Vector.X);

    public Widget In<TState>(WidgetState<TState> state) where TState : notnull => Across.Value.Map(line => Drawn(state, line)).IfNone(Widget.Empty);

    private Widget Drawn<TState>(WidgetState<TState> state, UnitLine line) where TState : notnull {
        bool vertical = IsVertical(line);
        float offset = (Along(line.To) - Along(line.From)) / 2f;
        float limit = float.Abs(offset);
        Bound<double> middle = Across.Focused(ends => Some(((double)Along(ends.From) + Along(ends.To)) / 2d), (ends, point) => {
            float slope = (Along(ends.To) - Along(ends.From)) / 2f;
            float at = float.Clamp((float)point, float.Abs(slope), 1f - float.Abs(slope));
            return new UnitLine(Moved(ends.From, at - slope), Moved(ends.To, at + slope));
        }).Within(limit, 1d - limit);
        double control = state.Theme.Map(static theme => theme.Control).IfNone(28f);
        double inset = state.Theme.Map(static theme => theme.Points(Gap.Cell)).IfNone(5f);
        double text = state.Theme.Map(static theme => theme.Typed(TypeRole.Label).Size).IfNone(12f);
        PartInput input = Handles.Along(middle, vertical ? new LineCurve(Sheet.PointAt(limit, 0.5d), Sheet.PointAt(1d - limit, 0.5d))
            : new LineCurve(Sheet.PointAt(0.5d, 1d - limit), Sheet.PointAt(0.5d, limit))).Grip.Input;
        WidgetStyle strokes = new() {
            Stroke = Some<WidgetPaint>(Ink), Halo = Some(Shade), HaloWidth = 1.5d,
            Width = Some<Scalar>(1.25d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always,
        };
        WidgetPart seam = new(new Primitive.Path(Place(middle.Number() - offset, Beside(line.From)), Place(middle.Number() + offset, Beside(line.To)))) {
            Input = input, Style = strokes with { PickboxRadius = control / 4d },
        };
        WidgetPart grip = new(new Primitive.Grip(ScalarPoint.Origin)) {
            Frame = new PartFrame.Facing(Place(middle.Number(), 0.5d)), Input = input,
            Role = WidgetRole.Handle,
            Style = strokes with {
                Fill = Some(Shade),
                Extent = Some<Scalar>(control),
                PickboxRadius = control / 2d,
                States = HashMap(
                    (WidgetStyleState.Hover, new WidgetStyle { Extent = Some<Scalar>(control), Width = Some<Scalar>(1.8d) }),
                    (WidgetStyleState.Pressed, new WidgetStyle { Extent = Some<Scalar>(control), Stroke = Some<WidgetPaint>(Ink), Fill = Some(Shade) })),
            },
        };
        Scalar point = new Scalar.PointAt(grip);
        Scalar drop = (control + inset) * point;
        return seam + grip
            + new WidgetPart(Arrow(-1d), Arrow(1d)) { Frame = grip.Frame, Style = strokes with { HaloWidth = 0d } }
            + Label(Labels.First, leading: true) + Label(Labels.Second, leading: false);

        float Along(UnitPoint at) => (float)(vertical ? at.X : at.Y);

        double Beside(UnitPoint at) => (float)(vertical ? at.Y : at.X);

        UnitPoint Moved(UnitPoint at, float along) => vertical ? at with { X = Fraction.Clamped(along) } : at with { Y = Fraction.Clamped(along) };

        Scalar PointX(Scalar u) => Sheet.X.T0 + u * Sheet.Width;

        ScalarPoint Place(Scalar along, Scalar across) => ScalarPoint.On(Sheet.Plane, PointX(vertical ? along : across), Sheet.Y.T0 + (vertical ? across : along) * Sheet.Height);

        ScalarPoint Tip(double along, double across) => new(vertical ? along : across, vertical ? across : along, 0d);

        Primitive.Path Arrow(double direction) => new(Tip(direction * inset, inset), Tip(direction * inset * 2d, 0d), Tip(direction * inset, -inset));

        WidgetPart Label(string label, bool leading) {
            WidgetStyle style = new() {
                Fill = Some(WidgetPaint.Transparent), Ink = Some<WidgetPaint>(Ink), Halo = Some(Shade), HaloWidth = 1.5d,
                FontSize = Some<Scalar>(text), Weight = Font.FontWeight.Semibold, OccludedOpacity = 1d,
            };
            Scalar width = state.Width(label, text, style) * point;
            Scalar range = vertical ? Sheet.Height : Sheet.Width;
            Scalar along = middle.Number() - offset + 2d * offset * drop / range;
            Scalar pad = (vertical ? inset : inset + text) * point / (vertical ? Sheet.Width : Sheet.Height);
            Scalar edge = along + (leading ? -pad : pad);
            return new WidgetPart(new Primitive.Label(label, Place(edge, drop / range)) {
                Places = [new LabelPlace(Vector2d.Zero) {
                    Horizontal = vertical && leading ? TextHorizontalAlignment.Right : TextHorizontalAlignment.Left,
                }],
            }) {
                Role = WidgetRole.Label, Style = style,
                Shown = Some(vertical ? (leading ? PointX(edge) - width > Sheet.X.T0 : PointX(edge) + width < Sheet.X.T1)
                    : (leading ? edge > 0d : edge < 1d)),
            };
        }
    }
}
