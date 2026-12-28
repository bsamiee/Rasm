using System.Collections.Generic;
using System.Globalization;
using System.Text.Json.Nodes;
using Rasm.Imaging;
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
        Content = static (snapshot, _, _, _) => snapshot.Targets.Head.Bind(design => design.Library.ToOption().Map(library =>
            Seq("formed", "weathered").Map<Row<MaterialDesign>>(place => Chain(design, library, place, Titled(place)))
                .Add(Authored("fields", "Named fields")))).IfNone([]),
    };

    // --- [STEPS]

    private static Group<MaterialDesign> Chain(MaterialDesign design, MaterialLibrary library, string place, string name)
        => new(design.Chain(place).Map<Row<MaterialDesign>>(step => Step(design, library, step))) {
            Key = new Key.Named(place), Name = name, Actions = [Added(library, place)],
        };

    private static Group<MaterialDesign> Step(MaterialDesign design, MaterialLibrary library, MaterialStep step) {
        string place = step.Place;
        return new([
            Edited($"{place}.name", "Name", state => state.Step(place).Bind(static current => current.Name),
                (state, name) => state.Named(place, name), new Domain<string>.Any()),
            .. Input(second: false),
            .. Input(second: true),
            .. Presets(place, $"{place}.base", step.Stage, "Preset").ToSeq(),
            .. Rows(library, step, ""),
        ]) {
            Name = step.Name.Map(name => $"{step.Stage.Name} · {name}").IfNone(step.Stage.Name),
            Key = new Key.Named(place), Actions = [Row.Change<MaterialDesign>("Remove", state => state.Edit(place, value: null))],
        };

        Seq<Row<MaterialDesign>> Input(bool second) {
            (string key, Option<MaterialStep> source) = second ? ("with", step.Second) : ("on", step.Before);
            string label = Titled(key);
            string at = $"{place}.{key}";
            string prefix = second ? $"{at}[" : $"{place}.";
            Seq<string> names = design.Steps.TakeWhile(prior => prior != step && !prior.Place.StartsWith(prefix, StringComparison.Ordinal))
                .Choose(static prior => prior.Name).Strict();
            Seq<Row<MaterialDesign>> inline = design.Chain(at).IsEmpty switch {
                true => [],
                false => [Chain(design, library, at, label)],
            };
            return (second, source.IsNone, names.IsEmpty) switch {
                (true, true, _) or (_, _, true) => inline,
                _ => inline.Add(Row.Choose<MaterialDesign, string>(source.Bind(static prior => prior.Name).Map(name => $"{label} {name}").IfNone(label),
                    _ => names, (state, name) => state.Edit(at, JsonValue.Create(name))) with { Key = new Key.Named($"{at}.name") }),
            };
        }
    }

    private static Offer<MaterialDesign, (MaterialStage Stage, Option<MaterialStage> Second)> Added(MaterialLibrary library, string place)
        => Row.Choose<MaterialDesign, (MaterialStage Stage, Option<MaterialStage> Second)>("Add",
            _ => library.Stages.Filter(stage => place is not "weathered" || stage.Role is material_role.wear or material_role.join)
                .Bind<(MaterialStage, Option<MaterialStage>)>(stage => stage.Surfaces switch {
                    2 => library.Stages.Filter(static other => other.Role is material_role.substance && other.Surfaces is 1).Map(other => (stage, Some(other))),
                    _ => [(stage, None)],
                }),
            (design, choice) => design.Edit(string.Create(CultureInfo.InvariantCulture, $"{place}[{design.Chain(place).Count}]"),
                MaterialDesign.Declared(choice.Stage, choice.Second))) with {
            Key = new Key.Named($"{place}[]"),
            Face = static (_, choice) => new Item<(MaterialStage, Option<MaterialStage>)>(choice.Second.IfNone(choice.Stage).Name) {
                Section = choice.Second.Map(_ => choice.Stage.Name).IfNone(() => Titled(choice.Stage.Role.ToString())),
            },
        };

    private static Option<Row<MaterialDesign>> Presets(string place, string edit, MaterialStage stage, string name)
        => stage.Presets.IsEmpty switch {
            true => None,
            false => Edited(edit, name, design => design.Base(place), (design, preset) => design.Edit(edit, JsonValue.Create(preset)),
                new Domain<string>.Offered(toSeq(stage.Presets).Map(static preset => preset.Name))) with {
                Face = (_, preset) => new Item<string>(Titled(preset)) { Section = stage.Preset(preset).Bind(static held => held.Source) },
            },
        };

    // --- [CONTROLS]

    private static Seq<Row<MaterialDesign>> Rows(MaterialLibrary library, MaterialStep step, string within)
        => toSeq(step.Stage.Parameters).Filter(parameter => Directly(within, parameter.Path)).Bind(parameter => Controls(step, parameter, within.Length))
            + toSeq(step.Stage.Parts).Filter(part => Directly(within, part.Path)).Bind(part => {
                string name = Titled(step.Names.GetValueOrDefault(part.Path, part.Path[within.Length..]));
                string place = $"{step.Place}.{part.Path}";
                return Presets(place, $"{place}.base", library.Parts[part.Part], name).ToSeq()
                    .Add(new Group<MaterialDesign>(Rows(library, step, $"{part.Path}.")) { Name = name, Key = new Key.Named($"{place}[]"), Folded = true });
            });

    private static bool Directly(string within, string path) => path.StartsWith(within, StringComparison.Ordinal) && !path.AsSpan(within.Length).Contains('.');

    private static Seq<Row<MaterialDesign>> Controls(MaterialStep step, MaterialParameter parameter, int within) {
        string place = $"{step.Place}.{parameter.Path}";
        string name = Titled(parameter.Path[within..]);
        double factor = Factor(parameter.Unit);
        Seq<int> indices = toSeq(Enumerable.Range(0, parameter.Lanes));
        Seq<Field<MaterialDesign>> rows = parameter switch {
            { Color: true } => Held("", name, static lanes => Some(MaterialParameter.ReadColor(lanes)),
                (_, color) => parameter.Encode(parameter.ColorLanes(color)), new Domain<Unicolour>.Any())
                .Cons(toSeq(Enumerable.Range(3, parameter.Lanes - 3)).Map(lane => Number(lane, Indexed(lane), parameter.Meaning))),
            { Cases: { IsEmpty: false } cases } => [Held("", name, lanes => parameter.Choice(lanes[0]),
                (_, choice) => parameter.Encode(choice), new Domain<string>.Offered(toSeq(cases).Map(static held => held.Name)))],
            { Lanes: 1 } => [Number(0, "", name)],
            _ => indices.Map(lane => Number(lane, Indexed(lane), Title(lane))),
        };
        return step.IsVaried(parameter) switch {
            true when indices.Exists(lane => !step.IsVaried(parameter, lane)) => indices.Map(Independent),
            true => [Authored(place, name)],
            false => rows.Map<Row<MaterialDesign>>((field, index) => index switch {
                0 when parameter.CanVary => field with { Folded = Some(new Group<MaterialDesign>(Authored(place, "Value or field"))) },
                _ => field,
            }),
        };

        string Title(int lane) => $"{name} {(parameter.Color ? "RGBA" : "XYZW")[lane]}";

        Row<MaterialDesign> Independent(int lane) {
            string at = string.Concat(place, Indexed(lane));
            return step.IsVaried(parameter, lane) ? Authored(at, Title(lane))
                : Edited(at, Title(lane), design => Now(design).Filter(held => !held.IsVaried(parameter, lane))
                    .Map(held => parameter.Read(held.Controls.AsSpan())[lane] * factor),
                    (design, next) => design.Edit(at, parameter.Encode(next / factor)), new Domain<double>.Measured(Scaled(parameter)));
        }

        Field<MaterialDesign> Number(int lane, string suffix, string title)
            => Held(suffix, title, lanes => Some(lanes[lane] * factor),
                (design, shown) => parameter.Encode(Current(design).IfNone(() => design.Standard(step, parameter)).SetItem(lane, shown / factor)),
                new Domain<double>.Measured(Scaled(parameter)));

        Field<MaterialDesign, T> Held<T>(string suffix, string title, Func<Arr<double>, Option<T>> read, Func<MaterialDesign, T, Fin<JsonNode>> write, Domain<T> domain) where T : notnull
            => new(Edited(string.Concat(place, suffix), title, design => Current(design).Bind(read),
                (design, next) => write(design, next).Bind(value => design.Edit(place, value)), domain).Member with {
                Default = Some<Func<MaterialDesign, Option<T>>>(design => read(design.Standard(step, parameter))),
            }) { Help = Some(parameter.Meaning) };

        static string Indexed(int lane) => string.Create(CultureInfo.InvariantCulture, $"[{lane}]");

        Option<MaterialStep> Now(MaterialDesign design) => design.Step(step.Place);

        Option<Arr<double>> Current(MaterialDesign design) => Now(design).Bind(held => held.Lanes(parameter));
    }

    private static Field<MaterialDesign, string> Authored(string place, string name)
        => Edited($"{place}.expression", name, design => design.Expression(place), (design, text) =>
            Try.lift(() => Optional(JsonNode.Parse(text))).Run().MapFail(error => Fault.Of(ImagingReason.Malformed, place, inner: error))
                .Bind(value => value.Match(Some: stated => design.Edit(place, stated), None: () => design.Edit(place, value: null))), new Domain<string>.Any());

    private static Field<MaterialDesign, T> Edited<T>(string key, string name, Func<MaterialDesign, Option<T>> read, Func<MaterialDesign, T, Fin<MaterialDesign>> write, Domain<T> domain) where T : notnull
        => Row.Of(name, read, write, _ => domain, new Key.Named(key));

    // --- [UNITS]

    private static Scale Unit(parameter_unit unit) {
        return unit switch {
            parameter_unit.one or parameter_unit.drawing => Scale.Free,
            parameter_unit.meter => Scale.Length,
            parameter_unit.micrometer => Scale.Of(LengthUnit.Micrometer),
            parameter_unit.per_meter => new Scale(new Notation.Spatial(-1)),
            parameter_unit.per_square_meter => new Scale(new Notation.Spatial(-2)),
            parameter_unit.radian => Scale.Angle,
            parameter_unit.second => Scale.Of(DurationUnit.Second),
            parameter_unit.year => Scale.Of(DurationUnit.Year365),
            parameter_unit.hertz => Scale.Of(FrequencyUnit.Hertz),
            parameter_unit.per_second => Scale.Of(FrequencyUnit.PerSecond),
            parameter_unit.meter_per_second => Scale.Of(SpeedUnit.MeterPerSecond),
            parameter_unit.millimeter_per_hour => Scale.Of(SpeedUnit.MillimeterPerHour),
            parameter_unit.meter_per_second_squared => Scale.Of(AccelerationUnit.MeterPerSecondSquared),
            parameter_unit.square_meter_per_second => Scale.Of(KinematicViscosityUnit.SquareMeterPerSecond),
            parameter_unit.radian_per_second => Scale.Of(RotationalSpeedUnit.DegreePerSecond),
            parameter_unit.kilogram_per_meter => Scale.Of(LinearDensityUnit.MilligramPerMeter),
            parameter_unit.kilogram_per_square_meter => Scale.Of(AreaDensityUnit.GramPerSquareMeter),
            parameter_unit.kilogram_per_cubic_meter => Scale.Of(DensityUnit.KilogramPerCubicMeter),
            parameter_unit.kilogram_per_meter_to_the_fourth => Named("kg/m⁴"),
            parameter_unit.square_meter_per_kilogram => Named("m²/kg"),
            parameter_unit.milligram_per_square_meter_day => Named("mg/(m²·d)"),
            parameter_unit.newton_per_meter => Scale.Of(ForcePerLengthUnit.NewtonPerMeter),
            parameter_unit.newton_per_cubic_meter => Scale.Of(SpecificWeightUnit.NewtonPerCubicMeter),
            parameter_unit.pascal => Scale.Of(PressureUnit.Pascal),
            parameter_unit.pascal_second => Scale.Of(DynamicViscosityUnit.PascalSecond),
            parameter_unit.kelvin => Scale.Of(TemperatureUnit.Kelvin),
            parameter_unit.per_kelvin => Named("1/K"),
            parameter_unit.joule => Scale.Of(EnergyUnit.Joule),
            parameter_unit.joule_per_square_meter => Scale.Of(IrradiationUnit.JoulePerSquareMeter),
            parameter_unit.joule_per_kilogram => Scale.Of(SpecificEnergyUnit.JoulePerKilogram),
            parameter_unit.joule_per_kilogram_kelvin => Scale.Of(SpecificEntropyUnit.JoulePerKilogramKelvin),
            parameter_unit.watt_per_square_meter => Scale.Of(IrradianceUnit.WattPerSquareMeter),
            parameter_unit.watt_per_cubic_meter => Scale.Of(PowerDensityUnit.WattPerCubicMeter),
            parameter_unit.watt_per_steradian => Named("W/sr"),
            parameter_unit.watt_per_square_meter_steradian => Named("W/(m²·sr)"),
            parameter_unit.watt_per_cubic_meter_steradian => Named("W/(m³·sr)"),
            parameter_unit.candela_per_square_meter => Scale.Of(LuminanceUnit.CandelaPerSquareMeter),
            parameter_unit.stop => new Scale(new Notation.Number(1) { Signed = true, Suffix = " EV" }),
            parameter_unit.short_side => Scale.Of(RatioUnit.Percent),
            parameter_unit.pixel => Named("px"),
        };

        static Scale Named(string symbol) => new(new Notation.Number { Suffix = $" {symbol}" });
    }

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
        => string.Join(' ', name.Split(['_', '[', ']'], StringSplitOptions.RemoveEmptyEntries)
            .Select(static (word, index) => int.TryParse(word, CultureInfo.InvariantCulture, out int place) ? (place + 1).ToString(CultureInfo.InvariantCulture) : index is 0 ? $"{char.ToUpperInvariant(word[0])}{word[1..]}" : word));
}
