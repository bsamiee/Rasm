using System.Globalization;
using System.Numerics;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ColorChannels {
    internal const double OklabAxis = 0.4d;
    internal const double LchChroma = 150d;
    internal const double LabAxis = 125d;

    internal static double Turn { get; } = double.RadiansToDegrees(double.Tau);

    private static readonly Scale s_hue = Scale.Angle.Within(0d, double.Tau) with { Curve = new ScaleCurve.Periodic(double.Tau) };

    private readonly Configuration _gamut;
    private readonly (double, double, double) _initial;

    internal ColourSpace Space { get; }
    internal int Hue { get; }
    internal (Seq<(string Name, Scale Scale)> Channels, Seq<int> Sliders, Option<(int X, int Y, bool FlipY)> Plane) Layout { get; }

    internal ColorChannels(ColourSpace space, Unicolour seed) {
        ColourTriplet source = seed.GetTriplet(space);
        (Space, Hue, _gamut, _initial, Layout) = (space, source.HueIndex ?? -1, seed.Configuration, source.Tuple, Describe(space, source.Tuple));
    }

    internal (double, double, double) Read(Unicolour color) {
        Unicolour converted = ColorPicker.In(color, _gamut);
        (double, double, double) held = Space is ColourSpace.Rgb255 ? (converted.Rgb.R * byte.MaxValue, converted.Rgb.G * byte.MaxValue, converted.Rgb.B * byte.MaxValue)
            : converted.GetTriplet(Space).Tuple;
        return Hue >= 0 ? With(held, Hue, double.DegreesToRadians(double.IsFinite(At(held, Hue)) ? At(held, Hue)
            : double.IsFinite(At(_initial, Hue)) ? At(_initial, Hue) : 0d)) : held;
    }

    internal Unicolour Make((double, double, double) point, double alpha)
        => new(_gamut, Space, Hue >= 0 ? With(point, Hue, double.RadiansToDegrees(At(point, Hue))) : point, alpha);

    internal ColorRamp.Smooth Hues((double, double, double) point)
        => ColorPicker.Ramp(Space, Fraction.Partition(7).Map(at => Make(With(With(point, Hue, (float)at * double.Tau), 1,
            Hue is 2 ? Layout.Channels[1].Scale.Limits.High : Space is ColourSpace.Hwb ? 0d : 1d), 1d)));

    internal Seq<Paint> Ground((double, double, double) point, (int X, int Y, bool FlipY) axes) {
        (double low, double high) = Layout.Channels[axes.X].Scale.Limits;
        (double bottom, double top) = Layout.Channels[axes.Y].Scale.Limits;
        double middle = double.Lerp(bottom, top, 0.5d);
        Unicolour Color(double x, double y, double opacity = 1d) => Make(With(With(point, axes.X, x), axes.Y, y), opacity);
        return Space switch {
            ColourSpace.Hwb => [Paint.Effect.Validated("""
                uniform float2 size;
                uniform half4 hue;
                uniform colorFilter decode;
                half4 main(float2 point) {
                    float2 wb = clamp(point / size, 0.0, 1.0);
                    float sum = wb.x + wb.y;
                    float3 rgb = float3(hue.rgb) * max(0.0, 1.0 - sum) + wb.x / max(1.0, sum);
                    return half4(fromLinearSrgb(decode.eval(half4(rgb, 1.0)).rgb), 1.0);
                }
                """, colors: [("hue", new ColorValue.Fixed(Color(low, bottom)))], nativeChildren: [("decode", SkiaColors.ToLinear)]).ThrowIfFail()],
            ColourSpace.Hsb or ColourSpace.Okhsv => [
                ColorPicker.Spread(Color(low, top), Color(high, top), Space),
                ColorPicker.Spread(Css.Black.WithAlpha(0d), Css.Black, angle: 90f),
            ],
            ColourSpace.Oklab or ColourSpace.Lab => [
                ColorPicker.Spread(Color(low, 0d), Color(high, 0d), Space),
                ColorPicker.Spread(Color(0d, top, 0.5d), Color(0d, bottom, 0.5d), Space, 90f),
            ],
            _ => [
                ColorPicker.Spread(Color(low, middle), Color(high, middle), Space),
                new Paint.Gradient(ColorPicker.Ramp(ColourSpace.Oklab, Color(low, top), Color(low, middle, 0d), Color(low, bottom)), new GradientShape.Linear(90f)),
            ],
        };
    }

    internal static double At((double First, double Second, double Third) color, int axis)
        => axis switch { 0 => color.First, 1 => color.Second, _ => color.Third };

    internal static (double, double, double) With((double First, double Second, double Third) color, int axis, double value)
        => axis switch { 0 => (value, color.Second, color.Third), 1 => (color.First, value, color.Third), _ => (color.First, color.Second, value) };

    private static (Seq<(string, Scale)>, Seq<int>, Option<(int, int, bool)>) Describe(ColourSpace space, (double First, double Second, double Third) initial) {
        bool cie = space is ColourSpace.Lab or ColourSpace.Lchab or ColourSpace.Lchuv;
        Scale light = cie ? Scale.Free.Within(0d, 100d) : Scale.Percent;
        return space switch {
            ColourSpace.Hsl or ColourSpace.Okhsl => ([("Hue", s_hue), ("Saturation", Scale.Percent), ("Lightness", light)], [1, 2, 0], Some((1, 2, false))),
            ColourSpace.Hwb => ([("Hue", s_hue), ("Whiteness", Scale.Percent), ("Blackness", Scale.Percent)], [1, 2, 0], Some((1, 2, true))),
            ColourSpace.Hsb or ColourSpace.Okhsv => ([("Hue", s_hue), ("Saturation", Scale.Percent), ("Brightness", Scale.Percent)], [0], Some((1, 2, false))),
            ColourSpace.Oklch or ColourSpace.Oklrch or ColourSpace.Lchab or ColourSpace.Lchuv => (
                [("Lightness", light), ("Chroma", Scale.Free.Within(0d, double.Max(cie ? LchChroma : OklabAxis, Finite(initial.Second)))), ("Hue", s_hue)],
                [0, 1, 2], Some((1, 0, false))),
            ColourSpace.Oklab or ColourSpace.Lab => ([("Lightness", light), ("A", Opponent(initial.Second)), ("B", Opponent(initial.Third))], [0, 1, 2], Some((1, 2, false))),
            _ => ([("Red", Rgb(initial.First)), ("Green", Rgb(initial.Second)), ("Blue", Rgb(initial.Third))], [0, 1, 2], None),
        };

        Scale Rgb(double value) => space is ColourSpace.Rgb255 ? Scale.Count.Within(0d, byte.MaxValue)
            : space is ColourSpace.RgbLinear ? Scale.Free.Within(double.Min(0d, Finite(value)), double.Max(1d, Finite(value))) : Scale.Percent;
        Scale Opponent(double value) {
            double reach = double.Max(cie ? LabAxis : OklabAxis, double.Abs(Finite(value)));
            return Scale.Free.Within(-reach, reach);
        }

        static double Finite(double value) => double.IsFinite(value) ? value : 0d;
    }
}

