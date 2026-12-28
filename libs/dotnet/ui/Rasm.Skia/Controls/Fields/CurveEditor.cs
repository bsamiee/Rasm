using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CurveEditor(Bound<ResponseCurve> Value) : View.Component {
    public ControlKind Form { get; init; } = ControlKind.Bar;
    public PlotPlane.Cartesian Plane { get; init; } = PlotPlane.Cartesian.Unit;
    public Func<ResponseCurve, Func<double, double>> Fit { get; init; } = static curve => input => curve.At(Fraction.Clamped((float)input));
    public Seq<Func<double, double>> References { get; init; }
    public Option<Samples> Underlay { get; init; }
    public Seq<View> Behind { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Option<Mark> graph = Value.Value.Map(Graphed);
        Vector2 Projected(Vector2 at) => new(Plane.X.Value(at.X), Plane.Y.Value(at.Y));
        Vector2 Unprojected(Vector2 at) => new(Plane.X.Fraction(at.X), Plane.Y.Fraction(at.Y));
        Grips<ResponseCurve> unit = FieldGrips.Geared(Grips.Curve);
        Grips<ResponseCurve> grips = unit with {
            Read = curve => unit.Read(curve).Map(grip => grip with { At = Projected(grip.At) }),
            Moved = (curve, targets, modifiers) => unit.Moved(curve, targets.Map(grip => grip with { At = Unprojected(grip.At) }), modifiers),
            Placed = unit.Placed.Map<Func<ResponseCurve, Vector2, Option<Key>, KeyModifiers, Option<(ResponseCurve Value, Key Key)>>>(place =>
                (curve, at, nearest, modifiers) => place(curve, Unprojected(at), nearest, modifiers)),
        };
        View drawn = Form == ControlKind.Pad
            ? Editor()
            : new Opening(graph.Map<View>(mark => new Plotted(Plane, new Pinned(Plane.Center, mark)) {
                Style = new(StyleRole.Field) { States = Value.Marks },
            }).IfNone(Bound.Blank), new Lazy<View>(Editor));
        return Readout.Marked(drawn with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } }, Value);

        View Editor() => graph.Map(mark => new Part.Drag<ResponseCurve>(Value, grips) {
            Chosen = Chosen,
            Fine = Fine,
            Snaps = Snaps,
            Face = (_, at) => new Layers {
                Spoken = Readout.Described(Value, Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Value = new AccessValue.Text(Plane.Spoken(at, format)),
                }),
            },
        }.Drawn(Plane, Behind
            + Underlay.Map<View>(underlay => new Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(Plane.Y.Domain.From) }) { Style = StyleRole.Trace }).ToSeq()
            + toSeq(PhysicalAxis.Items).Map<View>(static along => new Mark(new Figure.Grid(along)) { Style = StyleRole.Grid })
            + Seq<View>(new Mark(new Figure.Path([Projected(Vector2.Zero), Projected(Vector2.One)])) { Style = StyleRole.GridFine })
            + References.Map<View>(reference => new Mark(new Figure.Graph(Plane.X.Domain, input => (float)reference(input))) { Style = StyleRole.Trace })
            + Seq<View>(mark))).IfNone(Bound.Blank) with {
            Style = new(StyleRole.Well) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
    }

    private Mark Graphed(ResponseCurve curve) {
        Func<double, double> fitted = Fit(curve);
        return new Mark(new Figure.Graph(Plane.X.Domain, input => Plane.Y.Value((float)fitted(Plane.X.Fraction((float)input))))) { Style = new(StyleRole.Series) { Series = Style.Series } };
    }
}
