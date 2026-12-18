using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorBar(Bound<Unicolour> Value) : View.Component {
    private static readonly double s_turn = double.RadiansToDegrees(double.Tau);
    private static readonly ColorRamp s_hues = new ColorRamp.Smooth(Fraction.Partition(4).Map(static at => new Stop(new ColorValue.Fixed(Colored(s_turn * (float)at, 1d, 1d, 1d)), at))) {
        Space = ColourSpace.Hsb,
    };

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }

    // --- [DRAWING]

    public static View Patch(Unicolour color) => Patched([new Material.Solid(new ColorValue.Fixed(color))]) with { Spoken = Accessible.Derived with { Value = new AccessValue.Text(Hex(color)) } };

    public override View Drawn(Context context) {
        Seq<Unicolour> offered = Swatches.IfNone(() => Value.Domain switch {
            Domain<Unicolour>.Offered { Items: var items } => items,
            Domain<Unicolour>.Any or Domain<Unicolour>.Measured or Domain<Unicolour>.Text or Domain<Unicolour>.File => [],
        });
        Option<Unicolour> shown = Value.Value || Value.Default;
        View face = Value.Value.Map(Patch).IfNone(Bound.Blank) with {
            Behavior = Behavior.None with {
                Lift = Value.Value.Map(color => Lift.Of(_ => new Transfer.Color(color))),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Color>((dropped, _, _) => Value.Write(EditPhase.Commit, dropped.Value))) : None,
            },
        };
        View drawn = Form.SwitchPartially(
            (Bar: this, Shown: shown, Face: face, Offered: offered),
            @default: static (held, _) => Opened(held),
            wheel: static held => held.Shown.Map(held.Bar.Wheel).IfNone(held.Face),
            swatches: static held => new Choice<Unicolour>(new Chosen<Unicolour>.One(held.Bar.Value)) {
                Offered = held.Offered,
                Face = static color => new Item<Unicolour>(Hex(color)) { Picture = new ItemPicture.Drawn(Patch(color)) },
            });
        return Reading.Marked(drawn with { Spoken = drawn.Spoken with { Value = Value.Value.Map(static color => (AccessValue)new AccessValue.Text(Hex(color))) } }, Value) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    internal static View Patched(Seq<Material> fills)
        => new Layers {
            Style = new(StyleRole.Field) { Rules = new StyleSheet(HashMap((StyleRole.Field, ViewStyle.Empty with { Fills = Some(fills) }))) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    private static View Opened((ColorBar Bar, Option<Unicolour> Shown, View Face, Seq<Unicolour> Offered) held)
        => held.Shown.Map(color => (View)new Opening(held.Face, new Lazy<View>(() => held.Bar.Picker(color, held.Offered)))).IfNone(held.Face);

    private Flex Picker(Unicolour color, Seq<Unicolour> offered) {
        double hue = Hue(color);
        return new Flex(PhysicalAxis.Vertical,
            Seq(new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
                    static held => new Vector2((float)held.Hsb.S, (float)held.Hsb.B),
                    at => held => Colored(hue, at.X, at.Y, held.Alpha.A)))).Drawn(PlotPlane.Cartesian.Unit, Patched([
                    Spread(new ColorValue.Fixed(Css.White), new ColorValue.Fixed(Colored(hue, 1d, 1d, 1d)), PhysicalAxis.Horizontal),
                    Spread(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0d)), new ColorValue.Fixed(Css.Black), PhysicalAxis.Vertical),
                ])) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            },
                Channel(nameof(Hue), Scale.Angle with { Low = 0d, High = double.Tau, Curve = new ScaleCurve.Periodic(double.Tau) },
                    static held => double.DegreesToRadians(Hue(held)),
                    static (held, radians) => Colored(double.RadiansToDegrees(radians), held.Hsb.S, held.Hsb.B, held.Alpha.A),
                    new Material.Gradient(s_hues, new GradientShape.Linear(0f))))
            + (Alpha
                ? Seq<View>(Channel(nameof(Alpha), Scale.Percent,
                    static held => held.Alpha.A,
                    static (held, alpha) => Colored(Hue(held), held.Hsb.S, held.Hsb.B, alpha),
                    Spread(new ColorValue.Fixed(Colored(hue, color.Hsb.S, color.Hsb.B, 0d)), new ColorValue.Fixed(Colored(hue, color.Hsb.S, color.Hsb.B, 1d)), PhysicalAxis.Horizontal)))
                : [])
            + Seq<View>(new TextField(Value.Focused(static held => Some(Hex(held)), static (_, typed) => Optional(Css.FromName(typed)).Match(
                Some: static named => named,
                None: () => Try.lift(() => new Unicolour(typed)).Run().MapFail(error => Fault.Of(UIReason.Unreadable, typed, inner: error)))) with {
                Key = new Key.Named(nameof(Hex)).Under(Value.Key),
                Name = nameof(Hex),
            }) {
                Form = ControlForm.Code,
            })
            + (offered.IsEmpty ? [] : Seq<View>(this with { Form = ControlForm.Swatches, Swatches = offered }))) {
            Gap = Gap.Row,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Wheel(Unicolour color)
        => new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
            static held => new Vector2((float)(Hue(held) / s_turn), (float)held.Hsb.S),
            static at => held => Colored(at.X * s_turn, at.Y, held.Hsb.B, held.Alpha.A)))).Drawn(PlotPlane.Polar.Unit, Patched([
            new Material.Gradient(s_hues, new GradientShape.Sweep(UnitPoint.Center, 0f)),
            new Material.Gradient(new ColorRamp.Smooth([
                new Stop(new ColorValue.Fixed(Colored(0d, 0d, color.Hsb.B, 1d)), Fraction.MinValue),
                new Stop(new ColorValue.Fixed(Colored(0d, 0d, color.Hsb.B, 0d)), Fraction.MaxValue),
            ]), new GradientShape.Radial(UnitPoint.Center)),
        ])) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = PlotPlane.Polar.Unit.Aspect },
        };

    private Bar<double> Channel(string name, Scale scale, Func<Unicolour, double> read, Func<Unicolour, double, Unicolour> write, Material ground)
        => new(Value.Focused(held => Some(read(held)), (held, channel) => write(held, channel)) with {
            Key = new Key.Named(name).Under(Value.Key),
            Name = name,
            Domain = new Domain<double>.Measured(scale),
        }) {
            Filled = false,
            Behind = [Patched([ground])],
        };

    // --- [VALUES]

    private static double Hue(Unicolour color) => double.IsNaN(color.Hsb.H) ? 0d : color.Hsb.H;

    private static string Hex(Unicolour color) {
        Unicolour shown = color.MapToRgbGamut(GamutMap.OklchChromaReduction);
        return shown.Alpha.A < 1d ? shown.Hex + shown.Alpha.Hex : shown.Hex;
    }

    private static Unicolour Colored(double hue, double saturation, double brightness, double alpha) => new(ColourSpace.Hsb, hue, saturation, brightness, alpha);

    private static Material.Gradient Spread(ColorValue from, ColorValue to, PhysicalAxis along)
        => new(new ColorRamp.Smooth([new Stop(from, Fraction.MinValue), new Stop(to, Fraction.MaxValue)]) { Space = ColourSpace.Rgb },
            new GradientShape.Linear(along.Map(horizontal: 0f, vertical: (float)(s_turn / 4d))));
}

