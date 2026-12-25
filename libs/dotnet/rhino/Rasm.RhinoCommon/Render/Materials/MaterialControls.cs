using System.Globalization;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Documents.Host;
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
    internal Unicolour Color(string key) => Color(Lanes[key]);

    internal MaterialValues Colored(string key, RgbLinear color) => new(Lanes.SetItem(key, [color.R, color.G, color.B, .. Lanes[key].Skip(3)]));

    internal MaterialValues Set(string key, int lane, double value) => new(Lanes.SetItem(key, Lanes[key].SetItem(lane, value)));

    private static Unicolour Color(Arr<double> lanes) => new(ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2]);
}

public sealed record MaterialControls(params Seq<(string Name, MaterialStage Stage)> Stages) {
    public MaterialValues Default
        => Stages.Fold(new MaterialValues(toHashMap(Stages.Bind(static held => toSeq(held.Stage.Parameters).Map(parameter =>
                (Key(held.Name, parameter.Path), toArr(Enumerable.Repeat((double)parameter.Least.IfNone(0f), parameter.Lanes))))))),
            static (values, held) => toSeq(held.Stage.Presets).Head.Fold(values, (start, preset) => Chosen(start, held.Name, preset)));

    public Seq<ContentField<MaterialValues>> Fields => Stages.Bind(static held => toSeq(held.Stage.Parameters).Bind(parameter => Stored(Key(held.Name, parameter.Path), parameter)));

    public Seq<Group<MaterialValues>> Groups
        => Stages.Map(static held => new Group<MaterialValues>(Rows(held.Name, "", toSeq(held.Stage.Parameters))) {
            Name = Titled(held.Name),
            Actions = toSeq(held.Stage.Presets).Map<Command<MaterialValues>>(preset => Row.Change<MaterialValues>(Titled(preset.Name), values => Chosen(values, held.Name, preset))),
        });

    private static MaterialValues Chosen(MaterialValues values, string stage, MaterialPreset preset)
        => new(values.Lanes.AddOrUpdateRange(toSeq(preset.Values).Map(value => (Key(stage, value.Key), toArr(value.Value)))));

    private static string Key(string stage, string path) => $"{stage}.{path}";

    // --- [FIELDS]

    private static Seq<ContentField<MaterialValues>> Stored(string key, MaterialParameter parameter)
        => parameter switch {
            { Color: true } => [ContentField.Of(key, Lens<MaterialValues, Color4f>.New(
                values => Shown(values.Color(key).Rgb),
                shown => values => values.Colored(key, new Unicolour(ColourSpace.Rgb, shown.R, shown.G, shown.B).RgbLinear)))],
            { Cases.IsEmpty: false } => [ContentField.Of(key, Choice(key))],
            _ => Lanes(parameter).Map(lane => ContentField.Of(Named(key, ".", lane.Axis), Number(key, lane.Index))),
        };

    private static Color4f Shown(Rgb color) => new((float)color.R, (float)color.G, (float)color.B, 1f);

    private static Lens<MaterialValues, double> Number(string key, int lane, double factor = 1d)
        => Lens<MaterialValues, double>.New(values => values.Lanes[key][lane] * factor, value => values => values.Set(key, lane, value / factor));

    private static Lens<MaterialValues, int> Choice(string key)
        => Lens<MaterialValues, int>.New(values => (int)values.Lanes[key][0], value => values => values.Set(key, 0, value));

    private static Seq<(int Index, Option<char> Axis)> Lanes(MaterialParameter parameter)
        => parameter.Lanes is 1 ? [(0, None)] : toSeq("XYZW").Take(parameter.Lanes).Map(static (axis, index) => (index, Some(axis)));

    // --- [ROWS]

