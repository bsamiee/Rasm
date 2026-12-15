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
    private static readonly PlotPlane.Polar s_wheel = new(new Axis.Periodic(AxisRange.Unit, 0, 0), Some<Axis>(new Axis.Linear(AxisRange.Unit)));

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }

    // --- [DRAWING]

    public static View Patch(Unicolour color)
        => Patched([new Material.Solid(new ColorValue.Fixed(color))]) with { Spoken = Accessible.Derived with { Value = new AccessValue.Text(Hex(color)) } };

    public override View Drawn(Context context) {
        Seq<Unicolour> offered = Swatches.IfNone(() => Value.Domain switch {
            Domain<Unicolour>.Offered { Items: var items } => items,
            Domain<Unicolour>.Any or Domain<Unicolour>.Measured or Domain<Unicolour>.Text or Domain<Unicolour>.File => [],
        });
        Option<Unicolour> shown = Value.Value || Value.Default;
        View face = Value.Value.Map(Patch).IfNone(Reading.Dash) with {
            Behavior = Behavior.None with {
                Lift = Value.Value.Map(color => Lift.Of(_ => new Transfer.Color(color))),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Color>((dropped, _, _) => Value.Write(EditPhase.Commit, dropped.Value))) : None,
            },
        };
        View drawn = Form switch {
            var form when form == ControlForm.Wheel => shown.Map(Wheel).IfNone(face),
            var form when form == ControlForm.Swatches => new Choice<Unicolour>(new Chosen<Unicolour>.One(Value)) {
                Offered = offered,
                Face = static color => new Item<Unicolour>(Hex(color)) { Picture = new ItemPicture.Drawn(Patch(color)) },
            },
            _ => shown.Map(color => (View)new View.Opening(face, new Lazy<View>(() => Picker(color, offered)))).IfNone(face),
        };
        return drawn with {
            Style = new(StyleRole.Field) { States = Reading.Marks(Value) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.PopUpButton, Label = Value.Name, Help = Value.Help, Value = Value.Value.Map(static color => (AccessValue)new AccessValue.Text(Hex(color))) },
        };
    }

    internal static View Patched(Seq<Material> fills)
        => new View.Layers {
            Style = new(StyleRole.Field) { Rules = new StyleSheet(HashMap((StyleRole.Field, ViewStyle.Empty with { Fills = Some(fills) }))) },
            Sizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    private View Picker(Unicolour color, Seq<Unicolour> offered) {
        double hue = Hue(color);
        return new View.Stack(PhysicalAxis.Vertical,
            Seq(new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
                    static held => new Vector2((float)held.Hsb.S, (float)held.Hsb.B),
                    at => held => Colored(hue, at.X, at.Y, held.Alpha.A)))).Drawn(PlotPlane.Cartesian.Unit, Patched([
                    Spread(new ColorValue.Fixed(Css.White), new ColorValue.Fixed(Colored(hue, 1d, 1d, 1d)), PhysicalAxis.Horizontal),
                    Spread(new ColorValue.Fixed(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0d)), new ColorValue.Fixed(Css.Black), PhysicalAxis.Vertical),
                ])) with {
                Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            },
                Channel(nameof(Hue), Scale.Angle with { Low = 0d, High = double.Tau, Curve = new ScaleCurve.Periodic(double.Tau) },
                    static held => double.DegreesToRadians(Hue(held)),
                    static (held, radians) => Colored(double.RadiansToDegrees(radians), held.Hsb.S, held.Hsb.B, held.Alpha.A),
                    new Material.Gradient(s_hues, new GradientShape.Linear(0f))))
            + (Alpha
                ? Seq(Channel(nameof(Alpha), Scale.Percent,
                    static held => held.Alpha.A,
                    static (held, alpha) => Colored(Hue(held), held.Hsb.S, held.Hsb.B, alpha),
                    Spread(new ColorValue.Fixed(Colored(hue, color.Hsb.S, color.Hsb.B, 0d)), new ColorValue.Fixed(Colored(hue, color.Hsb.S, color.Hsb.B, 1d)), PhysicalAxis.Horizontal)))
                : [])
            + Seq<View>(new TextField(new Bound<string>(new Key.Named(nameof(Hex)).Under(Value.Key), nameof(Hex), Some(Hex(color)), edit => when(edit.Phase == EditPhase.Commit,
                IO.lift(() => edit.Change(Hex(color)).Bind(Parsed)).Bind(parsed => Value.Write(EditPhase.Commit, parsed))).As()) {
                Settable = Value.Settable,
            }) { Form = ControlForm.Code })
            + (offered.IsEmpty ? [] : Seq<View>(this with { Form = ControlForm.Swatches, Swatches = offered }))) {
            Gap = Gap.Row,
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Wheel(Unicolour color)
        => new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
            static held => new Vector2((float)(Hue(held) / s_turn), (float)held.Hsb.S),
            static at => held => Colored(at.X * s_turn, at.Y, held.Hsb.B, held.Alpha.A)))).Drawn(s_wheel, Patched([
            new Material.Gradient(s_hues, new GradientShape.Sweep(UnitPoint.Center, 0f)),
            new Material.Gradient(new ColorRamp.Smooth([
                new Stop(new ColorValue.Fixed(Colored(0d, 0d, color.Hsb.B, 1d)), Fraction.MinValue),
                new Stop(new ColorValue.Fixed(Colored(0d, 0d, color.Hsb.B, 0d)), Fraction.MaxValue),
            ]), new GradientShape.Radial(UnitPoint.Center)),
        ])) with {
            Sizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = s_wheel.Aspect },
        };

    private View Channel(string name, Scale scale, Func<Unicolour, double> read, Func<Unicolour, double, Unicolour> write, Material ground)
        => new Bar<double>(Controls.Form.Focused(Value, new Key.Named(name).Under(Value.Key), name, held => Some(read(held)), (held, channel) => FinSucc(write(held, channel))) with {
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

    private static Fin<Unicolour> Parsed(string text)
        => Optional(Css.FromName(text)).Match(
            Some: static named => FinSucc(named),
            None: () => Try.lift(() => new Unicolour(text)).Run().MapFail(error => Fault.Of(UIReason.Unreadable, text, inner: error)));

    private static Unicolour Colored(double hue, double saturation, double brightness, double alpha) => new(ColourSpace.Hsb, hue, saturation, brightness, alpha);

    private static Material Spread(ColorValue from, ColorValue to, PhysicalAxis along)
        => new Material.Gradient(new ColorRamp.Smooth([new Stop(from, Fraction.MinValue), new Stop(to, Fraction.MaxValue)]) { Space = ColourSpace.Rgb },
            new GradientShape.Linear(along.Map(horizontal: 0f, vertical: (float)(s_turn / 4d))));
}
