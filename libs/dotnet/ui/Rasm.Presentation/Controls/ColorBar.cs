using System.Globalization;
using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Presentation.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorBar(Bound<Unicolour> Value) : View.Component {
    private const double MaxOklchChroma = 0.4d;
    private static readonly double s_turn = double.RadiansToDegrees(double.Tau);
    private static readonly ColorRamp.Smooth s_hues = Hues(Configuration.Default, ColourSpace.Hsb);

    public ControlForm Form { get; init; } = ControlForm.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;

    // --- [DRAWING]

    public static View Patch(Unicolour color)
        => Patched(new Material.Solid(new ColorValue.Fixed(color))) with { Spoken = Accessible.Derived with { Value = new AccessValue.Text(Hex(color)) } };

    public override View Drawn(Context context) {
        Configuration gamut = Gamut.IfNone(context.Theme.Theme.Palette.Gamut);
        Seq<Unicolour> offered = Swatches.IfNone(() => Value.Domain switch {
            Domain<Unicolour>.Offered { Items: var items } => items,
            Domain<Unicolour>.Any or Domain<Unicolour>.Measured or Domain<Unicolour>.Text or Domain<Unicolour>.File => [],
        });
        Option<Unicolour> current = Value.Value.Map(color => color.ConvertToConfiguration(gamut));
        Option<Unicolour> shown = current || Value.Default.Map(color => color.ConvertToConfiguration(gamut));
        View patch = current.Map(Patch).IfNone(Bound.Blank);
        View face = (current.Exists(static color => !color.IsInRgbGamut) ? patch.WithState(StyleState.Warning) : patch) with {
            Behavior = Behavior.None with {
                Lift = Value.Value.Map(color => Lift.Of(_ => new Transfer.Color(color))),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Color>((dropped, _, _) => Value.Write(EditPhase.Commit, dropped.Value))) : None,
            },
        };
        View drawn = Form.SwitchPartially(
            (Bar: this, Shown: shown, Face: face, Offered: offered, context.Format.Culture),
            @default: static (held, _) => held.Shown.Filter(_ => held.Bar.Value.Settable).Map<View>(color =>
                new Opening(held.Face, new Lazy<View>(() => held.Bar.Picker(color, held.Offered, held.Culture)))).IfNone(held.Face),
            wheel: static held => held.Shown.Map(held.Bar.Wheel).IfNone(held.Face),
            swatches: static held => new Choice<Unicolour>(new Chosen<Unicolour>.One(held.Bar.Value)) {
                Offered = held.Offered,
                Face = static color => new Item<Unicolour>(Hex(color)) { Picture = new ItemPicture.Drawn(Patch(color)) },
            });
        return Reading.Marked(drawn with {
            Spoken = drawn.Spoken with { Value = current.Map<AccessValue>(static color => new AccessValue.Text(color.IsInRgbGamut ? Hex(color) : OklchText(color))) },
            BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill },
        }, Value);
    }

    internal static View Patched(params Seq<Material> fills)
        => new Layers {
            Style = new(StyleRole.Field) { Rules = new([(StyleRole.Field, new ViewStyle { Fills = fills })]) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    private Flex Picker(Unicolour color, Seq<Unicolour> offered, CultureInfo culture) {
        Configuration gamut = color.Configuration;
        bool perceptual = Space is ColourSpace.Oklch || !color.IsInRgbGamut;
        string notation = perceptual ? nameof(ColourSpace.Oklch) : nameof(Hex);
        double hue = Hue(perceptual ? color.Oklch.H : color.Hsb.H);
        double chroma = perceptual ? double.Max(MaxOklchChroma, color.Oklch.C) : MaxOklchChroma;
        Lens<Unicolour, Vector2> pad = Lens<Unicolour, Vector2>.New(
            held => {
                Unicolour target = held.ConvertToConfiguration(gamut);
                return perceptual
                    ? Vector2.Clamp(new Vector2((float)(target.Oklch.C / chroma), (float)target.Oklch.L), Vector2.Zero, Vector2.One)
                    : new Vector2((float)target.Hsb.S, (float)target.Hsb.B);
            },
            at => held => perceptual
                ? new Unicolour(gamut, ColourSpace.Oklch, at.Y, at.X * chroma, hue, held.Alpha.A)
                : new Unicolour(gamut, ColourSpace.Hsb, hue, at.X, at.Y, held.Alpha.A));
        Material spectrum = perceptual
            ? Spread(Perceptual(0.7d, 0d), Perceptual(0.7d, chroma), ColourSpace.Oklch)
            : Spread(Css.White, new Unicolour(gamut, ColourSpace.Hsb, hue, 1d, 1d));
        View plane = new Part.Drag<Unicolour>(Value, Grips.Fixed(pad)).Drawn(PlotPlane.Cartesian.Unit,
            Patched(spectrum, Spread(Css.Black.WithAlpha(0d), Css.Black, angle: (float)(s_turn / 4d)))) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
        };
        Seq<View> channels = perceptual ? [
            Channel("Lightness", Scale.Percent, static held => double.Clamp(held.Oklch.L, 0d, 1d),
                (held, lightness) => new Unicolour(gamut, ColourSpace.Oklch, lightness, held.Oklch.C, Hue(held.Oklch.H), held.Alpha.A),
                Spread(Perceptual(0d, color.Oklch.C), Perceptual(1d, color.Oklch.C), ColourSpace.Oklch)),
            Channel("Chroma", Scale.Free.Within(0d, chroma), held => double.Clamp(held.Oklch.C, 0d, chroma),
                (held, value) => new Unicolour(gamut, ColourSpace.Oklch, held.Oklch.L, value, Hue(held.Oklch.H), held.Alpha.A),
                Spread(Perceptual(color.Oklch.L, 0d), Perceptual(color.Oklch.L, chroma), ColourSpace.Oklch)),
        ] : [];
        return new Flex(PhysicalAxis.Vertical, [
            plane,
            .. channels,
            Channel(nameof(Hue), Scale.Angle with { Low = 0d, High = double.Tau, Curve = new ScaleCurve.Periodic(double.Tau) },
                held => double.DegreesToRadians(Hue(perceptual ? held.Oklch.H : held.ConvertToConfiguration(gamut).Hsb.H)),
                (held, radians) => {
                    Unicolour target = held.ConvertToConfiguration(gamut);
                    double degrees = double.RadiansToDegrees(radians);
                    return perceptual
                        ? new Unicolour(gamut, ColourSpace.Oklch, target.Oklch.L, target.Oklch.C, degrees, target.Alpha.A)
                        : new Unicolour(gamut, ColourSpace.Hsb, degrees, target.Hsb.S, target.Hsb.B, target.Alpha.A);
                }, new Material.Gradient(HueRamp(gamut, perceptual ? ColourSpace.Oklch : ColourSpace.Hsb), new GradientShape.Linear(0f))),
            .. color.IsInRgbGamut ? [] : Seq<View>(Mapping(color)),
            .. Alpha ? Seq<View>(Channel(nameof(Alpha), Scale.Percent, static held => held.Alpha.A,
                (held, alpha) => held.ConvertToConfiguration(gamut).WithAlpha(alpha), Spread(color.WithAlpha(0d), color.WithAlpha(1d)))) : [],
            new TextField(Value.Focused(
                held => Some(perceptual ? OklchText(held) : Hex(held.ConvertToConfiguration(gamut))),
                (_, typed) => ParseColor(typed, gamut, culture)) with {
                Key = new Key.Named(notation).Under(Value.Key),
                Name = notation,
            }) { Form = ControlForm.Code },
            .. offered.IsEmpty ? [] : Seq<View>(this with { Form = ControlForm.Swatches, Swatches = offered }),
        ]) {
            Gap = Gap.Row,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };

        Unicolour Perceptual(double lightness, double amount) => new(gamut, ColourSpace.Oklch, lightness, amount, hue);
    }

    private Flex Mapping(Unicolour color) {
        Unicolour mapped = color.MapToRgbGamut();
        string label = Hex(mapped);
        return new(PhysicalAxis.Horizontal,
            new Layers { Style = new(StyleRole.Status) { States = [StyleState.Warning] } },
            new Text(OklchText(color)) { Role = TypeRole.Note, MaxLines = 1, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            new Layers(new Text(label) { Role = TypeRole.Code, VerticalAlignment = Fraction.Half }) {
                Key = new Key.Named("MapGamut").Under(Value.Key),
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = new Part.Press(_ => Value.Write(EditPhase.Commit, mapped)) },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = label },
            }) {
            Align = UnitPoint.Center,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private View Wheel(Unicolour color) {
        Configuration gamut = color.Configuration;
        Unicolour neutral = new(gamut, ColourSpace.Hsb, 0d, 0d, color.Hsb.B);
        return new Part.Drag<Unicolour>(Value, Grips.Fixed(Lens<Unicolour, Vector2>.New(
            held => {
                Unicolour target = held.ConvertToConfiguration(gamut);
                return new Vector2((float)(Hue(target.Hsb.H) / s_turn), (float)target.Hsb.S);
            },
            at => held => new Unicolour(gamut, ColourSpace.Hsb, at.X * s_turn, at.Y, held.ConvertToConfiguration(gamut).Hsb.B, held.Alpha.A)))).Drawn(PlotPlane.Polar.Unit, Patched(
            new Material.Gradient(HueRamp(gamut, ColourSpace.Hsb), new GradientShape.Sweep(UnitPoint.Center, 0f)),
            new Material.Gradient(Ramp(neutral, neutral.WithAlpha(0d)), new GradientShape.Radial(UnitPoint.Center)))) with {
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
            Behind = [Patched(ground)],
        };

    // --- [VALUES]

    private static ColorRamp.Smooth HueRamp(Configuration gamut, ColourSpace space)
        => space is ColourSpace.Hsb && gamut == Configuration.Default ? s_hues : Hues(gamut, space);

    private static ColorRamp.Smooth Hues(Configuration gamut, ColourSpace space)
        => new(Fraction.Partition(space is ColourSpace.Hsb ? 4 : 6).Map(at => new Stop(new ColorValue.Fixed(space is ColourSpace.Hsb
            ? new Unicolour(gamut, space, s_turn * (float)at, 1d, 1d)
            : new Unicolour(gamut, space, 0.7d, 0.18d, s_turn * (float)at)), at))) { Space = space };

    private static ColorRamp.Smooth Ramp(Unicolour from, Unicolour to)
        => new([new Stop(new ColorValue.Fixed(from), Fraction.MinValue), new Stop(new ColorValue.Fixed(to), Fraction.MaxValue)]);

    private static Material.Gradient Spread(Unicolour from, Unicolour to, ColourSpace space = ColourSpace.Rgb, float angle = 0f)
        => new(Ramp(from, to) with { Space = space }, new GradientShape.Linear(angle));

    private static double Hue(double degrees) => double.IsNaN(degrees) ? 0d : degrees;

    private static string Hex(Unicolour color) {
        Unicolour shown = color.IsInRgbGamut ? color : color.MapToRgbGamut();
        return shown.Alpha.A < 1d ? shown.Hex + shown.Alpha.Hex : shown.Hex;
    }

    private static string OklchText(Unicolour color) {
        string channels = string.Create(CultureInfo.InvariantCulture, $"oklch({color.Oklch.L:0.###} {color.Oklch.C:0.###} {Hue(color.Oklch.H):0.#}");
        return color.Alpha.A < 1d ? string.Create(CultureInfo.InvariantCulture, $"{channels} / {color.Alpha.A:0.##})") : channels + ')';
    }

    private static Fin<Unicolour> ParseColor(string typed, Configuration gamut, CultureInfo culture) {
        string input = typed.Trim();
        return input.StartsWith("oklch(", StringComparison.OrdinalIgnoreCase) && input.EndsWith(')')
            ? input[6..^1].Replace('/', ' ').Split(' ', StringSplitOptions.RemoveEmptyEntries) switch {
                [var lightness, var chroma, var hue, .. var alpha] when alpha.Length <= 1
                    => (from l in Share(lightness)
                        from c in Number(chroma)
                        from h in Number(hue.EndsWith("deg", StringComparison.OrdinalIgnoreCase) ? hue[..^3] : hue)
                        from a in alpha is [var opacity] ? Share(opacity) : Some(1d)
                        select new Unicolour(gamut, ColourSpace.Oklch, l, double.Max(0d, c), h, a)).ToFin(Fault.Of(PresentationReason.Unreadable, input)),
                _ => Fault.Of(PresentationReason.Unreadable, input),
            }
            : Optional(Css.FromName(input)).Match(
                Some: named => named.ConvertToConfiguration(gamut),
                None: () => Try.lift(() => new Unicolour(gamut, input)).Run().MapFail(error => Fault.Of(PresentationReason.Unreadable, input, inner: error)));

        Option<double> Share(string text) => (text.EndsWith('%') ? Number(text[..^1]).Map(static value => value / 100d) : Number(text)).Map(static value => double.Clamp(value, 0d, 1d));

        Option<double> Number(string text)
            => (double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) || double.TryParse(text, NumberStyles.Float, culture, out value))
                && double.IsFinite(value) ? Some(value) : None;
    }
}

public sealed record RampBar(Bound<ColorRamp> Value) : View.Component {
    public Option<Bound<Selection>> Chosen { get; init; }
    public Seq<(string Name, ColorRamp Value)> Presets { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Seq<(string Name, ColorRamp Value)> offered = toSeq((Presets + Value.Domain switch {
            Domain<ColorRamp>.Offered { Items: var items } => items.Map(static ramp => (Item.Named(unit, ramp).Name, Value: ramp)),
            Domain<ColorRamp>.Any or Domain<ColorRamp>.Measured or Domain<ColorRamp>.Text or Domain<ColorRamp>.File => [],
        }).DistinctBy(static preset => preset.Value)).Strict();
        HashMap<ColorRamp, string> names = toHashMap(offered.Map(static preset => (preset.Value, preset.Name)));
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
            }));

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

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Mark> graph = Value.Value.Map(Graphed);
        View drawn = Form == ControlForm.Pad
            ? Editor()
            : new Opening(graph.Map<View>(mark => new Plotted(Plane, new Pinned(Plane.Center, mark)) {
                Style = new(StyleRole.Field) { States = Value.Marks },
            }).IfNone(Bound.Blank), new Lazy<View>(Editor));
        return Reading.Marked(drawn with { BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill } }, Value);

        View Editor() => graph.Map(mark => new Part.Drag<ToneCurve>(Value, Grips.Curve) { Chosen = Chosen }.Drawn(Plane, Behind
            + Underlay.Map<View>(underlay => new Mark(new Figure.Curve(Plane.X.Domain, underlay) { Fill = new Floor.Baseline(Plane.Y.Domain.From) }) { Style = new(StyleRole.Trace) }).ToSeq()
            + toSeq(PhysicalAxis.Items).Map<View>(static along => new Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) })
            + (Plane.X == Plane.Y ? Seq<View>(new Mark(new Figure.Path([new Vector2(Plane.X.Domain.From), new Vector2(Plane.X.Domain.To)])) { Style = new(StyleRole.GridFine) }) : [])
            + References.Map<View>(reference => new Mark(new Figure.Graph(Plane.X.Domain, input => (float)reference(input))) { Style = new(StyleRole.Trace) })
            + Seq<View>(mark))).IfNone(Bound.Blank) with {
            Style = new(StyleRole.Well) { States = Value.Marks },
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        };
    }

    private Mark Graphed(ToneCurve curve) {
        Func<double, double> fitted = Fit(curve);
        return new Mark(new Figure.Graph(Plane.X.Domain, input => (float)fitted(input))) { Style = new(StyleRole.Series) { Series = Style.Series } };
    }
}