    private static Seq<Row<MaterialValues>> Rows(string stage, string within, Seq<MaterialParameter> parameters)
        => toSeq(parameters.GroupBy(parameter => parameter.Path[within.Length..].Split('.') is [var part, _, ..] ? part : ""))
            .Bind(rows => rows.Key is ""
                ? toSeq(rows).Bind(parameter => Controls(Key(stage, parameter.Path), Titled(parameter.Path[within.Length..]), parameter))
                : [new Group<MaterialValues>(Rows(stage, $"{within}{rows.Key}.", toSeq(rows))) { Name = Titled(rows.Key) }]);

    private static Seq<Row<MaterialValues>> Controls(string key, string name, MaterialParameter parameter) {
        Option<string> help = Conversions.Present(parameter.Meaning);
        return parameter switch {
            { Color: true } => [Row.Of<MaterialValues, Unicolour>(name, values => Some(values.Color(key)), (values, color) => values.Colored(key, color.RgbLinear),
                key: new Key.Named(key)) with { Help = help }],
            { Cases: { IsEmpty: false } cases } => [Edited(key, name, Choice(key), new Domain<int>.Offered(toSeq(cases).Map(static held => (int)held.Value))) with {
                Help = help, Face = (_, value) => new Item<int>(Titled(toSeq(cases).Find(held => held.Value == value).Map(held => held.Name[Shared(cases)..]).IfNone($"{value}"))),
            }],
            _ => Lanes(parameter).Map<Row<MaterialValues>>(lane => Edited(Named(key, ".", lane.Axis), Named(name, " ", lane.Axis),
                Number(key, lane.Index, Factor(parameter.Unit)), new Domain<double>.Measured(Scaled(parameter))) with { Help = help }),
        };
    }

    private static Field<MaterialValues, T> Edited<T>(string key, string name, Lens<MaterialValues, T> value, Domain<T> domain) where T : notnull
        => Row.Of(name, values => Some(value.Get(values)), (values, next) => value.Set(next, values), _ => domain, new Key.Named(key));

    // --- [UNITS]

    private static Scale Unit(parameter_unit unit)
        => unit switch {
            parameter_unit.one => Scale.Free,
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

    private static double Factor(parameter_unit unit) => unit is parameter_unit.micrometer or parameter_unit.year ? Unit(unit).Notation.DeltaToBase(1d) : 1d;

    private static Scale Scaled(MaterialParameter parameter) {
        double factor = Factor(parameter.Unit);
        Option<(double Low, double High)> usual = from least in parameter.UsualLeast || parameter.Least from most in parameter.UsualMost || parameter.Most select (least * factor, most * factor);
        Scale scale = (parameter.Unit, parameter.Scalar) switch {
            (parameter_unit.one, material_scalar.float32) => new Scale(new Notation.Number(usual.Filter(static range => range.High > range.Low)
                .Map(static range => int.Clamp(2 - (int)double.Floor(double.Log10(range.High - range.Low)), 0, 6)).IfNone(2))),
            (parameter_unit.one, _) => Scale.Count,
            var (unit, _) => Unit(unit),
        };
        return scale.Within(parameter.Least.Map(least => least * factor).IfNone(double.NegativeInfinity), parameter.Most.Map(most => most * factor).IfNone(double.PositiveInfinity)) with { Usual = usual };
    }

    // --- [NAMES]

    private static string Named(string name, string joint, Option<char> axis) => axis.Map(lane => $"{name}{joint}{lane}").IfNone(name);

    private static int Shared(ImmutableArray<MaterialCase> cases)
        => cases.Select(static held => held.Name).Aggregate(static (held, next) => held[..held.AsSpan().CommonPrefixLength(next)]).LastIndexOf('_') + 1;

    private static string Titled(string name)
        => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(name[..1]) + string.Join(' ', name[1..].Replace("]", "", StringComparison.Ordinal).Split('[', '_')
            .Select(static part => int.TryParse(part, CultureInfo.InvariantCulture, out int index) ? (index + 1).ToString(CultureInfo.InvariantCulture) : part));
}