public sealed record ColorPicker(Bound<Unicolour> Value) : View.Component {
    private static readonly StyleSheet s_channel = StyleSheet.Empty.With(new SliderStyle { Band = AxisRange.Unit });

    public ControlKind Kind { get; init; } = ControlKind.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;
    public GamutMap GamutMapping { get; init; } = GamutMap.OklchChromaReduction;

    public static View Patch(Unicolour color)
        => Patched(new Paint.Solid(new ColorValue.Fixed(color))) with {
            Accessibility = new() { Value = ColorText.Written(color, ColourSpace.Rgb) },
        };

    public override View Build(BuildContext context) {
        Configuration gamut = Gamut.IfNone(context.Theme.Theme.ColorScheme.Gamut);
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Seq<Unicolour> offered = Swatches.IfNone(() => Value.Domain is Domain<Unicolour>.Offered choices ? choices.Items : []);
        Option<Unicolour> current = Value.Value.Map(color => In(color, gamut));
        Option<Unicolour> shown = current || Value.Reference.Map(color => In(color, gamut)) || Value.Default.Map(color => In(color, gamut));
        View patch = current.Map(Patch).IfNone(Bound.Blank) with {
            Behavior = Behavior.None with {
                Lift = Value.Value.Map(static color => Lift.Of(_ => color)),
                Drop = Value.Settable ? Some(Drop.Of<Unicolour>((dropped, _, _) => Value.Write(EditPhase.Commit, In(dropped, gamut)))) : None,
            },
        };
        View face = (current.Exists(static color => !color.IsInRgbGamut) ? patch.WithState(StyleState.Warning) : patch) with {
            Accessibility = new() { Role = Value.Settable ? AccessibilityRole.PopUpButton : AccessibilityRole.Status },
        };
        View drawn = Kind.SwitchPartially(
            (Editor: this, Shown: shown, Face: face, Offered: offered, Culture: culture),
            @default: static (held, _) => held.Shown.Filter(_ => held.Editor.Value.Settable)
                .Map<View>(color => new Opening(held.Face, () => held.Editor.Picker(color, held.Offered, held.Culture))).IfNone(held.Face),
            wheel: static held => held.Shown.Map(color => {
                View wheel = held.Editor.Wheel(color);
                return held.Editor.Value.Settable ? new Opening(wheel, () => held.Editor.Picker(color, held.Offered, held.Culture)) { Trigger = new Trigger.Secondary() } : wheel;
            }).IfNone(held.Face),
            swatches: static held => held.Editor.Choices(held.Offered));
        return (drawn with {
            Accessibility = drawn.Accessibility with { Value = current.Map(color => ColorText.Written(color, ActiveSpace(color))) },
            BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill },
        }).Showing(Value);
    }

    // --- [PAINTS]

    internal static View Patched(params Seq<Paint> fills)
        => new Layers {
            Style = new(StyleRole.Field) { Rules = new([(StyleRole.Field, new ViewStyle { Fills = fills })]) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    internal static Unicolour In(Unicolour color, Configuration gamut)
        => color.Configuration == gamut ? color : color.ConvertToConfiguration(gamut);

    internal static ColorRamp.Smooth Ramp(ColourSpace space, params Seq<Unicolour> colors)
        => new(colors.Zip(Fraction.Partition(colors.Count), static (color, at) => new RampStop(color, at))) { Space = space };

    internal static Paint.Gradient Spread(Unicolour from, Unicolour to, ColourSpace space = ColourSpace.Rgb, float angle = 0f)
        => new(Ramp(space, from, to), new GradientShape.Linear(angle));

    // --- [PICKER]

    internal Flex Picker(Unicolour color, Seq<Unicolour> offered, CultureInfo culture) {
        ColourSpace space = ActiveSpace(color);
        ColorChannels model = new(space, color);
        (double, double, double) initial = model.Read(color);
        (Seq<(string Name, Scale Scale)> channels, Seq<int> sliders, Option<(int X, int Y, bool FlipY)> plane) = model.Layout;
        Seq<View> rows = sliders.Map<View>(index => {
            (string name, Scale scale) = channels[index];
            bool hue = model.Hue == index;
            Unicolour At(double channel) => model.Make(ColorChannels.With(initial, index, channel), 1d);
            Paint ground = hue ? new Paint.Gradient(model.Hues(initial), new GradientShape.Linear(0f))
                : space is ColourSpace.Hsl or ColourSpace.Okhsl && index is 2
                    ? new Paint.Gradient(Ramp(space, At(scale.Limits.Low), At((float)Fraction.Half), At(scale.Limits.High)), new GradientShape.Linear(0f))
                    : Spread(At(scale.Limits.Low), At(scale.Limits.High), space is ColourSpace.Rgb255 ? ColourSpace.Rgb : space);
            return Channel(name, scale,
                held => ColorChannels.At(model.Read(held), index),
                (held, channel) => model.Make(ColorChannels.With(model.Read(held), index, channel), held.Alpha.A), ground);
        });

        return new Flex(PhysicalAxis.Vertical, [
            .. plane.Map<View>(axes => Plane(model, ControlKind.Pad, axes, model.Ground(initial, axes))).ToSeq(),
            .. rows,
            .. color.IsInRgbGamut ? [] : Seq<View>(Mapping(color, culture)),
            .. Alpha ? Seq<View>(Channel(nameof(Alpha), Scale.Percent, static held => held.Alpha.A,
                (held, alpha) => In(held, color.Configuration).WithAlpha(alpha), Spread(color.WithAlpha(0d), color.WithAlpha(1d)))) : [],
            TextField.Projected(Value with { Key = new Key.Named(nameof(TextField)).Under(Value.Key) },
                held => ColorText.Written(held, space), (_, typed) => ColorText.Read(typed, color.Configuration, culture)),
            .. offered.IsEmpty ? [] : Seq<View>(Choices(offered)),
        ]) { Gap = Gap.Row, Width = Sizing.Fill };

        Slider<double> Channel(string key, Scale scale, Func<Unicolour, double> read, Func<Unicolour, double, Fin<Unicolour>> write, Paint ground)
            => new(Value.Focused(held => Some(read(held)), write, new Domain<double>.Measured(scale)) with {
                Key = new Key.Named(key).Under(Value.Key),
                Name = Readout.Words.Write(culture, $"Color.{key}"),
            }) {
                Behind = [Patched(ground)],
                Style = ElementStyle.None with { Rules = s_channel },
            };
    }

    private ChoiceField<Unicolour> Choices(Seq<Unicolour> offered)
        => new(Value) {
            Kind = ControlKind.Swatches,
            Offered = offered,
            Face = static color => new Item<Unicolour>(ColorText.Written(color, ColourSpace.Rgb)).Styled(picture: new ItemPicture.Drawn(Patch(color))),
        };

    private Pad<UnitPoint> Plane(ColorChannels model, ControlKind kind, (int X, int Y, bool FlipY) axes, Seq<Paint> ground) {
        Scale x = model.Layout.Channels[axes.X].Scale;
        Scale y = model.Layout.Channels[axes.Y].Scale;
        return new(Value.Focused(held => Some(Point(model.Read(held))), (held, at) => {
            (double, double, double) current = model.Read(held);
            UnitPoint shown = Point(current);
            (double, double, double) across = at.X == shown.X ? current : ColorChannels.With(current, axes.X, x.AtShare((float)at.X));
            return at == shown ? held
                : model.Make(at.Y == shown.Y ? across : ColorChannels.With(across, axes.Y, y.AtShare((float)(axes.FlipY ? at.Y.Complement : at.Y))), held.Alpha.A);
        }) with { Key = new Key.Named(nameof(Plane)).Under(Value.Key) }) {
            Kind = kind,
            Behind = [Patched(ground)],
            Detents = Some<Seq<Vector2>>(kind == ControlKind.Sphere ? [Vector2.Zero] : []),
            SpokenValue = Value.Value.Map(held => ColorText.Written(held, model.Space)),
        };

        UnitPoint Point((double, double, double) color) {
            Fraction height = y.Share(ColorChannels.At(color, axes.Y));
            return new UnitPoint(x.Share(ColorChannels.At(color, axes.X)), axes.FlipY ? height.Complement : height);
        }
    }

    private Pad<UnitPoint> Wheel(Unicolour color) {
        ColourSpace active = ActiveSpace(color);
        ColorChannels model = new(active is not ColourSpace.Hwb && color.GetTriplet(active).HueIndex is not null ? active : ColourSpace.Hsb, color);
        (double, double, double) coord = model.Read(color);
        Unicolour neutral = model.Make(ColorChannels.With(coord, 1, 0d), 1d);
        return Plane(model, ControlKind.Sphere, (model.Hue, 1, false), [
            new Paint.Gradient(model.Hues(coord), new GradientShape.Sweep(UnitPoint.Center, 0f) { Span = (float)-ColorChannels.Turn }),
            new Paint.Gradient(Ramp(ColourSpace.Rgb, neutral, neutral.WithAlpha(0d)), new GradientShape.Radial(UnitPoint.Center)) {
                UnitTransform = Matrix3x2.CreateScale(float.Sqrt(0.5f), UnitPoint.Center.Vector),
            },
        ]);
    }

    private Flex Mapping(Unicolour color, CultureInfo culture) {
        Unicolour mapped = color.MapToRgbGamut(GamutMapping);
        string label = ColorText.Written(mapped, ColourSpace.Rgb);
        return new(PhysicalAxis.Horizontal,
            new Layers { Style = new(StyleRole.Status) { States = [StyleState.Warning] } },
            new Text(ColorText.Written(color, ColourSpace.Oklch)) { Role = TypeRole.Note, MaxLines = 1, Width = Sizing.Fill },
            Buttons.Pressable([new Text(label) { Role = TypeRole.Code, VerticalAlignment = Fraction.Half }], Value.Settable
                ? Some<Interaction>(new Interaction.Press(_ => Value.Edited(new Edit<Unicolour>(EditPhase.Commit, held => In(held, color.Configuration).MapToRgbGamut(GamutMapping)))))
                : None, new AccessibilityProperties { Label = Readout.Words.Write(culture, "Color.MapGamut", ("color", label)) }) with {
                Key = new Key.Named(nameof(GamutMapping)).Under(Value.Key),
            }) { Align = UnitPoint.Center, Width = Sizing.Fill };
    }

    private ColourSpace ActiveSpace(Unicolour color)
        => (Space, color.IsInRgbGamut) switch {
            (ColourSpace.RgbLinear or ColourSpace.Oklch or ColourSpace.Oklrch or ColourSpace.Lchab or ColourSpace.Lchuv or ColourSpace.Oklab or ColourSpace.Lab, _)
                or (ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Okhsv or ColourSpace.Okhsl or ColourSpace.Hwb or ColourSpace.Rgb or ColourSpace.Rgb255, true) => Space,
            (_, var held) => held ? ColourSpace.Hsb : ColourSpace.Oklch,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorText {
    private sealed record Channel(double Whole, double Low = double.NegativeInfinity, double High = double.PositiveInfinity) {
        internal bool Turns { get; init; }
    }

    private sealed record ColorFunction(ColourSpace Space, Channel First, Channel Second, Channel Third) {
        internal Configuration Gamut { get; init; } = Configuration.Default;
    }

    private static readonly Channel s_hue = new(1d) { Turns = true };
    private static readonly Channel s_unit = new(1d, 0d, 1d);
    private static readonly Channel s_hundred = new(100d, 0d, 100d);
    private static readonly Channel s_byte = new(byte.MaxValue, 0d, byte.MaxValue);
    private static readonly Channel s_free = new(1d);
    private static readonly Configuration s_d50 = new(xyzConfig: XyzConfiguration.D50);
    private static readonly ColorFunction s_srgb = new(ColourSpace.Rgb, s_free, s_free, s_free);
    private static readonly ColorFunction s_xyz = new(ColourSpace.Xyz, s_free, s_free, s_free);
    private static readonly ColorFunction s_rgb = new(ColourSpace.Rgb255, s_byte, s_byte, s_byte);
    private static readonly ColorFunction s_hsl = new(ColourSpace.Hsl, s_hue, s_unit, s_unit);
    private static readonly ColorFunction s_hsb = new(ColourSpace.Hsb, s_hue, s_unit, s_unit);

    private static readonly HashMap<EqStringOrdinalIgnoreCase, string, ColorFunction> s_functions = [
        ("RGB", s_rgb), ("RGBA", s_rgb), ("HSL", s_hsl), ("HSLA", s_hsl), ("HSB", s_hsb), ("HSV", s_hsb),
        ("HWB", new ColorFunction(ColourSpace.Hwb, s_hue, s_unit, s_unit)),
        ("OKLAB", new ColorFunction(ColourSpace.Oklab, s_unit, new Channel(ColorChannels.OklabAxis), new Channel(ColorChannels.OklabAxis))),
        ("OKLCH", new ColorFunction(ColourSpace.Oklch, s_unit, new Channel(ColorChannels.OklabAxis, 0d), s_hue)),
        ("LAB", new ColorFunction(ColourSpace.Lab, s_hundred, new Channel(ColorChannels.LabAxis), new Channel(ColorChannels.LabAxis)) { Gamut = s_d50 }),
        ("LCH", new ColorFunction(ColourSpace.Lchab, s_hundred, new Channel(ColorChannels.LchChroma, 0d), s_hue) { Gamut = s_d50 }),
    ];

    private static readonly HashMap<EqStringOrdinalIgnoreCase, string, ColorFunction> s_profiles = [
        ("SRGB", s_srgb), ("SRGB-LINEAR", new ColorFunction(ColourSpace.RgbLinear, s_free, s_free, s_free)),
        ("DISPLAY-P3", s_srgb with { Gamut = new Configuration(RgbConfiguration.DisplayP3) }), ("A98-RGB", s_srgb with { Gamut = new Configuration(RgbConfiguration.A98) }),
        ("PROPHOTO-RGB", s_srgb with { Gamut = new Configuration(RgbConfiguration.ProPhoto) }), ("REC2020", s_srgb with { Gamut = new Configuration(RgbConfiguration.Rec2020) }),
        ("XYZ", s_xyz), ("XYZ-D65", s_xyz), ("XYZ-D50", s_xyz with { Gamut = s_d50 }),
    ];

    internal static string Written(Unicolour color, ColourSpace space) {
        (ColourSpace syntax, string name) = space switch {
            ColourSpace.Oklch or ColourSpace.Oklrch => (ColourSpace.Oklch, "oklch"),
            ColourSpace.Oklab => (ColourSpace.Oklab, "oklab"),
            ColourSpace.Hsl or ColourSpace.Okhsl => (ColourSpace.Hsl, "hsl"),
            ColourSpace.Hwb => (ColourSpace.Hwb, "hwb"),
            ColourSpace.Lchab or ColourSpace.Lchuv => (ColourSpace.Lchab, "lch"),
            ColourSpace.Lab => (ColourSpace.Lab, "lab"),
            ColourSpace.RgbLinear => (ColourSpace.RgbLinear, "color"),
            _ => (ColourSpace.Rgb, "rgb"),
        };
        Unicolour srgb = ColorPicker.In(color, syntax is ColourSpace.Lab or ColourSpace.Lchab ? s_d50 : Configuration.Default);
        Alpha alpha = srgb.Alpha.Clipped;
        return (syntax, srgb.IsInRgbGamut) switch {
            (ColourSpace.Rgb, true) when srgb.Rgb255 is var bytes && alpha.A == (double)alpha.A255 / byte.MaxValue
                && srgb.Rgb.Tuple == (bytes.First / byte.MaxValue, bytes.Second / byte.MaxValue, bytes.Third / byte.MaxValue)
                => alpha.A < 1d ? srgb.Hex + alpha.Hex : srgb.Hex,
            (ColourSpace.Rgb or ColourSpace.Hsl or ColourSpace.Hwb, false) => Format(srgb, ColourSpace.RgbLinear, "color", alpha.A),
            (ColourSpace.Oklch or ColourSpace.Oklab, _) when srgb.Oklab.L is < 0d or > 1d => Format(srgb, ColourSpace.RgbLinear, "color", alpha.A),
            _ => Format(srgb, syntax, name, alpha.A),
        };
    }

    internal static Fin<Unicolour> Read(string typed, Configuration gamut, CultureInfo culture) {
        string input = typed.Trim();
        int open = input.IndexOf('(', StringComparison.Ordinal);
        return (open > 0 && input.EndsWith(')')
            ? Function(input[..open].Trim(), QuantityFormat.DecimalDigits(input[(open + 1)..^1]), culture).ToFin(Fault.Of(SkiaReason.Unreadable, input))
            : Optional(Css.FromName(input)).Match(
                Some: static named => named,
                None: () => Try.lift(() => new Unicolour(Expanded(input))).Run().MapFail(error => Fault.Of(SkiaReason.Unreadable, input, inner: error))))
            .Map(color => ColorPicker.In(color, gamut));
    }

    private static string Format(Unicolour color, ColourSpace space, string name, double alpha) {
        (double first, double second, double third) = color.GetTriplet(space);
        static double Shown(double value) => double.IsFinite(value) ? value : 0d;
        string body = space switch {
            ColourSpace.Hsl or ColourSpace.Hwb => string.Create(CultureInfo.InvariantCulture, $"{Shown(first):R} {second * 100d:R}% {third * 100d:R}%"),
            ColourSpace.Rgb => string.Create(CultureInfo.InvariantCulture, $"{first * byte.MaxValue:R} {second * byte.MaxValue:R} {third * byte.MaxValue:R}"),
            ColourSpace.RgbLinear => string.Create(CultureInfo.InvariantCulture, $"srgb-linear {first:R} {second:R} {third:R}"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{Shown(first):R} {Shown(second):R} {Shown(third):R}"),
        };
        return alpha < 1d ? string.Create(CultureInfo.InvariantCulture, $"{name}({body} / {alpha:R})") : $"{name}({body})";
    }

    private static string Expanded(string raw)
        => (raw.StartsWith('#') ? raw[1..] : raw) is { Length: 3 or 4 } digits && digits.All(char.IsAsciiHexDigit)
            ? string.Concat(digits.SelectMany(static digit => new string(digit, 2))) : raw;

    private static Option<Unicolour> Function(string name, string body, CultureInfo culture) {
        return body.Split('/').Select(static side => side.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).ToArray() switch {
            [var numbers] => Made([.. numbers, "1"]) || (body.Split(',', StringSplitOptions.TrimEntries) switch {
                [_, _, _] and var opaque => Made([.. opaque, "1"]),
                [_, _, _, _] and var faded => Made(faded),
                _ => None,
            }),
            [var numbers, [var opacity]] => Made([.. numbers, opacity]),
            _ => None,
        };

        Option<Unicolour> Made(string[] tokens)
            => tokens switch {
                [var profile, var x, var y, var z, var opacity] when string.Equals(name, "color", StringComparison.OrdinalIgnoreCase)
                    => s_profiles.Find(profile).Bind(function => Colored(function, x, y, z, opacity)),
                [var x, var y, var z, var opacity] => s_functions.Find(name).Bind(function => Colored(function, x, y, z, opacity)),
                _ => None,
            };

        Option<Unicolour> Colored(ColorFunction function, string x, string y, string z, string alpha)
            => from first in Read(function.First, x)
               from second in Read(function.Second, y)
               from third in Read(function.Third, z)
               from opacity in Read(s_unit, alpha)
               select new Unicolour(function.Gamut, function.Space, first, second, third, opacity);

        Option<double> Read(Channel channel, string token)
            => (channel.Turns, token.ToUpperInvariant()) switch {
                (true, [.. var amount, 'T', 'U', 'R', 'N']) => Number(amount).Map(static value => value * ColorChannels.Turn),
                (true, [.. var amount, 'G', 'R', 'A', 'D']) => Number(amount).Map(static value => value * (ColorChannels.Turn / 400d)),
                (true, [.. var amount, 'R', 'A', 'D']) => Number(amount).Map(double.RadiansToDegrees),
                (true, [.. var amount, 'D', 'E', 'G']) => Number(amount),
                (true, _) => Number(token),
                (false, [.. var amount, '%']) => Number(amount).Map(value => double.Clamp(value * (channel.Whole / 100d), channel.Low, channel.High)),
                (false, _) => Number(token).Map(value => double.Clamp(value, channel.Low, channel.High)),
            };

        Option<double> Number(string token)
            => string.Equals(token, "none", StringComparison.OrdinalIgnoreCase) ? Some(0d)
                : (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) || double.TryParse(token, NumberStyles.Float, culture, out value))
                    && double.IsFinite(value) ? Some(value) : None;
    }
}