public sealed record RampBar(Bound<ColorRamp> Value) : View.Component {
    public Option<Bound<Selection>> Chosen { get; init; }
    public Seq<(string Name, ColorRamp Value)> Presets { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<(string Name, ColorRamp Value)> offered = Presets + Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        };
        HashMap<ColorRamp, string> names = toHashMap(offered.DistinctBy(static preset => preset.Value).Select(static preset => (preset.Value, preset.Name)));
        View bar = Value.Value.Map(ramp => new Part.Drag<ColorRamp>(Value, Grips.Ramp) {
            Chosen = Chosen,
            Face = (key, _) => Stopped(key),
        }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), Painted(ramp))).IfNone(Bound.Blank) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
        return new Flex(PhysicalAxis.Horizontal, Seq(bar) + (offered.IsEmpty ? [] : Seq<View>(new Choice<ColorRamp>(new Chosen<ColorRamp>.One(Value)) {
            Form = ControlForm.Menu,
            Offered = offered.Map(static preset => preset.Value),
            Face = ramp => new Item<ColorRamp>(names.Find(ramp).IfNone(() => Item.Named(unit, ramp).Name)) {
                Picture = new ItemPicture.Drawn(Painted(ramp)),
            },
        }))) {
            Gap = Gap.Row,
            Style = new(StyleRole.Field) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = Value.Name, Help = Value.Help },
        };
    }

    private Opening Stopped(Key key)
        => new(
            new Layers { Style = new(StyleRole.Stop) { States = Selection.Of(Chosen).Holds(key) ? [StyleState.Chosen] : [] } },
            new Lazy<View>(() => new ColorBar(Value.Focused(
                ramp => ramp.Stops.At(key).Bind(static stop => stop.Color.Literal),
                (ramp, color) => ramp.WithStops(ramp.Stops.Map((stop, index) =>
                    Grips.Keyed(index) == key ? stop with { Color = new ColorValue.Fixed(color) } : stop))) with { Key = key.Under(Value.Key) }) {
                Form = ControlForm.Wheel,
            })) {
            Trigger = new Trigger.Press(),
        };

    private static View Painted(ColorRamp ramp) => ColorBar.Patched([new Material.Gradient(ramp, new GradientShape.Linear(0f))]);
}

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
        Option<Mark> graph = Value.Value.Map(Graphed);
        View editor = graph.Map(mark => new Part.Drag<ToneCurve>(Value, Grips.Curve) { Chosen = Chosen }.Drawn(Plane, Behind
            + Underlay.Map(underlay => (View)new Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(Plane.Y.Domain.From) }) { Style = new(StyleRole.Trace) }).ToSeq()
            + toSeq(PhysicalAxis.Items).Map(static along => (View)new Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) })
            + (Plane.X == Plane.Y ? Seq<View>(new Mark(new Figure.Path([new Vector2(Plane.X.Domain.From), new Vector2(Plane.X.Domain.To)])) { Style = new(StyleRole.GridFine) }) : [])
            + References.Map(reference => (View)new Mark(new Figure.Graph(Plane.X.Domain, input => (float)reference(input))) { Style = new(StyleRole.Trace) })
            + Seq<View>(mark))).IfNone(Bound.Blank) with {
            Style = new(StyleRole.Well) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
        View drawn = Form == ControlForm.Pad
            ? editor
            : new Opening(graph.Map(mark => (View)new Plotted(Plane, new Pinned(Plane.Center, mark)) {
                Style = new(StyleRole.Field) { States = Value.Marks },
            }).IfNone(Bound.Blank), new Lazy<View>(() => editor)) {
                Trigger = new Trigger.Press(),
            };
        return drawn with {
            BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill },
            Spoken = drawn.Spoken with { Label = Value.Name, Help = Value.Help },
        };
    }

    private Mark Graphed(ToneCurve curve) {
        Func<double, double> fitted = Fit(curve);
        return new Mark(new Figure.Graph(Plane.X.Domain, input => (float)fitted(input))) { Style = new(StyleRole.Series) { Series = Style.Series } };
    }
}
