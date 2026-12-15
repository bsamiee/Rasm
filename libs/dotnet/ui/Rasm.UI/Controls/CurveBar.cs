using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CurveBar(Bound<ToneCurve> Value) : View.Component {
    public ControlForm Form { get; init; } = ControlForm.Bar;
    public PlotPlane.Cartesian Plane { get; init; } = PlotPlane.Cartesian.Unit;
    public Func<ToneCurve, Func<double, double>> Fit { get; init; } = static curve => input => curve.At(Fraction.Clamped((float)input));
    public Seq<Func<double, double>> References { get; init; }
    public Option<Samples> Underlay { get; init; }
    public Seq<View> Behind { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        View editor = Value.Value.Map(curve => new Part.Drag<ToneCurve>(Value, Grips.Curve) { Chosen = Chosen }.Drawn(Plane, Ground(curve))).IfNone(Reading.Dash) with {
            Style = new(StyleRole.Well) { States = Reading.Marks(Value) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        View drawn = Form == ControlForm.Pad
            ? editor
            : new View.Opening(Value.Value.Map(curve => (View)new View.Plotted(Plane, new Pinned(Plane.Center, Traced(curve))) {
                Style = new(StyleRole.Field) { States = Reading.Marks(Value) },
            }).IfNone(Reading.Dash), new Lazy<View>(() => editor)) {
                Trigger = new Trigger.Press(),
            };
        return drawn with {
            Sizing = drawn.Sizing with { Width = Sizing.Fill },
            Spoken = drawn.Spoken with { Label = Value.Name, Help = Value.Help },
        };
    }

    private Seq<View> Ground(ToneCurve curve)
        => Behind
            + Underlay.Map(underlay => (View)new View.Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(Plane.Y.Domain.From) }) { Style = new(StyleRole.Trace) }).ToSeq()
            + toSeq(PhysicalAxis.Items).Map(static along => (View)new View.Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) })
            + (Plane.X == Plane.Y ? Seq<View>(new View.Mark(new Figure.Path([new Vector2(Plane.X.Domain.From), new Vector2(Plane.X.Domain.To)])) { Style = new(StyleRole.GridFine) }) : [])
            + References.Map(reference => (View)new View.Mark(new Figure.Graph(Plane.X.Domain, input => (float)reference(input))) { Style = new(StyleRole.Trace) })
            + Seq(Traced(curve));

    private View Traced(ToneCurve curve) {
        Func<double, double> fitted = Fit(curve);
        return new View.Mark(new Figure.Graph(Plane.X.Domain, input => (float)fitted(input))) { Style = new(StyleRole.Series) { Series = Style.Series } };
    }
}
