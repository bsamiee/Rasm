using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorPicker(Bound<Unicolour> Value) : View.Component {
    private static readonly StyleSheet s_channel = StyleSheet.Empty.With(new SliderStyle { Band = AxisRange.Unit });

    public ControlKind Kind { get; init; } = ControlKind.Bar;
    public bool Alpha { get; init; } = true;
    public Option<Seq<Unicolour>> Swatches { get; init; }
    public Option<Configuration> Gamut { get; init; }
    public ColourSpace Space { get; init; } = ColourSpace.Hsb;
    public Option<Factor> Fine { get; init; }
    public bool Snaps { get; init; }
    public GamutMap GamutMapping { get; init; } = GamutMap.OklchChromaReduction;

    public static View Patch(Unicolour color)
        => Patched(new Paint.Solid(new ColorValue.Fixed(color))) with {
            Spoken = Accessible.Derived with { Value = new AccessValue.Text(ColorText.Written(color, ColourSpace.Rgb)) },
        };

    public override View Drawn(Context context) {
        Configuration gamut = Gamut.IfNone(context.Theme.Theme.ColorScheme.Gamut);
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
            Spoken = drawn.Spoken with { Value = current.Map<AccessValue>(color => new AccessValue.Text(ColorText.Written(color, ActiveSpace(color)))) },
            BoxSizing = drawn.BoxSizing with { Width = Sizing.Fill },
        }).Showing(Value);
    }

    internal static View Patched(params Seq<Paint> fills)
        => new Layers {
            Style = new(StyleRole.Field) { Rules = new([(StyleRole.Field, new ViewStyle { Fills = fills })]) },
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        };

    private ChoiceField<Unicolour> Choices(Seq<Unicolour> offered)
        => new(new Chosen<Unicolour>.One(Value)) {
            Kind = ControlKind.Swatches,
            Offered = offered,
            Face = static color => new Item<Unicolour>(ColorText.Written(color, ColourSpace.Rgb)).Styled(picture: new ItemPicture.Drawn(Patch(color))),
        };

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
            return Channel(name, Readout.Words.Write(culture, $"Color.{name}"), scale,
                held => ColorChannels.At(model.Read(held), index),
                (held, channel) => model.Make(ColorChannels.With(model.Read(held), index, channel), held.Alpha.A), ground);
        });

        return new Flex(PhysicalAxis.Vertical, [
            .. plane.Map(axes => Positioned(model, PlotPlane.Cartesian.Unit, axes, model.Ground(initial, axes))).ToSeq(),
            .. rows,
            .. color.IsInRgbGamut ? [] : Seq<View>(Mapping(color, culture)),
            .. Alpha ? Seq<View>(Channel(nameof(Alpha), Readout.Words.Write(culture, "Color.Alpha"), Scale.Percent, static held => held.Alpha.A,
                (held, alpha) => In(held, color.Configuration).WithAlpha(alpha), Spread(color.WithAlpha(0d), color.WithAlpha(1d)))) : [],
            TextField.Projected(Value with { Key = new Key.Named(nameof(TextField)).Under(Value.Key) },
                held => ColorText.Written(held, space), (_, typed) => ColorText.Read(typed, color.Configuration, culture)),
            .. offered.IsEmpty ? [] : Seq<View>(Choices(offered)),
        ]) { Gap = Gap.Row, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private View Positioned(ColorChannels model, PlotPlane plane, (int X, int Y, bool FlipY) axes, Seq<Paint> ground) {
        Scale x = model.Layout.Channels[axes.X].Scale;
        Scale y = model.Layout.Channels[axes.Y].Scale;
        Vector2 Point((double, double, double) coord) {
            Fraction height = y.Share(ColorChannels.At(coord, axes.Y));
            return new Vector2(x.Share(ColorChannels.At(coord, axes.X)), axes.FlipY ? height.Complement : height);
        }

        Grips<Unicolour> grips = FieldGrips.Latticed(FieldGrips.Fixed<Unicolour>(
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
                Spoken = (Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Value = Value.Value.Map<AccessValue>(held => new AccessValue.Text(ColorText.Written(held, model.Space))),
                }).Describing(Value),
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
            new Text(ColorText.Written(color, ColourSpace.Oklch)) { Role = TypeRole.Note, MaxLines = 1, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } },
            Buttons.Pressable([new Text(label) { Role = TypeRole.Code, VerticalAlignment = Fraction.Half }], Value.Settable
                ? Some<Part>(new Part.Press(_ => Value.Edited(new Edit<Unicolour>(EditPhase.Commit, held => In(held, color.Configuration).MapToRgbGamut(GamutMapping)))))
                : None, Accessible.Derived with { Label = Readout.Words.Write(culture, "Color.MapGamut", ("color", label)) }) with {
                Key = new Key.Named(nameof(GamutMapping)).Under(Value.Key),
            }) { Align = UnitPoint.Center, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } };
    }

    private Slider<double> Channel(string key, string name, Scale scale, Func<Unicolour, double> read, Func<Unicolour, double, Unicolour> write, Paint ground)
        => new(Value.Focused(held => Some(read(held)), (held, channel) => write(held, channel), new Domain<double>.Measured(scale)) with {
            Key = new Key.Named(key).Under(Value.Key),
            Name = name,
        }) {
            Fine = Fine,
            Snaps = Snaps,
            Behind = [Patched(ground)],
            Style = ElementStyle.None with { Rules = s_channel },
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
        => new(colors.Zip(Fraction.Partition(colors.Count), static (color, at) => new RampStop(color, at))) { Space = space };

    internal static Paint.Gradient Spread(Unicolour from, Unicolour to, ColourSpace space = ColourSpace.Rgb, float angle = 0f)
        => new(Ramp(space, from, to), new GradientShape.Linear(angle));
}
