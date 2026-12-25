using System.Globalization;
using System.Text.Json.Nodes;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Shading;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Metal.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialForm {
    public static Group<MaterialDesign> Steps { get; } = new() {
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.Map(static design =>
            design.Steps.Map<Row<MaterialDesign>>(step => Step(design, step)) + Seq("formed", "weathered").Map<Row<MaterialDesign>>(place => Added(place, design.Steps.Count(step =>
                step.Place.StartsWith(place, StringComparison.Ordinal))))).IfNone([]),
    };

    // --- [STEPS]

    private static Group<MaterialDesign> Step(MaterialDesign design, MaterialStep step)
        => new(Presets(step.Place, step.Stage, "Preset", preset => new JsonObject { ["stage"] = Stated(step.Stage), ["base"] = preset }).ToSeq()
            + Rows(step, "") + step.With.Map<Row<MaterialDesign>>(held => Step(design, held))) {
            Name = Titled(step.Stage.Name), Key = new Key.Named(step.Place),
            Actions = [.. Second(step), Row.Change<MaterialDesign>("Remove", held => held.Edit(step.Place, value: null))],
        };

    private static Seq<Command<MaterialDesign>> Second(MaterialStep step) => step.Stage.Role is material_role.join ? [Added($"{step.Place}.with", step.With.Count)] : [];

    private static Offer<MaterialDesign, MaterialStage> Added(string place, int count)
        => Row.Choose<MaterialDesign, MaterialStage>("Add", _ => toSeq(MaterialListing.Current.Stages).Filter(stage => stage.Role is material_role.wear || place is not "weathered"),
            (design, stage) => design.Edit(string.Create(CultureInfo.InvariantCulture, $"{place}[{count}]"), new JsonObject { ["stage"] = Stated(stage) })) with {
            Key = new Key.Named($"{place}[]"),
            Face = static (_, stage) => new Item<MaterialStage>(Titled(stage.Name)) { Section = Titled(stage.Role.ToString()) },
        };

    private static Option<Row<MaterialDesign>> Presets(string place, MaterialStage stage, string name, Func<string, JsonNode> value)
        => Optional<Row<MaterialDesign>>(stage.Presets.IsEmpty ? null : Edited(place, name, design => design.Base(place), (design, preset) => design.Edit(place, value(preset)),
            new Domain<string>.Offered(toSeq(stage.Presets).Map(static preset => preset.Name))) with { Face = static (_, preset) => new Item<string>(Titled(preset)) });

    private static string Stated(MaterialStage stage) => stage.Name["material_".Length..];

    // --- [CONTROLS]

    private static Seq<Row<MaterialDesign>> Rows(MaterialStep step, string within)
        => toSeq(step.Stage.Parameters).Filter(parameter => Directly(within, parameter.Path)).Bind(parameter => Controls(step, parameter, within.Length))
            + toSeq(step.Stage.Parts).Filter(part => Directly(within, part.Path)).Bind(part => MaterialListing.Current.Stage(part.Part).ToSeq().Bind(inner => {
                string name = Titled(step.Names.TryGetValue(part.Path, out string? stated) ? stated : part.Path[within.Length..]);
                return Presets($"{step.Place}.{part.Path}", inner, name, static held => JsonValue.Create(held)).ToSeq()
                    .Add(new Group<MaterialDesign>(Rows(step, $"{part.Path}.")) { Name = name, Key = new Key.Named($"{step.Place}.{part.Path}[]"), Folded = true });
            }));

    private static bool Directly(string within, string path) => path.StartsWith(within, StringComparison.Ordinal) && !path.AsSpan(within.Length).Contains('.');

    private static Seq<Row<MaterialDesign>> Controls(MaterialStep step, MaterialParameter parameter, int within) {
        string place = $"{step.Place}.{parameter.Path}";
        string name = Titled(parameter.Path[within..]);
        double factor = Factor(parameter.Unit);
        return parameter switch {
            { Color: true } => Held("", name, static lanes => new Unicolour(ColourSpace.RgbLinear, lanes[0], lanes[1], lanes[2]),
                    static (lanes, color) => [color.RgbLinear.R, color.RgbLinear.G, color.RgbLinear.B, .. lanes.Skip(3)], new Domain<Unicolour>.Any())
                .Cons(toSeq(Enumerable.Range(3, parameter.Lanes - 3)).Map(lane => Number(lane, Indexed(lane), parameter.Meaning))),
            { Cases: { IsEmpty: false } cases } => [Held("", name, static lanes => (int)lanes[0], static (_, value) => [value], new Domain<int>.Offered(toSeq(cases).Map(static held => (int)held.Value))) with {
                Face = (_, value) => toSeq(cases).Find(held => held.Value == value).Map(held => new Item<int>(Titled(parameter.Named(held)))).IfNone(() => Item.Of(value)),
            }],
            { Lanes: 1 } => [Number(0, "", name)],
            _ => toSeq("XYZW").Take(parameter.Lanes).Map((axis, lane) => Number(lane, Indexed(lane), $"{name} {axis}")),
        };

        Row<MaterialDesign> Number(int lane, string suffix, string title)
            => Held(suffix, title, lanes => lanes[lane] * factor, (lanes, shown) => lanes.SetItem(lane, shown / factor), new Domain<double>.Measured(Scaled(parameter)));

        Field<MaterialDesign, T> Held<T>(string suffix, string title, Func<Arr<double>, T> read, Func<Arr<double>, T, Arr<double>> write, Domain<T> domain) where T : notnull
            => new(Edited(string.Concat(place, suffix), title, design => Now(design).Bind(held => held.Lanes(parameter)).Map(read),
                (design, next) => design.Edit(place, Stated(parameter, write(Now(design).Bind(held => held.Lanes(parameter)).IfNone(() => design.Standard(step, parameter)), next))), domain).Member with {
                Default = Some<Func<MaterialDesign, Option<T>>>(design => Some(read(design.Standard(step, parameter)))),
            }) { Help = Some(parameter.Meaning) };

        static string Indexed(int lane) => string.Create(CultureInfo.InvariantCulture, $"[{lane}]");

        Option<MaterialStep> Now(MaterialDesign design) => design.Steps.TraverseDepth().Find(held => string.Equals(held.Place, step.Place, StringComparison.Ordinal));
    }

    public static JsonNode Stated(MaterialParameter parameter, Arr<double> lanes) {
        JsonNode Lane(double lane) => parameter.Scalar is material_scalar.float32 ? (float)lane : (long)lane;
        return (parameter.Lanes, toSeq(parameter.Cases).Find(held => held.Value == lanes[0]).Map(parameter.Named).ValueUnsafe()) switch {
            (1, { } name) => name,
            (1, _) => Lane(lanes[0]),
            _ => new JsonArray([.. lanes.Map(Lane)]),
        };
    }

    private static Field<MaterialDesign, T> Edited<T>(string key, string name, Func<MaterialDesign, Option<T>> read, Func<MaterialDesign, T, Fin<MaterialDesign>> write, Domain<T> domain) where T : notnull
        => Row.Of(name, read, write, _ => domain, new Key.Named(key));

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

    public static string Titled(string name)
        => string.Join(' ', name.Split(['_', '[', ']'], StringSplitOptions.RemoveEmptyEntries).Where(static word => word is not "material")
            .Select(static (word, index) => int.TryParse(word, CultureInfo.InvariantCulture, out int place) ? (place + 1).ToString(CultureInfo.InvariantCulture) : index is 0 ? $"{char.ToUpperInvariant(word[0])}{word[1..]}" : word));
}
