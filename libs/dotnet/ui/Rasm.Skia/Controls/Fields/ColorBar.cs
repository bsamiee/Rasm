using System.Globalization;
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
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls.Fields;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorBar(Bound<Unicolour> Value) : View.Component {
    public ControlForm Form { get; init; } = ControlForm.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public GamutMap GamutMapping { get; init; } = GamutMap.OklchChromaReduction;

    // --- [DRAWING]

    public static View Patch(Unicolour color)
        => Patched(new Material.Solid(new ColorValue.Fixed(color))) with {
            Spoken = Accessible.Derived with { Value = new AccessValue.Text(ColorText.Written(color, ColourSpace.Rgb)) },
        };

    public override View Drawn(Context context) {
        Configuration gamut = Gamut.IfNone(context.Theme.Theme.Palette.Gamut);
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Seq<Unicolour> offered = Swatches.IfNone(() => Value.Domain is Domain<Unicolour>.Offered choices ? choices.Items : []);
        Option<Unicolour> current = Value.Value.Map(color => In(color, gamut));
        Option<Unicolour> shown = current || Value.Reference.Map(color => In(color, gamut)) || Value.Default.Map(color => In(color, gamut));
        View patch = current.Map(Patch).IfNone(Bound.Blank) with {
            Behavior = Behavior.None with {
                Lift = Value.Value.Map(static color => Lift.Of(_ => new Transfer.Color(color))),
                Drop = Value.Settable ? Some(Drop.Of<Transfer.Color>((drop, _, _) => Value.Write(EditPhase.Commit, In(drop.Value, gamut)))) : None,
            },
        };
        View face = (current.Exists(static color => !color.IsInRgbGamut) ? patch.WithState(StyleState.Warning) : patch) with {
            Spoken = Accessible.Derived with { Role = Value.Settable ? AccessRole.PopUpButton : AccessRole.Status },
        };
        View drawn = Form.SwitchPartially(
            (Bar: this, Shown: shown, Face: face, Offered: offered, Culture: culture),
            @default: static (held, _) => held.Shown.Filter(_ => held.Bar.Value.Settable)
                .Map<View>(color => new Opening(held.Face, () => held.Bar.Picker(color, held.Offered, held.Culture))).IfNone(held.Face),
            wheel: static held => held.Shown.Map(color => {
                View wheel = held.Bar.Wheel(color);
                return held.Bar.Value.Settable ? new Opening(wheel, () => held.Bar.Picker(color, held.Offered, held.Culture)) { Trigger = new Trigger.Secondary() } : wheel;
            }).IfNone(held.Face),
            swatches: static held => held.Bar.Choices(held.Offered));
        return Reading.Marked(drawn with {
            Spoken = drawn.Spoken with { Value = current.Map<AccessValue>(color => new AccessValue.Text(ColorText.Written(color, ActiveSpace(color)))) },
            BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill },
        }, Value);
    }

    internal static View Patched(params Seq<Material> fills)
        => new Layers {
            Style = new(StyleRole.Field) { Rules = new([(StyleRole.Field, new ViewStyle { Fills = fills })]) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    private ChoiceField<Unicolour> Choices(Seq<Unicolour> offered)
        => new(new Chosen<Unicolour>.One(Value)) {
            Form = ControlForm.Swatches,
            Offered = offered,
            Face = static color => new Item<Unicolour>(ColorText.Written(color, ColourSpace.Rgb)) { Picture = new ItemPicture.Drawn(Patch(color)) },
        };

    internal Flex Picker(Unicolour color, Seq<Unicolour> offered, CultureInfo culture) {
        ColourSpace space = ActiveSpace(color);
        ColorChannels model = new(space, color);
        (double, double, double) initial = model.Read(color);
        Messages messages = Messages.Of(typeof(View).Assembly);
        (Seq<(string Name, Scale Scale)> channels, Seq<int> sliders, Option<(int X, int Y, bool FlipY)> plane) = model.Layout;
        Seq<View> rows = sliders.Map<View>(index => {
            (string name, Scale scale) = channels[index];
            bool hue = model.Hue == index;
            Unicolour At(double channel) => model.Make(ColorChannels.With(initial, index, channel), 1d);
            Material ground = hue ? new Material.Gradient(model.Hues(initial), new GradientShape.Linear(0f))
                : space is ColourSpace.Hsl or ColourSpace.Okhsl && index is 2
                    ? new Material.Gradient(Ramp(space, At(scale.Limits.Low), At((float)Fraction.Half), At(scale.Limits.High)), new GradientShape.Linear(0f))
                    : Spread(At(scale.Limits.Low), At(scale.Limits.High), space is ColourSpace.Rgb255 ? ColourSpace.Rgb : space);
            return Channel(name, messages.Write(culture, $"Color.{name}"), scale,
                held => ColorChannels.At(model.Read(held), index),
                (held, channel) => model.Make(ColorChannels.With(model.Read(held), index, channel), held.Alpha.A), ground);
        });

        return new Flex(PhysicalAxis.Vertical, [
            .. plane.Map(axes => Positioned(model, PlotPlane.Cartesian.Unit, axes, model.Ground(initial, axes))).ToSeq(),
            .. rows,
            .. color.IsInRgbGamut ? [] : Seq<View>(Mapping(color, culture)),
            .. Alpha ? Seq<View>(Channel(nameof(Alpha), messages.Write(culture, "Color.Alpha"), Scale.Percent, static held => held.Alpha.A,
                (held, alpha) => In(held, color.Configuration).WithAlpha(alpha), Spread(color.WithAlpha(0d), color.WithAlpha(1d)))) : [],
            TextField.Projected(Value with { Key = new Key.Named(nameof(TextField)).Under(Value.Key) },
                held => ColorText.Written(held, space), (_, typed) => ColorText.Read(typed, color.Configuration, culture)),
            .. offered.IsEmpty ? [] : Seq<View>(Choices(offered)),
        ]) { Gap = Gap.Row, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private View Positioned(ColorChannels model, PlotPlane plane, (int X, int Y, bool FlipY) axes, Seq<Material> ground) {
        Scale x = model.Layout.Channels[axes.X].Scale;
        Scale y = model.Layout.Channels[axes.Y].Scale;
        Vector2 Point((double, double, double) coord) {
            Fraction height = y.Share(ColorChannels.At(coord, axes.Y));
            return new Vector2(x.Share(ColorChannels.At(coord, axes.X)), axes.FlipY ? height.Complement : height);
        }

        Grips<Unicolour> grips = FieldGrips.Geared(FieldGrips.Fixed<Unicolour>(
            held => [new Grip(Grips.Keyed(0), Point(model.Read(held)))],
            (held, _, target, _) => {
                (double, double, double) current = model.Read(held);
                Vector2 shown = Point(current);
                Vector2 at = plane.Constrained(target);
                (double, double, double) across = at.X == shown.X ? current : ColorChannels.With(current, axes.X, x.AtShare(at.X));
                return at == shown ? held
                    : model.Make(at.Y == shown.Y ? across : ColorChannels.With(across, axes.Y, y.AtShare(axes.FlipY ? 1d - at.Y : at.Y)), held.Alpha.A);
            }), new Vector2(plane is PlotPlane.Polar ? 24f : 20f, 20f));
        return new Part.Drag<Unicolour>(Value, grips) {
            Fine = Fine,
            Snaps = Snaps,
            Detents = plane is PlotPlane.Polar ? [Vector2.Zero] : [],
            Face = (_, _) => new Layers {
                Spoken = Reading.Described(Value, Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Value = Value.Value.Map<AccessValue>(held => new AccessValue.Text(ColorText.Written(held, model.Space))),
                }),
            },
        }.Drawn(plane, Patched(ground)) with {
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Unit },
        };
    }

    private View Wheel(Unicolour color) {
        ColourSpace active = ActiveSpace(color);
        ColourSpace space = active switch {
            ColourSpace.Hsl or ColourSpace.Okhsv or ColourSpace.Okhsl or ColourSpace.Oklch or ColourSpace.Oklrch or ColourSpace.Lchab or ColourSpace.Lchuv => active,
            _ => ColourSpace.Hsb,
        };
        ColorChannels model = new(space, color);
        (double, double, double) coord = model.Read(color);
        Unicolour neutral = model.Make(ColorChannels.With(coord, 1, 0d), 1d);
        return Positioned(model, PlotPlane.Polar.Unit, (model.Hue, 1, false), [
            new Material.Gradient(model.Hues(coord), new GradientShape.Sweep(UnitPoint.Center, 0f) { Span = (float)-ColorChannels.Turn }),
            new Material.Gradient(Ramp(ColourSpace.Rgb, neutral, neutral.WithAlpha(0d)), new GradientShape.Radial(UnitPoint.Center)) {
                UnitTransform = Matrix3x2.CreateScale(float.Sqrt(0.5f), UnitPoint.Center.Vector),
            },
        ]);
    }

    private Flex Mapping(Unicolour color, CultureInfo culture) {
        Unicolour mapped = color.MapToRgbGamut(GamutMapping);
        string label = ColorText.Written(mapped, ColourSpace.Rgb);
        return new(PhysicalAxis.Horizontal,
            new Layers { Style = new(StyleRole.Status) { States = [StyleState.Warning] } },
            new Text(ColorText.Written(color, ColourSpace.Oklch)) { Role = TypeRole.Note, MaxLines = 1, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            new Layers(new Text(label) { Role = TypeRole.Code, VerticalAlignment = Fraction.Half }) {
                Key = new Key.Named(nameof(GamutMapping)).Under(Value.Key),
                Style = new(StyleRole.Button) { States = Value.Settable ? [] : [StyleState.Disabled] },
                Behavior = Behavior.None with {
                    Part = Value.Settable ? Some<Part>(new Part.Press(_ => Value.Edited(new Edit<Unicolour>(
                        EditPhase.Commit, held => In(held, color.Configuration).MapToRgbGamut(GamutMapping))))) : None,
                },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Messages.Of(typeof(View).Assembly).Write(culture, "Color.MapGamut", ("color", label)) },
            }) { Align = UnitPoint.Center, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private Bar<double> Channel(string key, string name, Scale scale, Func<Unicolour, double> read, Func<Unicolour, double, Unicolour> write, Material ground)
        => new(Value.Focused(held => Some(read(held)), (held, channel) => write(held, channel), new Domain<double>.Measured(scale)) with {
            Key = new Key.Named(key).Under(Value.Key),
            Name = name,
        }) {
            Filled = false,
            Fine = Fine,
            Snaps = Snaps,
            Behind = [Patched(ground)],
        };

    private ColourSpace ActiveSpace(Unicolour color)
        => Space switch {
            ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Okhsv or ColourSpace.Okhsl or ColourSpace.Hwb or ColourSpace.Rgb or ColourSpace.Rgb255
                when !color.IsInRgbGamut => ColourSpace.Oklch,
            ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Okhsv or ColourSpace.Okhsl or ColourSpace.Hwb or ColourSpace.Rgb or ColourSpace.Rgb255 or ColourSpace.RgbLinear
                or ColourSpace.Oklch or ColourSpace.Oklrch or ColourSpace.Lchab or ColourSpace.Lchuv or ColourSpace.Oklab or ColourSpace.Lab => Space,
            _ => color.IsInRgbGamut ? ColourSpace.Hsb : ColourSpace.Oklch,
        };

    internal static Unicolour In(Unicolour color, Configuration gamut)
        => color.Configuration == gamut ? color : color.ConvertToConfiguration(gamut);

    internal static ColorRamp.Smooth Ramp(ColourSpace space, params Seq<Unicolour> colors)
        => new(colors.Zip(Fraction.Partition(colors.Count), static (color, at) => new Stop(new ColorValue.Fixed(color), at))) { Space = space };

    internal static Material.Gradient Spread(Unicolour from, Unicolour to, ColourSpace space = ColourSpace.Rgb, float angle = 0f)
        => new(Ramp(space, from, to), new GradientShape.Linear(angle));
}

// --- [SPACES] --------------------------------------------------------------------------

internal sealed class ColorChannels {
    internal static double Turn { get; } = double.RadiansToDegrees(double.Tau);
    private static readonly Scale s_hue = Scale.Angle.Within(0d, double.Tau) with { Curve = new ScaleCurve.Periodic(double.Tau) };
    internal const double OklabAxis = 0.4d;
    internal const double LchChroma = 150d;
    internal const double LabAxis = 125d;

    private readonly Configuration _gamut;
    private readonly (double, double, double) _initial;

    internal ColorChannels(ColourSpace space, Unicolour seed) {
        ColourTriplet source = seed.GetRepresentation(space).Triplet;
        (Space, Hue, _gamut, _initial, Layout) = (space, source.HueIndex ?? -1, seed.Configuration, source.Tuple, Describe(space, source.Tuple));
    }

    internal ColourSpace Space { get; }
    internal int Hue { get; }
    internal (Seq<(string Name, Scale Scale)> Channels, Seq<int> Sliders, Option<(int X, int Y, bool FlipY)> Plane) Layout { get; }

    internal (double, double, double) Read(Unicolour color) {
        Unicolour converted = ColorBar.In(color, _gamut);
        (double, double, double) held = Space is ColourSpace.Rgb255 ? (converted.Rgb.R * byte.MaxValue, converted.Rgb.G * byte.MaxValue, converted.Rgb.B * byte.MaxValue)
            : converted.GetRepresentation(Space).Tuple;
        return Hue >= 0 ? With(held, Hue, double.DegreesToRadians(double.IsFinite(At(held, Hue)) ? At(held, Hue)
            : double.IsFinite(At(_initial, Hue)) ? At(_initial, Hue) : 0d)) : held;
    }

    internal Unicolour Make((double, double, double) point, double alpha)
        => new(_gamut, Space, Hue >= 0 ? With(point, Hue, double.RadiansToDegrees(At(point, Hue))) : point, alpha);

    internal ColorRamp.Smooth Hues((double, double, double) point)
        => ColorBar.Ramp(Space, Fraction.Partition(7).Map(at => Make(With(With(point, Hue, (float)at * double.Tau), 1,
            Hue is 2 ? Layout.Channels[1].Scale.Limits.High : Space is ColourSpace.Hwb ? 0d : 1d), 1d)));

    internal Seq<Material> Ground((double, double, double) point, (int X, int Y, bool FlipY) axes) {
        (double low, double high) = Layout.Channels[axes.X].Scale.Limits;
        (double bottom, double top) = Layout.Channels[axes.Y].Scale.Limits;
        double middle = double.Lerp(bottom, top, 0.5d);
        Unicolour Color(double x, double y, double opacity = 1d) => Make(With(With(point, axes.X, x), axes.Y, y), opacity);
        return Space switch {
            ColourSpace.Hsb or ColourSpace.Okhsv => [
                ColorBar.Spread(Color(low, top), Color(high, top), Space),
                ColorBar.Spread(Css.Black.WithAlpha(0d), Css.Black, angle: 90f),
            ],
            ColourSpace.Hwb => [
                ColorBar.Spread(Color(low, bottom), Color(high, bottom), Space),
                ColorBar.Spread(Css.Black.WithAlpha(0d), Css.Black, angle: 90f),
            ],
            ColourSpace.Oklab or ColourSpace.Lab => [
                ColorBar.Spread(Color(low, 0d), Color(high, 0d), Space),
                ColorBar.Spread(Color(0d, top, 0.5d), Color(0d, bottom, 0.5d), Space, 90f),
            ],
            _ => [
                ColorBar.Spread(Color(low, middle), Color(high, middle), Space),
                new Material.Gradient(new ColorRamp.Smooth([
                    new Stop(new ColorValue.Fixed(Color(low, top)), Fraction.MinValue),
                    new Stop(new ColorValue.Fixed(Color(low, middle, 0d)), Fraction.Half),
                    new Stop(new ColorValue.Fixed(Color(low, bottom)), Fraction.MaxValue),
                ]), new GradientShape.Linear(90f)),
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

// --- [NOTATION] ------------------------------------------------------------------------

file static class ColorText {
    private static readonly Configuration s_d50 = new(xyzConfig: XyzConfiguration.D50);
    private static readonly Configuration s_p3 = new(RgbConfiguration.DisplayP3);
    private static readonly Configuration s_a98 = new(RgbConfiguration.A98);
    private static readonly Configuration s_proPhoto = new(RgbConfiguration.ProPhoto);
    private static readonly Configuration s_rec2020 = new(RgbConfiguration.Rec2020);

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
        Unicolour srgb = ColorBar.In(color, syntax is ColourSpace.Lab or ColourSpace.Lchab ? s_d50 : Configuration.Default);
        Alpha alpha = srgb.Alpha.Clipped;
        return (syntax, srgb.IsInRgbGamut) switch {
            (ColourSpace.Rgb, true) when srgb.Rgb.Tuple == ((double)srgb.Rgb.Byte255.R / byte.MaxValue, (double)srgb.Rgb.Byte255.G / byte.MaxValue,
                (double)srgb.Rgb.Byte255.B / byte.MaxValue) && alpha.A == (double)alpha.A255 / byte.MaxValue
                => alpha.A < 1d ? srgb.Hex + alpha.Hex : srgb.Hex,
            (ColourSpace.Rgb or ColourSpace.Hsl or ColourSpace.Hwb, false) => Format(srgb, ColourSpace.RgbLinear, "color", alpha.A),
            (ColourSpace.Oklch or ColourSpace.Oklab, _) when srgb.Oklab.L is < 0d or > 1d => Format(srgb, ColourSpace.RgbLinear, "color", alpha.A),
            _ => Format(srgb, syntax, name, alpha.A),
        };
    }

    private static string Format(Unicolour color, ColourSpace space, string name, double alpha) {
        (double first, double second, double third) = color.GetRepresentation(space).Tuple;
        static double Shown(double value) => double.IsFinite(value) ? value : 0d;
        string body = space switch {
            ColourSpace.Hsl or ColourSpace.Hwb => string.Create(CultureInfo.InvariantCulture, $"{Shown(first):R} {second * 100d:R}% {third * 100d:R}%"),
            ColourSpace.Rgb => string.Create(CultureInfo.InvariantCulture, $"{first * byte.MaxValue:R} {second * byte.MaxValue:R} {third * byte.MaxValue:R}"),
            ColourSpace.RgbLinear => string.Create(CultureInfo.InvariantCulture, $"srgb-linear {first:R} {second:R} {third:R}"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{Shown(first):R} {Shown(second):R} {Shown(third):R}"),
        };
        return alpha < 1d ? string.Create(CultureInfo.InvariantCulture, $"{name}({body} / {alpha:R})") : $"{name}({body})";
    }

    internal static Fin<Unicolour> Read(string typed, Configuration gamut, CultureInfo culture) {
        string input = typed.Trim();
        int open = input.IndexOf('(', StringComparison.Ordinal);
        return (open > 0 && input.EndsWith(')')
            ? Function(input[..open].Trim().ToUpperInvariant(), TextField.DecimalDigits(input[(open + 1)..^1]), culture).ToFin(Fault.Of(SkiaReason.Unreadable, input))
            : Optional(Css.FromName(input)).Match(
                Some: static named => named,
                None: () => Try.lift(() => new Unicolour(Expanded(input))).Run().MapFail(error => Fault.Of(SkiaReason.Unreadable, input, inner: error))))
            .Map(color => ColorBar.In(color, gamut));
    }

    private static string Expanded(string raw)
        => (raw.StartsWith('#') ? raw[1..] : raw) is { Length: 3 or 4 } digits && digits.All(char.IsAsciiHexDigit)
            ? string.Concat(digits.SelectMany(static digit => new string(digit, 2))) : raw;

    private static Option<Unicolour> Function(string name, string body, CultureInfo culture) {
        return body.Split('/').Select(static side => side.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).ToArray() switch {
            [var coordinates] => Modern(coordinates, "1") || Legacy(body.Split(',', StringSplitOptions.TrimEntries)),
            [var coordinates, [var opacity]] => Modern(coordinates, opacity),
            _ => None,
        };

        Option<Unicolour> Modern(string[] coordinates, string opacity)
            => (name, coordinates) switch {
                ("COLOR", [var profile, var x, var y, var z]) => Profile(profile).Bind(syntax => Channels(syntax, x, y, z, opacity)),
                (_, [var x, var y, var z]) => Syntax(name).Bind(syntax => Channels(syntax, x, y, z, opacity)),
                _ => None,
            };

        Option<Unicolour> Legacy(string[] coordinates)
            => coordinates switch {
                [var x, var y, var z] => Modern([x, y, z], "1"),
                [var x, var y, var z, var opacity] => Syntax(name).Bind(syntax => Channels(syntax, x, y, z, opacity)),
                _ => None,
            };

        Option<Unicolour> Channels((ColourSpace Space, Configuration Gamut) syntax, string x, string y, string z, string alpha)
            => from first in ReadAxis(syntax.Space, x, 0).Filter(double.IsFinite)
               from second in ReadAxis(syntax.Space, y, 1).Filter(double.IsFinite)
               from third in ReadAxis(syntax.Space, z, 2).Filter(double.IsFinite)
               from opacity in Ratio(alpha, 1d)
               select new Unicolour(syntax.Gamut, syntax.Space, first, second, third, double.Clamp(opacity, 0d, 1d));

        static Option<(ColourSpace, Configuration)> Profile(string profile) => profile.ToUpperInvariant() switch {
            "SRGB" => (ColourSpace.Rgb, Configuration.Default),
            "SRGB-LINEAR" => (ColourSpace.RgbLinear, Configuration.Default),
            "DISPLAY-P3" => (ColourSpace.Rgb, s_p3),
            "A98-RGB" => (ColourSpace.Rgb, s_a98),
            "PROPHOTO-RGB" => (ColourSpace.Rgb, s_proPhoto),
            "REC2020" => (ColourSpace.Rgb, s_rec2020),
            "XYZ" or "XYZ-D65" => (ColourSpace.Xyz, Configuration.Default),
            "XYZ-D50" => (ColourSpace.Xyz, s_d50),
            _ => None,
        };

        static Option<(ColourSpace, Configuration)> Syntax(string function) => function switch {
            "RGB" or "RGBA" => (ColourSpace.Rgb255, Configuration.Default),
            "HSL" or "HSLA" => (ColourSpace.Hsl, Configuration.Default),
            "HSB" or "HSV" => (ColourSpace.Hsb, Configuration.Default),
            "HWB" => (ColourSpace.Hwb, Configuration.Default),
            "OKLAB" => (ColourSpace.Oklab, Configuration.Default),
            "OKLCH" => (ColourSpace.Oklch, Configuration.Default),
            "LAB" => (ColourSpace.Lab, s_d50),
            "LCH" => (ColourSpace.Lchab, s_d50),
            _ => None,
        };

        Option<double> ReadAxis(ColourSpace space, string token, int index)
            => (space, index) switch {
                (ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Hwb, 0) or (ColourSpace.Oklch or ColourSpace.Lchab, 2) => Angle(token),
                (ColourSpace.Hsb or ColourSpace.Hsl or ColourSpace.Hwb, _) => Ratio(token, 1d).Map(static value => double.Clamp(value, 0d, 1d)),
                (ColourSpace.Rgb255, _) => Ratio(token, byte.MaxValue).Map(static value => double.Clamp(value, 0d, byte.MaxValue)),
                (ColourSpace.Oklch or ColourSpace.Oklab, 0) => Ratio(token, 1d).Map(static value => double.Clamp(value, 0d, 1d)),
                (ColourSpace.Lchab or ColourSpace.Lab, 0) => Ratio(token, 100d).Map(static value => double.Clamp(value, 0d, 100d)),
                (ColourSpace.Oklch, _) => Ratio(token, ColorChannels.OklabAxis).Map(static value => double.Max(0d, value)),
                (ColourSpace.Lchab, _) => Ratio(token, ColorChannels.LchChroma).Map(static value => double.Max(0d, value)),
                (ColourSpace.Lab, _) => Ratio(token, ColorChannels.LabAxis),
                (ColourSpace.Rgb or ColourSpace.RgbLinear or ColourSpace.Xyz, _) => Ratio(token, 1d),
                _ => Ratio(token, ColorChannels.OklabAxis),
            };

        Option<double> Ratio(string token, double basis)
            => token.EndsWith('%') ? Number(token[..^1]).Map(value => value * (basis / 100d)) : Number(token);

        Option<double> Angle(string token) => token.ToUpperInvariant() switch {
            [.. var amount, 'T', 'U', 'R', 'N'] => Number(amount).Map(static value => value * ColorChannels.Turn),
            [.. var amount, 'G', 'R', 'A', 'D'] => Number(amount).Map(static value => value * (ColorChannels.Turn / 400d)),
            [.. var amount, 'R', 'A', 'D'] => Number(amount).Map(double.RadiansToDegrees),
            [.. var amount, 'D', 'E', 'G'] => Number(amount),
            _ => Number(token),
        };

        Option<double> Number(string token)
            => string.Equals(token, "none", StringComparison.OrdinalIgnoreCase) ? Some(0d)
                : (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out double value) || double.TryParse(token, NumberStyles.Float, culture, out value))
                    && double.IsFinite(value) ? Some(value) : None;
    }
}
