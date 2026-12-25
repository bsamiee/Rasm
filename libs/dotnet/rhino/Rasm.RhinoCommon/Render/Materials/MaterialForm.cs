using System.Globalization;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rhino.Display;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialValues(HashMap<string, Arr<double>> Lanes) {
    public static MaterialValues Of(Seq<(string Name, MaterialStage Stage)> stages)
        => new(toHashMap(stages.Bind(static held => toSeq(held.Stage.Parameters).Map(parameter => (Key(held.Name, parameter.Path),
            toArr(Enumerable.Repeat((double)parameter.Least.IfNone(0f), parameter.Lanes)))))))
            .Preset(stages.Choose(static held => toSeq(held.Stage.Presets).Head.Map(preset => (held.Name, preset))));

    public MaterialValues Preset(Seq<(string Name, MaterialPreset Preset)> chosen)
        => new(Lanes.AddOrUpdateRange(chosen.Bind(static held => toSeq(held.Preset.Values).Map(value => (Key(held.Name, value.Key), toArr(value.Value))))));

    internal static string Key(string stage, string path) => $"{stage}.{path}";
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialForm {
    extension(Seq<(string Name, MaterialStage Stage)> stages) {
        public Seq<ContentField<MaterialValues>> Fields => stages.Bind(static held => toSeq(held.Stage.Parameters).Bind(parameter => {
            string key = MaterialValues.Key(held.Name, parameter.Path);
            return parameter switch {
                { Color: true } => Seq(ContentField.Of(key, Lens<MaterialValues, Color4f>.New(
                    values => Color(key).Get(values).Rgb is var shown ? new Color4f((float)shown.R, (float)shown.G, (float)shown.B, 1f) : default,
                    shown => Color(key).Set(new Unicolour(ColourSpace.Rgb, shown.R, shown.G, shown.B))))),
                { Cases.IsEmpty: false } => Seq(ContentField.Of(key, Choice(key))),
                _ => Lanes(parameter).Map(lane => ContentField.Of(lane.Name.Match(Some: name => $"{key}.{name}", None: () => key), Number(key, lane.Index))),
            };
        }));

        public Seq<Group<MaterialValues>> Groups => stages.Map(static held => new Group<MaterialValues>(Rows(held.Name, "", toSeq(held.Stage.Parameters))) {
            Name = Titled(held.Name),
            Actions = toSeq(held.Stage.Presets).Map<Command<MaterialValues>>(preset => Row.Change<MaterialValues>(Titled(preset.Name), values => values.Preset([(held.Name, preset)]))),
        });
    }

    // --- [VALUES]

    private static Lens<MaterialValues, double> Number(string key, int lane)
        => Lens<MaterialValues, double>.New(values => values.Lanes[key][lane], value => values => new(values.Lanes.SetItem(key, values.Lanes[key].SetItem(lane, value))));

    private static Lens<MaterialValues, int> Choice(string key)
        => lens(Number(key, 0), Lens<double, int>.New(static value => (int)value, static chosen => _ => chosen));

    private static Lens<MaterialValues, Unicolour> Color(string key)
        => Lens<MaterialValues, Unicolour>.New(
            values => values.Lanes[key] is var lanes ? new Unicolour(ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2]) : default!,
            color => values => new(values.Lanes.SetItem(key, [color.RgbLinear.R, color.RgbLinear.G, color.RgbLinear.B, .. values.Lanes[key].Skip(3)])));

    private static Seq<(int Index, Option<string> Name)> Lanes(MaterialParameter parameter)
        => parameter.Lanes is 1 ? [(0, None)] : toSeq("XYZW").Take(parameter.Lanes).Map(static (axis, index) => (index, Some($"{axis}")));

    // --- [ROWS]

    private static Seq<Row<MaterialValues>> Rows(string stage, string within, Seq<MaterialParameter> parameters)
        => toSeq(parameters.GroupBy(parameter => parameter.Path[within.Length..].Split('.') is [var part, _, ..] ? Some(part) : None))
            .Bind(rows => rows.Key.Match(
                Some: part => Seq<Row<MaterialValues>>(new Group<MaterialValues>(Rows(stage, $"{within}{part}.", toSeq(rows))) { Name = Titled(part) }),
                None: () => toSeq(rows).Bind(parameter => Controls(MaterialValues.Key(stage, parameter.Path), Titled(parameter.Path[within.Length..]), parameter))));

    private static Seq<Row<MaterialValues>> Controls(string key, string name, MaterialParameter parameter)
        => parameter switch {
            { Color: true } => [Control(key, name, parameter, Color(key), new Domain<Unicolour>.Any())],
            { Cases: { IsEmpty: false } cases } => [Control(key, name, parameter, Choice(key), new Domain<int>.Offered(toSeq(cases).Map(static held => (int)held.Value))) with {
                Face = (_, value) => new Item<int>(toSeq(cases).Find(held => held.Value == value).Map(held => Titled(held.Name[Shared(cases)..])).IfNone(() => $"{value}")),
            }],
            _ => Scaled(parameter) is var (scale, factor)
                ? Lanes(parameter).Map<Row<MaterialValues>>(lane => Control(
                    lane.Name.Match(Some: axis => $"{key}.{axis}", None: () => key), lane.Name.Match(Some: axis => $"{name} {axis}", None: () => name), parameter,
                    lens(Number(key, lane.Index), Lens<double, double>.New(value => value * factor, shown => _ => shown / factor)), new Domain<double>.Measured(scale)))
                : [],
        };

    private static Field<MaterialValues, T> Control<T>(string key, string name, MaterialParameter parameter, Lens<MaterialValues, T> value, Domain<T> domain) where T : notnull
        => new(new Property<MaterialValues, T>(new Key.Named(key), name, values => value.Get(values)) {
            Write = Some<Func<MaterialValues, T, Fin<MaterialValues>>>((values, next) => value.Set(next, values)),
            Domain = _ => domain,
        }) { Help = Conversions.Present(parameter.Meaning) };

    private static (Scale Scale, double Factor) Scaled(MaterialParameter parameter) {
        Scale plain = parameter.Unit switch {
            parameter_unit.one => parameter.Scalar is material_scalar.float32 ? new Scale(new Notation.Number(Places(parameter))) : Scale.Count,
            parameter_unit.meter => Scale.Length,
            parameter_unit.micrometer => Scale.Of(LengthUnit.Micrometer),
            parameter_unit.per_meter => new Scale(new Notation.Spatial(-1)),
            parameter_unit.radian => Scale.Angle,
            parameter_unit.year => Scale.Of(DurationUnit.Year365),
            parameter_unit.kelvin => Scale.Of(TemperatureUnit.Kelvin),
            parameter_unit.candela_per_square_meter => Scale.Of(LuminanceUnit.CandelaPerSquareMeter),
            parameter_unit.second => Scale.Of(DurationUnit.Second),
            parameter_unit.hertz => Scale.Of(FrequencyUnit.Hertz),
        };
        double factor = parameter.Unit is parameter_unit.micrometer or parameter_unit.year ? plain.Notation.DeltaToBase(1d) : 1d;
        return (plain.Within(parameter.Least.Map(least => least * factor).IfNone(double.NegativeInfinity), parameter.Most.Map(most => most * factor).IfNone(double.PositiveInfinity)) with {
            Usual = from least in parameter.UsualLeast from most in parameter.UsualMost select (least * factor, most * factor),
        }, factor);
    }

    private static int Places(MaterialParameter parameter)
        => (from least in parameter.UsualLeast || parameter.Least
            from most in parameter.UsualMost || parameter.Most
            where most > least
            select int.Clamp(2 - (int)double.Floor(double.Log10(most - least)), 0, 6)).IfNone(2);

    // --- [NAMES]

    private static int Shared(ImmutableArray<MaterialCase> cases)
        => cases.Select(static held => held.Name).Aggregate(static (held, next) => held[..held.AsSpan().CommonPrefixLength(next)]).LastIndexOf('_') + 1;

    private static string Titled(string name)
        => name.Replace("]", "", StringComparison.Ordinal).Split('[', '_') is [[var first, .. var rest], .. var more]
            ? string.Join(' ', [$"{char.ToUpperInvariant(first)}{rest}", .. more.Select(static part => int.TryParse(part, CultureInfo.InvariantCulture, out int index) ? $"{index + 1}" : part)])
            : name;
}
