using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RampBar(Bound<ColorRamp> Value) : View.Component {
    public Option<Bound<Selection>> Chosen { get; init; }
    public Seq<(string Name, ColorRamp Value)> Presets { get; init; }
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public bool Alpha { get; init; } = true;
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;

    public override View Drawn(Context context) {
        Seq<(string Name, ColorRamp Value)> offered = toSeq((Presets + Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        }).DistinctBy(static preset => preset.Value)).Strict();
        HashMap<ColorRamp, string> names = toHashMap(offered.Map(static preset => (preset.Value, preset.Name)));
        QuantityFormat format = Value.Formatted(context.Format);
        Ticks ticks = new(Scale.Percent, Fine);
        Grips<ColorRamp> grips = FieldGrips.Geared(Grips.Ramp) with {
            Incremented = Some<Func<ColorRamp, Key, int, Gear, KeyModifiers, Option<ColorRamp>>>((ramp, key, steps, gear, _) =>
                Shift(ramp, key, (current, _, _) => ticks.Stepped(current, steps, gear))),
            Endpoint = Some<Func<ColorRamp, Key, int, Option<ColorRamp>>>(static (ramp, key, sign) =>
                Shift(ramp, key, (_, low, high) => sign < 0 ? low : high)),
            Assigned = Some<Func<ColorRamp, Key, double, Option<ColorRamp>>>(static (ramp, key, target) =>
                Shift(ramp, key, (_, low, high) => target >= low && target <= high ? target : double.NaN)),
        };
        View bar = Value.Value.Map(ramp => new Part.Drag<ColorRamp>(Value, grips) {
            Chosen = Chosen,
            Fine = Fine,
            Snaps = Snaps,
            Face = (key, _) => Stopped(ramp, key, ticks, format, context),
        }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), Painted(ramp))).IfNone(Bound.Blank).Grown();
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal, Seq(bar) + (offered.IsEmpty ? [] : Seq<View>(new ChoiceField<ColorRamp>(new Chosen<ColorRamp>.One(Value)) {
            Form = ControlForm.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(names.Find(ramp).IfNone(() => Item.Named(unit, ramp).Name)) {
                Picture = new ItemPicture.Drawn(Painted(ramp)),
            },
        }))) {
            Gap = Gap.Row,
            Style = new(StyleRole.Field),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }, Value);

        static Option<ColorRamp> Shift(ColorRamp ramp, Key key, Func<double, double, double, double> change)
            => from index in FieldGrips.Channel(key).Filter(held => held < ramp.Stops.Count)
               let limits = Limits(ramp, index)
               let target = change(ramp.Stops[index].At, limits.Low, limits.High)
               where double.IsFinite(target)
               select Grips.Ramp.Moved(ramp, [new Grip(key, FieldGrips.OnTrack(PhysicalAxis.Horizontal, double.Clamp(target, limits.Low, limits.High)))], KeyModifiers.None).Value;
    }

    private View Stopped(ColorRamp ramp, Key key, Ticks ticks, QuantityFormat format, Context context) {
        View marker = new Layers {
            Style = new(StyleRole.Stop),
            Spoken = (from index in FieldGrips.Channel(key)
                      from stop in ramp.Stops.At(index)
                      select ticks.Spoken(Value, format, stop.At, Limits(ramp, index), index, ramp.Stops.Count)).IfNone(Accessible.Derived),
        };
        return Value.Settable ? new Opening(marker, Opened) { Trigger = new Trigger.Secondary() } : marker;

        View Opened() {
            Configuration gamut = Gamut.IfNone(context.Theme.Theme.Palette.Gamut);
            Bound<Unicolour> stopColor = Value.Focused(
                held => held.Stops.At(key).Map(stop => (stop.Color.Literal || context.Enclosing.Bind(scope => scope.Enclosing.Color(stop.Color))
                    .Map(color => color.ToUnicolour(gamut))).IfNone(() => new Unicolour(gamut, ColourSpace.Rgb, 0d))),
                (held, color) => held.WithStops(held.Stops.Map((stop, index) => Grips.Keyed(index) == key ? stop with { Color = new ColorValue.Fixed(color) } : stop))) with {
                Key = key.Under(Value.Key),
            };
            ColorBar editor = new(stopColor) { Alpha = Alpha, Gamut = Gamut, Space = Space, Fine = Fine, Snaps = Snaps };
            return stopColor.Value.Map<View>(color => editor.Picker(ColorBar.In(color, gamut), [], format.Culture)).IfNone(Bound.Blank);
        }
    }

    private static (double Low, double High) Limits(ColorRamp ramp, int index)
        => (index is 0 ? 0d : (float)ramp.Stops[index - 1].At, index + 1 < ramp.Stops.Count ? (float)ramp.Stops[index + 1].At : 1d);

    private static View Painted(ColorRamp ramp) => ColorBar.Patched(new Material.Gradient(ramp, new GradientShape.Linear(0f)));
}

