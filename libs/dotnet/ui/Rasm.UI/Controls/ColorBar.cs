using System.Globalization;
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
    private const double MaxOklchChroma = 0.4d;
    private static readonly double s_turn = double.RadiansToDegrees(double.Tau);
    private static readonly ColorRamp s_hues = new ColorRamp.Smooth(Fraction.Partition(4).Map(static at => new Stop(new ColorValue.Fixed(Colored(Configuration.Default, s_turn * (float)at, 1d, 1d, 1d)), at))) {
        Space = ColourSpace.Hsb,
    };

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;

    // --- [DRAWING]

    public static View Patch(Unicolour color) => Patched([new Material.Solid(new ColorValue.Fixed(color))]) with { Spoken = Accessible.Derived with { Value = new AccessValue.Text(Hex(color)) } };

    public override View Drawn(Context context) {
        Configuration gamut = Gamut.IfNone(context.Theme.Theme.Palette.Gamut);
        Seq<Unicolour> offered = Swatches.IfNone(() => Value.Domain switch {
            Domain<Unicolour>.Offered { Items: var items } => items,
            Domain<Unicolour>.Any or Domain<Unicolour>.Measured or Domain<Unicolour>.Text or Domain<Unicolour>.File => [],
        });
        Option<Unicolour> shown = Value.Value || Value.Default;
        bool outOfGamut = Value.Value.Exists(color => !InGamut(color, gamut));
        View face = Value.Value.Map(Patch).IfNone(Bound.Blank) with {
            Style = Look.None with { States = outOfGamut ? [StyleState.Warning] : [] },
            Behavior = Behavior.None with {
                Lift = Value.Value.Map(color => Lift.Of(_ => new Transfer.Color(color))),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Color>((dropped, _, _) => Value.Write(EditPhase.Commit, dropped.Value))) : None,
            },
        };
        View drawn = Form.SwitchPartially(
            (Bar: this, Shown: shown, Face: face, Offered: offered, Gamut: gamut, Context: context),
            @default: static (held, _) => Opened(held),
            wheel: static held => held.Shown.Map(color => held.Bar.Wheel(color, held.Gamut)).IfNone(held.Face),
            swatches: static held => new Choice<Unicolour>(new Chosen<Unicolour>.One(held.Bar.Value)) {
                Offered = held.Offered,
                Face = static color => new Item<Unicolour>(Hex(color)) { Picture = new ItemPicture.Drawn(Patch(color)) },
            });
        return Reading.Marked(drawn with {
            Spoken = drawn.Spoken with {
                Value = Value.Value.Map(color => (AccessValue)new AccessValue.Text(SpokenColor(color, gamut))),
            },
        }, Value) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    internal static View Patched(Seq<Material> fills)
        => new Layers {
            Style = new(StyleRole.Field) { Rules = new StyleSheet(HashMap((StyleRole.Field, ViewStyle.Empty with { Fills = Some(fills) }))) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    private static View Opened((ColorBar Bar, Option<Unicolour> Shown, View Face, Seq<Unicolour> Offered, Configuration Gamut, Context Context) held)
        => held.Bar.Value.Settable
            ? held.Shown.Map(color => (View)new Opening(held.Face, new Lazy<View>(() => held.Bar.Picker(color, held.Offered, held.Gamut, held.Context)))).IfNone(held.Face)
            : held.Face;

    private Flex Picker(Unicolour color, Seq<Unicolour> offered, Configuration gamut, Context context) {
        Unicolour inGamut = color.ConvertToConfiguration(gamut);
        bool outOfGamut = !InGamut(color, gamut);
        bool oklchMode = Space == ColourSpace.Oklch || outOfGamut;
        Seq<View> controls = oklchMode
            ? OklchControls(inGamut, gamut)
            : HsbControls(inGamut, gamut);
        Option<View> gamutAction = outOfGamut && Value.Settable
            ? Some<View>(new Flex(PhysicalAxis.Horizontal,
                new Layers { Style = new(StyleRole.Status) { States = [StyleState.Warning] } },
                new Text(SpokenColor(inGamut, gamut)) { Role = TypeRole.Note, MaxLines = 1, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
                new Layers(new Text(Hex(inGamut)) { Role = TypeRole.Code, VerticalAlignment = Fraction.Half }) {
                    Key = new Key.Named("MapGamut").Under(Value.Key),
                    Style = new(StyleRole.Button),
                    Behavior = Behavior.None with {
                        Part = new Part.Press(_ => Value.Write(EditPhase.Commit, inGamut.MapToRgbGamut())),
                    },
                    Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Hex(inGamut) },
                }) {
                Align = UnitPoint.Center,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            })
            : None;

        return new Flex(PhysicalAxis.Vertical,
            controls
            + gamutAction.ToSeq()
            + (Alpha
                ? Seq<View>(Channel(nameof(Alpha), Scale.Percent,
                    static held => held.Alpha.A,
                    (held, alpha) => held.ConvertToConfiguration(gamut).WithAlpha(alpha),
                    Spread(new ColorValue.Fixed(inGamut.WithAlpha(0d)), new ColorValue.Fixed(inGamut.WithAlpha(1d)), PhysicalAxis.Horizontal)))
                : [])
            + Seq<View>(new TextField(Value.Focused(
                held => Some(oklchMode ? OklchText(held) : Hex(held)),
                (_, typed) => ParseColor(typed, gamut, context.Format.Culture)) with {
                Key = new Key.Named(oklchMode ? "Oklch" : nameof(Hex)).Under(Value.Key),
                Name = oklchMode ? nameof(ColourSpace.Oklch) : nameof(Hex),
            }) {
                Form = ControlForm.Code,
            })
            + (offered.IsEmpty ? [] : Seq<View>(this with { Form = ControlForm.Swatches, Swatches = offered }))) {
            Gap = Gap.Row,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private Seq<View> HsbControls(Unicolour color, Configuration gamut) {
        double hue = Hue(color);
        ColorRamp hues = HueRamp(gamut);
        return [
            new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
                held => new Vector2((float)held.ConvertToConfiguration(gamut).Hsb.S, (float)held.ConvertToConfiguration(gamut).Hsb.B),
                at => held => Colored(gamut, hue, at.X, at.Y, held.Alpha.A)))).Drawn(PlotPlane.Cartesian.Unit, Patched([
                Spread(new ColorValue.Fixed(Css.White), new ColorValue.Fixed(Colored(gamut, hue, 1d, 1d, 1d)), PhysicalAxis.Horizontal),
                Spread(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Rgb, 0d, 0d, 0d, 0d)), new ColorValue.Fixed(Css.Black), PhysicalAxis.Vertical),
            ])) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            },
            Channel(nameof(Hue), Scale.Angle with { Low = 0d, High = double.Tau, Curve = new ScaleCurve.Periodic(double.Tau) },
                held => double.DegreesToRadians(Hue(held.ConvertToConfiguration(gamut))),
                (held, radians) => {
                    Unicolour target = held.ConvertToConfiguration(gamut);
                    return Colored(gamut, double.RadiansToDegrees(radians), target.Hsb.S, target.Hsb.B, target.Alpha.A);
                },
                new Material.Gradient(hues, new GradientShape.Linear(0f))),
        ];
    }

    private Seq<View> OklchControls(Unicolour color, Configuration gamut) {
        double hue = OklchHue(color);
        ColorRamp oklchHues = new ColorRamp.Smooth(Fraction.Partition(6).Map(at =>
            new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, 0.7d, 0.18d, s_turn * (float)at, 1d)), at))) {
            Space = ColourSpace.Oklch,
        };
        return [
            new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
                held => new Vector2((float)double.Clamp(held.Oklch.C / MaxOklchChroma, 0d, 1d), (float)double.Clamp(held.Oklch.L, 0d, 1d)),
                at => held => new Unicolour(gamut, ColourSpace.Oklch, at.Y, at.X * MaxOklchChroma, hue, held.Alpha.A)))).Drawn(PlotPlane.Cartesian.Unit, Patched([
                new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, 0.7d, 0d, hue, 1d)), Fraction.MinValue),
                    new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, 0.7d, MaxOklchChroma, hue, 1d)), Fraction.MaxValue),
                ]) { Space = ColourSpace.Oklch }, new GradientShape.Linear(0f)),
                Spread(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Rgb, 0d, 0d, 0d, 0d)), new ColorValue.Fixed(Css.Black), PhysicalAxis.Vertical),
            ])) with {
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            },
            Channel("Lightness", Scale.Percent,
                static held => double.Clamp(held.Oklch.L, 0d, 1d),
                (held, lightness) => new Unicolour(gamut, ColourSpace.Oklch, lightness, held.Oklch.C, OklchHue(held), held.Alpha.A),
                new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, 0d, color.Oklch.C, hue, 1d)), Fraction.MinValue),
                    new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, 1d, color.Oklch.C, hue, 1d)), Fraction.MaxValue),
                ]) { Space = ColourSpace.Oklch }, new GradientShape.Linear(0f))),
            Channel("Chroma", Scale.Free.Within(0d, MaxOklchChroma),
                static held => double.Clamp(held.Oklch.C, 0d, MaxOklchChroma),
                (held, chroma) => new Unicolour(gamut, ColourSpace.Oklch, held.Oklch.L, chroma, OklchHue(held), held.Alpha.A),
                new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, color.Oklch.L, 0d, hue, 1d)), Fraction.MinValue),
                    new Stop(new ColorValue.Fixed(new Unicolour(gamut, ColourSpace.Oklch, color.Oklch.L, MaxOklchChroma, hue, 1d)), Fraction.MaxValue),
                ]) { Space = ColourSpace.Oklch }, new GradientShape.Linear(0f))),
            Channel(nameof(Hue), Scale.Angle with { Low = 0d, High = double.Tau, Curve = new ScaleCurve.Periodic(double.Tau) },
                static held => double.DegreesToRadians(OklchHue(held)),
                (held, radians) => new Unicolour(gamut, ColourSpace.Oklch, held.Oklch.L, held.Oklch.C, double.RadiansToDegrees(radians), held.Alpha.A),
                new Material.Gradient(oklchHues, new GradientShape.Linear(0f))),
        ];
    }

    private View Wheel(Unicolour color, Configuration gamut) {
        Unicolour inGamut = color.ConvertToConfiguration(gamut);
        return new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
            held => {
                Unicolour target = held.ConvertToConfiguration(gamut);
                return new Vector2((float)(Hue(target) / s_turn), (float)target.Hsb.S);
            },
            at => held => Colored(gamut, at.X * s_turn, at.Y, held.ConvertToConfiguration(gamut).Hsb.B, held.Alpha.A)))).Drawn(PlotPlane.Polar.Unit, Patched([
            new Material.Gradient(HueRamp(gamut), new GradientShape.Sweep(UnitPoint.Center, 0f)),
            new Material.Gradient(new ColorRamp.Smooth([
                new Stop(new ColorValue.Fixed(Colored(gamut, 0d, 0d, inGamut.Hsb.B, 1d)), Fraction.MinValue),
                new Stop(new ColorValue.Fixed(Colored(gamut, 0d, 0d, inGamut.Hsb.B, 0d)), Fraction.MaxValue),
            ]), new GradientShape.Radial(UnitPoint.Center)),
        ])) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = PlotPlane.Polar.Unit.Aspect },
        };
    }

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

    private static ColorRamp HueRamp(Configuration gamut)
        => gamut == Configuration.Default
            ? s_hues
            : new ColorRamp.Smooth(Fraction.Partition(4).Map(at => new Stop(new ColorValue.Fixed(Colored(gamut, s_turn * (float)at, 1d, 1d, 1d)), at))) {
                Space = ColourSpace.Hsb,
            };

    private static bool InGamut(Unicolour color, Configuration gamut)
        => color.ConvertToConfiguration(gamut).Rgb is { R: >= -1e-4d and <= 1.0001d, G: >= -1e-4d and <= 1.0001d, B: >= -1e-4d and <= 1.0001d };

    private static double Hue(Unicolour color) => double.IsNaN(color.Hsb.H) ? 0d : color.Hsb.H;

    private static double OklchHue(Unicolour color) => double.IsNaN(color.Oklch.H) ? 0d : color.Oklch.H;

    private static string Hex(Unicolour color) {
        Unicolour shown = color.MapToRgbGamut();
        return shown.Alpha.A < 1d ? shown.Hex + shown.Alpha.Hex : shown.Hex;
    }

    private static string OklchText(Unicolour color)
        => color.Alpha.A < 1d
            ? string.Create(CultureInfo.InvariantCulture, $"oklch({color.Oklch.L:0.###} {color.Oklch.C:0.###} {OklchHue(color):0.#} / {color.Alpha.A:0.##})")
            : string.Create(CultureInfo.InvariantCulture, $"oklch({color.Oklch.L:0.###} {color.Oklch.C:0.###} {OklchHue(color):0.#})");

    private static string SpokenColor(Unicolour color, Configuration gamut)
        => InGamut(color, gamut) ? Hex(color) : OklchText(color);

    private static Fin<Unicolour> ParseColor(string typed, Configuration gamut, CultureInfo culture) {
        static bool Number(string text, CultureInfo provider, out double value)
            => double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out value)
                || double.TryParse(text, NumberStyles.Float, provider, out value);
        string trimmed = typed.Trim();
        if (trimmed.StartsWith("oklch(", StringComparison.OrdinalIgnoreCase) && trimmed.EndsWith(')')) {
            string inner = trimmed[6..^1].Replace('/', ' ');
            string[] parts = inner.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length is 3 or 4
                && Number(parts[0].TrimEnd('%'), culture, out double lRaw)
                && Number(parts[1], culture, out double c)
                && Number(parts[2].EndsWith("deg", StringComparison.OrdinalIgnoreCase) ? parts[2][..^3] : parts[2], culture, out double h)) {
                double l = parts[0].EndsWith('%') ? lRaw / 100d : lRaw;
                double a = parts.Length is 4 && Number(parts[3].TrimEnd('%'), culture, out double alphaRaw)
                    ? double.Clamp(parts[3].EndsWith('%') ? alphaRaw / 100d : alphaRaw, 0d, 1d)
                    : 1d;
                return new Unicolour(gamut, ColourSpace.Oklch, double.Clamp(l, 0d, 1d), double.Max(0d, c), h, a);
            }
        }

        return Optional(Css.FromName(trimmed)).Match(
            Some: named => named.ConvertToConfiguration(gamut),
            None: () => Try.lift(() => new Unicolour(gamut, trimmed)).Run().MapFail(error => Fault.Of(UIReason.Unreadable, trimmed, inner: error)));
    }

    private static Unicolour Colored(Configuration gamut, double hue, double saturation, double brightness, double alpha)
        => new(gamut, ColourSpace.Hsb, hue, saturation, brightness, alpha);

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