public sealed record CurveBar(Bound<ToneCurve> Value) : View.Component {
    public ControlForm Form { get; init; } = ControlForm.Bar;
    public PlotPlane.Cartesian Plane { get; init; } = PlotPlane.Cartesian.Unit;
    public Func<ToneCurve, Func<double, double>> Fit { get; init; } = static curve => input => curve.At(Fraction.Clamped((float)input));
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
        Grips<ToneCurve> unit = FieldGrips.Geared(Grips.Curve);
        Grips<ToneCurve> grips = unit with {
            Read = curve => unit.Read(curve).Map(grip => grip with { At = Projected(grip.At) }),
            Moved = (curve, targets, modifiers) => unit.Moved(curve, targets.Map(grip => grip with { At = Unprojected(grip.At) }), modifiers),
            Placed = unit.Placed.Map<Func<ToneCurve, Vector2, Option<Key>, KeyModifiers, Option<(ToneCurve Value, Key Key)>>>(place =>
                (curve, at, nearest, modifiers) => place(curve, Unprojected(at), nearest, modifiers)),
        };
        View drawn = Form == ControlForm.Pad
            ? Editor()
            : new Opening(graph.Map<View>(mark => new Plotted(Plane, new Pinned(Plane.Center, mark)) {
                Style = new(StyleRole.Field) { States = Value.Marks },
            }).IfNone(Bound.Blank), new Lazy<View>(Editor));
        return Reading.Marked(drawn with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } }, Value);

        View Editor() => graph.Map(mark => new Part.Drag<ToneCurve>(Value, grips) {
            Chosen = Chosen,
            Fine = Fine,
            Snaps = Snaps,
            Face = (_, at) => new Layers {
                Spoken = Reading.Described(Value, Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Value = new AccessValue.Text(Plane.Spoken(at, format)),
                }),
            },
        }.Drawn(Plane, Behind
            + Underlay.Map<View>(underlay => new Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(Plane.Y.Domain.From) }) { Style = new(StyleRole.Trace) }).ToSeq()
            + toSeq(PhysicalAxis.Items).Map<View>(static along => new Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) })
            + Seq<View>(new Mark(new Figure.Path([Projected(Vector2.Zero), Projected(Vector2.One)])) { Style = new(StyleRole.GridFine) })
            + References.Map<View>(reference => new Mark(new Figure.Graph(Plane.X.Domain, input => (float)reference(input))) { Style = new(StyleRole.Trace) })
            + Seq<View>(mark))).IfNone(Bound.Blank) with {
            Style = new(StyleRole.Well) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
    }

    private Mark Graphed(ToneCurve curve) {
        Func<double, double> fitted = Fit(curve);
        return new Mark(new Figure.Graph(Plane.X.Domain, input => Plane.Y.Value((float)fitted(Plane.X.Fraction((float)input))))) { Style = new(StyleRole.Series) { Series = Style.Series } };
    }
}
