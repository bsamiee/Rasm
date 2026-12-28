using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Text.Json.Nodes;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Files;
using Rasm.Imaging.Shading;
using UnitsNet;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
[Description("How an editor groups the controls of a design")]
public sealed partial class MaterialGrouping {
    [Description("By stage, in the order they form")]
    public static readonly MaterialGrouping Stage = new();

    [Description("By what they are about, as joints, color, relief, light and age")]
    public static readonly MaterialGrouping Subject = new();
}

[Description("Entry of a list as an editor holds it: the design it stands in, and its number there")]
public sealed record MaterialRow([property: KeyAttribute] Key Id, MaterialDesign Design, int Number);

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Every control of a design as rows an editor shows: names, units, limits, presets and fields to follow, all as the listing states them")]
public static class MaterialControls {
    [Description("How the values one lane of a field gives spread over the object at hand. A curve is drawn over it, and a point can stand at a share of the surface")]
    public delegate Option<IDistribution> Spread(string field, field_lane lane);

    private static readonly Spread s_even = static (_, _) => None;

    [Description("Named state an editor works in, none for the design as made. Edits go to that state and leave the others as they are")]
    public static Field<MaterialDesign, Option<string>> State { get; } = Row.Of<MaterialDesign, Option<string>>("State", static held => Some(held.State),
        static (held, state) => state.Match<Fin<MaterialDesign>>(Some: held.In, None: () => held.Whole()),
        static held => new Domain<Option<string>>.Offered([None, .. held.States.Map(static state => Some(state.Name))])) with {
        Face = static (_, state) => new Item<Option<string>>(state.IfNone("As made")),
    };

    public static Group<MaterialDesign> Of(MaterialGrouping grouping, Spread? spread = null)
        => new() {
            Content = (snapshot, _) => snapshot.Targets.Head.Filter(static design => design.Library.IsSucc).ToSeq().Bind(design =>
                grouping.Switch((Design: design, Spread: spread ?? s_even),
                    stage: static state => Staged(state.Design, state.Spread),
                    subject: static state => Grouped(state.Design, state.Spread))),
        };

    [Description("The one control at a path of a stage")]
    internal static Option<Field<MaterialDesign>> Field(MaterialStep step, string path)
        => step.Placed(path).Bind(place => MaterialDrawings.Of(step, place).Map<Field<MaterialDesign>>(static drawn => drawn) || Fields(step, place, place.Title, s_even).Head);

    internal static Key KeyOf(string step, string path) => new Key.Path([new Key.Named(step), new Key.Named(path)]);

    [Description("What a control calls an entry: its name, or [2] for the third where it has none")]
    internal static string Called(Option<string> name, int index) => name.IfNone(() => string.Create(CultureInfo.InvariantCulture, $"[{index}]"));

    [Description("Number the native library knows an unnamed entry by, counted from 1, and 0 for none")]
    internal static Option<int> Numbered(string name) => name switch {
        "" => Some(0),
        ['[', .. var index, ']'] => parseInt(index).Map(static at => at + 1),
        _ => None,
    };

    internal static Seq<Option<string>> Names(MaterialStep step, string list) => toSeq(Enumerable.Range(0, step.Count(list))).Map(number => step.Entry($"{list}[{number}]").Bind(static entry => entry.Name)).Strict();

    internal static string PathOf(Key key) => key is Key.Path { Segments: [_, Key.Named { Name: var path }] } ? path : "";

    [Description("Surfaces a stage takes, the one it starts from first")]
    internal static Seq<(Func<string, StageList> List, string Title, Func<MaterialStep, Option<MaterialStep>> Source)> Inputs { get; } = [
        (StageList.On, "Starts from", static step => step.Before),
        (StageList.With, "Joined with", static step => step.Second),
    ];

    internal static Option<MaterialOrigin> Origin(MaterialStep step, string path)
        => step.Lanes(path).Map(lanes => (step.States(path), step.Standard(path)) switch {
            (true, _) or (_, { IsNone: true }) => MaterialOrigin.Author,
            (_, var standard) when standard == Some(lanes) => MaterialOrigin.Preset,
            _ => MaterialOrigin.Earlier,
        });

    // --- [GROUPS]

    private static Seq<Row<MaterialDesign>> Staged(MaterialDesign design, Spread spread)
        => Shared(design, spread).Cons(Seq((StageList.Formed, "Formed"), (StageList.Weathered, "Weathered")).Map<Row<MaterialDesign>>(list => Listed(design, list.Item1, list.Item2, spread))
            + design.Steps.Choose(static step => step.Place.StartsWith("chains.", StringComparison.Ordinal) ? Some(step.Place.Split('.')[1]) : None).Distinct()
                .Map<Row<MaterialDesign>>(chain => new Group<MaterialDesign>(Laid(design, $"chains.{chain}.stages", spread)) { Name = chain, Key = new Key.Named(chain) }));

    private static Seq<Row<MaterialDesign>> Grouped(MaterialDesign design, Spread spread) {
        Seq<(MaterialStep Step, Option<parameter_subject> Subject, Row<MaterialDesign> Row)> rows = toSeq((design.Steps + design.Fields).DistinctBy(static step => step.Place))
            .Bind(step => Record(step, step.Stage, "", flat: true, spread).Map(held => (step, held.Subject, held.Row))).Strict();
        return Shared(design, spread).Cons(toSeq(Enum.GetValues<parameter_subject>()).Choose(subject => rows.Filter(row => row.Subject == Some(subject)).Strict() switch {
            [] => None,
            var about => Some<Row<MaterialDesign>>(new Group<MaterialDesign>(toSeq(about.GroupBy(static row => row.Step.Key)).Map<Row<MaterialDesign>>(static held =>
                new Group<MaterialDesign>(toSeq(held).Map(static row => row.Row)) { Name = held.First().Step.Title, Key = new Key.Named(held.Key) })) {
                Name = Titled(subject.ToString()), Key = new Key.Named(subject.ToString()),
            }),
        }));
    }

    [Description("Named fields, single values first. Any control can follow them")]
    private static Row<MaterialDesign> Shared(MaterialDesign design, Spread spread)
        => new Group<MaterialDesign>(toSeq(design.Fields.Filter(static field => field.Name.IsSome).OrderByDescending(static field => field.Record<field_value>().IsSome))
            .Map<Row<MaterialDesign>>(field => Stage(design, field, spread))) {
            Name = "Shared", Key = new Key.Named("fields"),
            Actions = [Row.Choose<MaterialDesign, (MaterialRecord Record, Option<MaterialPreset> Preset)>("Add field",
                static held => Offered(held, static role => role is material_role.field),
                static (held, choice) => held.Edit(MaterialEdit.Field(Unused(held, choice.Record.Title), choice.Record, choice.Preset))) with { Face = Faced }],
        };

    private static Group<MaterialDesign> Listed(MaterialDesign design, StageList list, string name, Spread spread)
        => new(Laid(design, list.Place, spread)) {
            Name = name, Key = new Key.Named(list.Place),
            Actions = [Row.Choose<MaterialDesign, (MaterialRecord Record, Option<MaterialPreset> Preset)>("Add stage",
                static held => Offered(held, static role => role is not material_role.field and not material_role.part),
                (held, choice) => held.Edit(MaterialEdit.Add(Unused(held, choice.Record.Title), choice.Record, choice.Preset, list))) with { Face = Faced }],
        };

    private static Seq<Row<MaterialDesign>> Laid(MaterialDesign design, string list, Spread spread)
        => toSeq(design.Steps.Filter(step => step.Place.StartsWith($"{list}[", StringComparison.Ordinal) && step.Place.IndexOf(']', list.Length) == step.Place.Length - 1)
            .DistinctBy(static step => step.Place)).Map<Row<MaterialDesign>>(step => Stage(design, step, spread));

    private static Group<MaterialDesign> Stage(MaterialDesign design, MaterialStep step, Spread spread) {
        string key = step.Key;
        return new([
            Named(key, step),
            .. Preset(step, "", step.Stage).ToSeq(),
            .. Inputs.Take(step.Stage.Surfaces).Bind(input => Input(input.List(step.Place), input.Title, input.Source(step))),
            .. Record(step, step.Stage, "", flat: false, spread).Map(static held => held.Row),
        ]) {
            Name = step.Title, Key = new Key.Named(key), Help = step.Stage.Meaning,
            Actions = [
                Row.Change<MaterialDesign>("Remove", held => held.Edit(MaterialEdit.Remove(key))),
                Row.Change<MaterialDesign>("Take today's presets", held => held.Edit(MaterialEdit.Update(key))) with { Shown = Moved },
                Row.Change<MaterialDesign>("Keep as it is", held => held.Edit(MaterialEdit.Keep(key))) with { Shown = Moved },
            ],
        };

        bool Moved(MaterialDesign held) => held.Step(key).Exists(static now => now.Moved);

        Seq<Row<MaterialDesign>> Input(StageList list, string name, Option<MaterialStep> source) {
            Seq<string> named = toSeq(design.Steps.TakeWhile(prior => !string.Equals(prior.Place, step.Place, StringComparison.Ordinal))).Choose(static prior => prior.Name).Distinct().Strict();
            string slot = $"{key}{list.Place[step.Place.Length..]}";
            return [
                Row.Of<MaterialDesign, string>(name, _ => source.Bind(static prior => prior.Name), (held, wanted) => held.Edit(MaterialEdit.Choose(slot, wanted)),
                    _ => new Domain<string>.Offered(named), KeyOf(key, list.Place)),
                .. Some(Listed(design, list, name, spread)).Filter(static branch => !branch.Rows.IsEmpty).ToSeq(),
            ];
        }
    }

    private static Seq<(MaterialRecord Record, Option<MaterialPreset> Preset)> Offered(MaterialDesign design, Func<material_role, bool> fits)
        => design.Library.Map(static library => library.Listing.Records).IfFail([]).Filter(record => record.Role.Exists(fits))
            .Bind(static record => record.Presets.IsEmpty ? Seq((record, Option<MaterialPreset>.None)) : record.Presets.Map(preset => (record, Some(preset))));

    private static Item<(MaterialRecord Record, Option<MaterialPreset> Preset)> Faced(MaterialDesign _, (MaterialRecord Record, Option<MaterialPreset> Preset) choice)
        => new(choice.Preset.Map(static preset => preset.Title).IfNone(choice.Record.Title)) {
            Section = choice.Record.Title, Note = choice.Record.Meaning, Terms = choice.Record.Synonyms + choice.Preset.Map(static preset => preset.Synonyms).IfNone([]),
        };

    private static string Unused(MaterialDesign design, string name)
        => toSeq(Enumerable.Range(1, design.Steps.Count + design.Fields.Count + 1)).Map(number => number is 1 ? name : string.Create(CultureInfo.InvariantCulture, $"{name} {number}"))
            .Find(wanted => design.Step(wanted).IsNone).IfNone(name);

    // --- [RECORDS]

    private static Seq<(Option<parameter_subject> Subject, Row<MaterialDesign> Row)> Record(MaterialStep step, MaterialRecord record, string within, bool flat, Spread spread)
        => step.Members(record, within).Bind(parameter => step.Placed(MaterialMembers.Joined(within, parameter.Name)).ToSeq().Bind(place => Member(step, place, flat, spread)));

    private static Seq<(Option<parameter_subject> Subject, Row<MaterialDesign> Row)> Member(MaterialStep step, MaterialPlace place, bool flat, Spread spread) {
        string title = flat ? place.Title : place.Parameter.Title;
        return MaterialDrawings.Of(step, place).Map(field => Seq((place.Subject, (Row<MaterialDesign>)field))).IfNone(() => (step.Inside(place.Parameter), place.Parameter) switch {
            ( { IsSome: true } inner, MaterialParameter.Rows or { Count.IsSome: true }) => inner.ToSeq().Map(row => (place.Subject, (Row<MaterialDesign>)List(step, place, row, title, spread))),
            ( { IsSome: true } inner, _) when flat => inner.ToSeq().Bind(part => Record(step, part, place.Path, flat, spread)),
            ( { IsSome: true } inner, _) => inner.ToSeq().Map(part => (place.Subject, (Row<MaterialDesign>)new Group<MaterialDesign>(
                [.. Preset(step, place.Path, part).ToSeq(), .. Record(step, part, place.Path, flat, spread).Map(static held => held.Row)]) {
                Name = title, Key = KeyOf(step.Key, place.Path), Help = place.Parameter.Meaning, Folded = true,
            })),
            _ => Entered(step, place, title, spread).Map(field => (place.Subject, (Row<MaterialDesign>)field)),
        });
    }

    [Description("Controls of a member, those of each entry where it is an array")]
    private static Seq<Field<MaterialDesign>> Entered(MaterialStep step, MaterialPlace place, string title, Spread spread)
        => place.Parameter.Count.Match(
            Some: count => toSeq(Enumerable.Range(0, count)).Choose(entry => step.Placed($"{place.Path}[{entry}]"))
                .Bind(entry => Fields(step, entry, string.Create(CultureInfo.InvariantCulture, $"{title} {entry.Entry.IfNone(0) + 1}"), spread)),
            None: () => Fields(step, place, title, spread));

    private static Field<MaterialDesign, string> Named(string key, MaterialStep step)
        => Row.Of<MaterialDesign, string>("Name", held => held.Step(key).Map(static now => now.Name.IfNone("")), (held, name) => held.Edit(MaterialEdit.Rename(key, name)),
            static _ => new Domain<string>.Text(new TextRules { Placeholder = "Lets edits, and stages that take this surface, refer to it" }), KeyOf(step.Key, "name"));

    private static Option<Row<MaterialDesign>> Preset(MaterialStep step, string path, MaterialRecord record) {
        string place = path.Length is 0 ? step.Key : $"{step.Key}.{path}";
        return record.Presets.IsEmpty ? None : Row.Of<MaterialDesign, string>("Preset", held => held.Step(step.Key).Bind(now => now.Entry(path)).Bind(static entry => entry.Base),
            (held, preset) => held.Edit(MaterialEdit.Preset(place, preset)), _ => new Domain<string>.Offered(record.Presets.Map(static preset => preset.Name).Strict()), KeyOf(step.Key, $"{path}.base")) with {
            Face = (_, name) => record.Preset(name).Map(static preset => new Item<string>(preset.Title) { Section = preset.Family, Note = preset.Source, Terms = preset.Synonyms }).IfNone(() => new Item<string>(name)),
        };
    }

    // --- [LISTS]

    private static Items<MaterialDesign, MaterialRow> List(MaterialStep step, MaterialPlace place, MaterialRecord record, string title, Spread spread) {
        (string key, string path) = (step.Key, place.Path);
        string list = $"{key}.{path}";
        MaterialRows rows = new(step.Listing, key, path, record);
        Option<string> share = record.Parameters.Find(static parameter => parameter is MaterialParameter.Number { Share: true }).Map(static parameter => parameter.Name);
        return Row.Each<MaterialDesign, MaterialRow>(title, held => held.Step(key).Map(now => Entries(held, now)), Arranged, KeyOf(key, path)) with {
            Help = place.Parameter.Meaning,
            Identity = Some<Func<MaterialRow, Key>>(static row => row.Id),
            Face = (_, row) => row.Design.Step(key).Map(now => new Item<MaterialRow>(Called(now, row.Number)) {
                Note = now.Entry($"{path}[{row.Number}]").Bind(static entry => entry.Base).Bind(record.Preset).Map(static preset => preset.Title),
                Body = [new Group<MaterialDesign>(Inside(now, row.Number)).Under<MaterialRow>(static held => Some(held.Design), static (held, next) => held with { Design = next })],
            }).IfNone(() => new Item<MaterialRow>(title)),
            Weight = share.Map<Func<MaterialDesign, MaterialRow, float>>(_ => (_, row) => rows.Weights(row.Design).Bind(shares => shares.Rows.At(row.Number)).Map(static share => (float)share.Part).IfNone(0f)),
            Added = Row.Choose<MaterialDesign, Option<MaterialPreset>>("Add", _ => record.Presets.IsEmpty ? [None] : record.Presets.Map(static preset => Some(preset)),
                (held, preset) => held.Edit(MaterialEdit.Stated($"{list}[]", ("base", MaterialEdit.Text(preset.Map(static chosen => chosen.Name)))))) with {
                Face = (_, preset) => new Item<Option<MaterialPreset>>(preset.Map(static chosen => chosen.Title).IfNone(record.Title)) { Section = preset.Map(static chosen => chosen.Family) },
            },
        };

        string Called(MaterialStep now, int number) => now.Entry($"{path}[{number}]").Bind(static entry => entry.Name).IfNone(() => string.Create(CultureInfo.InvariantCulture, $"{record.Title} {number + 1}"));

        Seq<MaterialRow> Entries(MaterialDesign held, MaterialStep now)
            => toSeq(Enumerable.Range(0, now.Count(path))).Map(number => new MaterialRow(
                now.Entry($"{path}[{number}]").Bind(static entry => entry.Name).Map<Key>(static name => new Key.Named(name)).IfNone(() => new Key.Ordinal((uint)number)), held, number)).Strict();

        Seq<Row<MaterialDesign>> Inside(MaterialStep now, int number) {
            string entry = $"{path}[{number}]";
            return [
                Row.Of<MaterialDesign, string>("Name", held => held.Step(key).Map(current => current.Entry(entry).Bind(static found => found.Name).IfNone("")),
                    (held, name) => held.Edit(MaterialEdit.Rename($"{list}[{number}]", name)), key: KeyOf(key, $"{entry}.name")),
                .. Preset(now, entry, record).ToSeq(),
                .. share.Map<Row<MaterialDesign>>(_ => Row.Of<MaterialDesign, double>("Share", held => rows.Weights(held).Bind(shares => shares.Rows.At(number)).Map(static row => row.Part),
                    (held, part) => rows.Weights(held).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(list))).Bind(shares => shares.With(number, part)).Bind(shares => held.Edit(rows.Weigh(shares))),
                    static _ => new Domain<double>.Measured(Scale.Percent), KeyOf(key, $"{entry}.part")) with { Help = "Part of the whole. The others give way in proportion" }).ToSeq(),
                .. Record(now, record, entry, flat: false, spread).Map(static held => held.Row),
            ];
        }

        Fin<MaterialDesign> Arranged(MaterialDesign held, Seq<MaterialRow> wanted) {
            int count = held.Step(key).Map(now => now.Count(path)).IfNone(0);
            Seq<int> present = toSeq(Enumerable.Range(0, count));
            Seq<int> kept = present.Filter(number => wanted.Exists(row => row.Number == number)).Strict();
            MaterialEdit removals = present.Filter(number => !kept.Exists(other => other == number)).Rev().Fold(MaterialEdit.Empty, (edits, number) => edits + MaterialEdit.Remove($"{list}[{number}]"));
            (MaterialEdit edits, _) = wanted.Map(static (row, at) => (row.Number, At: at)).Fold((Edits: removals, Order: kept), (state, row) =>
                state.Order.Map(static (number, at) => (Number: number, At: at)).Find(entry => entry.Number == row.Number).Filter(entry => entry.At != row.At).Match(
                    Some: entry => (state.Edits + MaterialEdit.Move($"{list}[{entry.At}]", $"{list}[{row.At}]"),
                        (state.Order.Take(row.At).Add(row.Number) + state.Order.Skip(row.At).Filter(number => number != row.Number)).Strict()),
                    None: () => state));
            return wanted.Find(row => row.Design != held).Map(static row => row.Design).IfNone(held).Edit(edits);
        }
    }

    // --- [FIELDS]

    private static Seq<Field<MaterialDesign>> Fields(MaterialStep step, MaterialPlace place, string title, Spread spread) {
        (string key, string path) = (step.Key, place.Path);
        string at = $"{key}.{path}";
        Seq<string> section = Sectioned(step, place);
        return place.Parameter switch {
            MaterialParameter.Color color when place.Lane.IsNone && !step.Numbers(path).Exists(static held => held.Divided) => [
                Driven(Colored(color), new Domain<Unicolour>.Any(), title, None), .. toSeq(Enumerable.Range(3, int.Max(0, color.Lanes - 3))).Bind(Lane),
            ],
            MaterialParameter.Choice { Flags: true } choice => choice.Cases.Map<Field<MaterialDesign>>(Flagged),
            MaterialParameter.Choice choice => [Driven(new MaterialControl<MaterialCase>(key, path, static held => [held.Value], lanes => choice.Cases.Find(held => Seq((double)held.Value) == lanes)),
                new Domain<MaterialCase>.Offered(choice.Cases), title, Some<Func<MaterialCase, Item<MaterialCase>>>(static held => new(held.Title) { Note = held.Meaning })) ],
            MaterialParameter.Entry entry => [Choosing("None", now => Around(now, place, entry.List).Map(list => Names(now, list)).IfNone([]))],
            MaterialParameter.Surface => [Choosing("The one below", static now => now.Earlier.Map(static prior => prior.Name))],
            MaterialParameter.Field => [Choosing("None", static now => now.Fields.Map(static field => field.Name))],
            MaterialParameter.Word => [Own(Row.Of<MaterialDesign, string>(title, held => held.Word($"{step.Place}.{path}"), (held, word) => held.Edit(MaterialEdit.Choose(at, word)), key: KeyOf(key, path)))],
            MaterialParameter.Valued { Lanes: > 1 } vector when place.Lane.IsNone => toSeq(Enumerable.Range(0, vector.Lanes)).Bind(Lane),
            MaterialParameter.Valued valued => [Driven(new MaterialControl<double>(key, path, static value => [value], static lanes => lanes.Head),
                new Domain<double>.Measured(Scaled(valued, valued.Scalar is not parameter_scalar.float32)), title, None)],
            MaterialParameter.Picture => [Own(Row.Of<MaterialDesign, string>(title, held => held.Images.Find(image => string.Equals(image.Place, $"{step.Place}.{path}", StringComparison.Ordinal)).Map(static image => image.Path),
                (held, file) => held.Edit(MaterialEdit.Picture(at, file)), static _ => new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [("Pictures", toSeq(ImageFile.Extensions).Strict())] }), KeyOf(key, path)))],
            MaterialParameter.Guide guide => [Guided(guide)],
            MaterialParameter.Response { Lanes: >= 3 } response => [Curved(Colored(new MaterialParameter.Color { Name = response.Name, Title = response.Title, Offset = 0, Lanes = response.Lanes }))],
            MaterialParameter.Response => [Curved(new MaterialControl<double>(key, path, static value => [value], static lanes => lanes.Head))],
            MaterialParameter.Part or MaterialParameter.Rows => [],
        };

        MaterialControl<Unicolour> Colored(MaterialParameter.Color color)
            => new(key, path, value => toSeq(color.To(value)), static lanes => lanes.Count >= 3 ? Some(MaterialParameter.Color.From(toArray(lanes))) : None);

        Seq<Field<MaterialDesign>> Lane(int lane)
            => step.Placed($"{path}[{lane}]").ToSeq().Bind(found => Fields(step, found,
                $"{title} {(place.Parameter is MaterialParameter.Valued valued ? valued.LaneNames.At(lane) : None).IfNone("XYZW"[lane].ToString())}", spread));

        Field<MaterialDesign, T> Own<T>(Field<MaterialDesign, T> field) where T : notnull => new(field.Member with { Section = section, Help = place.Parameter.Meaning }) { Face = field.Face };

        Field<MaterialDesign, Driven<T>> Driven<T>(MaterialControl<T> control, Domain<T> domain, string name, Option<Func<T, Item<T>>> face) where T : notnull {
            Field<MaterialDesign, Driven<T>> field = new(new Property<MaterialDesign, Driven<T>>(KeyOf(key, path), name, control.In) {
                Section = section,
                Help = place.Parameter.Meaning,
                Domain = design => domain.Driven(design.Step(key).ToSeq().Bind(now => Drivers(now, path, place.Parameter, spread))),
                Default = Some<Func<MaterialDesign, Option<Driven<T>>>>(design => control.Standard(design).Map(static value => new Driven<T>(value))),
                Write = Some<Func<MaterialDesign, Driven<T>, Fin<MaterialDesign>>>((design, value) => design.Edit(control.Set(value))),
            }) {
                Actions = [Row.Change<MaterialDesign>("Take today's preset", design => design.Edit(control.Reset())) with { Shown = design => control.Origin(design) == Some(MaterialOrigin.Earlier) }],
            };
            return face.Match(Some: faced => field with { Face = (_, held) => new Item<Driven<T>>(faced(held.Value).Name) { Note = faced(held.Value).Note } }, None: () => field);
        }

        Field<MaterialDesign> Flagged(MaterialCase held)
            => Own(Row.Of<MaterialDesign, bool>(held.Title, design => Bits(design).Map(bits => (bits & held.Value) == held.Value),
                (design, on) => design.Edit(MaterialEdit.Set(at, (Bits(design).IfNone(0L) & ~held.Value) | (on ? held.Value : 0L))), key: KeyOf(key, $"{path}.{held.Name}")));

        Option<long> Bits(MaterialDesign design) => design.Step(key).Bind(now => now.Lanes(path)).Bind(static lanes => lanes.Head).Map(static bits => (long)bits);

        Field<MaterialDesign> Choosing(string none, Func<MaterialStep, Seq<Option<string>>> names)
            => Own(Row.Of<MaterialDesign, string>(title,
                design => from now in design.Step(key)
                          from number in now.Lanes(path).Bind(static lanes => lanes.Head)
                          select number is 0d ? "" : Called(names(now).At((int)number - 1).Flatten(), (int)number - 1),
                (design, name) => design.Edit(Numbered(name)
                    .Match(Some: number => MaterialEdit.Json(at, () => JsonValue.Create(number)), None: () => MaterialEdit.Choose(at, name))),
                design => new Domain<string>.Offered(["", .. design.Step(key).Map(now => names(now).Map(Called)).IfNone([])]), KeyOf(key, path)) with {
                Face = (_, name) => new Item<string>(name.Length is 0 ? none : Numbered(name).Map(static number => number.ToString(CultureInfo.InvariantCulture)).IfNone(name)),
            });

        Field<MaterialDesign> Guided(MaterialParameter.Guide guide) {
            MaterialControl<double> control = new(key, path, static value => [value], static lanes => lanes.Head);
            return new Field<MaterialDesign, Driven<double>>(new Property<MaterialDesign, Driven<double>>(KeyOf(key, path), title, design => Read(design).Map(held =>
                new Driven<double>(held.Curve.Knots.Head.Bind(static knot => knot.Value.Head).IfNone(0d)) {
                    Followed = held.Curve.InUse ? [new Following<double>(held.Curve.Driver, control.Response(held.Curve))] : [], Follows = held.Curve.InUse,
                })) {
                Section = section,
                Help = guide.Meaning,
                Domain = design => new Domain<double>.Measured(Scaled(guide, whole: false)).Driven(design.Step(key).ToSeq().Bind(now => Drivers(now, path, guide, spread))),
                Write = Some<Func<MaterialDesign, Driven<double>, Fin<MaterialDesign>>>((design, value) => design.Edit(value.Following.Match(
                    Some: held => MaterialEdit.Stated(at, [("field", MaterialEdit.Text(FieldDriver.Read(held.Driver).Map(static driver => driver.Field))),
                        ("lane", MaterialEdit.Text(FieldDriver.Read(held.Driver).Bind(static driver => driver.Lane).Map(static lane => lane.ToString()))), .. control.Curved(held.Response)]),
                    None: () => MaterialEdit.Json(at, () => JsonValue.Create(value.Value))))),
            }) { Folded = new Group<MaterialDesign>(Extent(0, "Width"), Extent(1, "Height")) };

            Option<(StepCurve Curve, Seq<double> Extent)> Read(MaterialDesign design) => design.Step(key).Bind(now => now.Response(path));

            Field<MaterialDesign, double> Extent(int side, string name)
                => Row.Of<MaterialDesign, double>(name, design => Read(design).Bind(held => held.Extent.At(side)), (design, value) => design.Edit(MaterialEdit.Set($"{at}.extent",
                    Read(design).Map(static held => held.Extent).IfNone([0d, 0d]).Map((length, index) => index == side ? value : length))),
                    static _ => new Domain<double>.Measured(Scale.Length.Above(0d)), KeyOf(key, $"{path}.extent[{side}]")) with { Help = "Area the field is prepared over, 0 for all of it" };
        }

        Field<MaterialDesign> Curved<T>(MaterialControl<T> control) where T : notnull
            => Own(Row.Of<MaterialDesign, Response<T>>(title, design => design.Step(key).Bind(now => now.Response(path)).Map(held => control.Response(held.Curve)),
                (design, response) => design.Edit(MaterialEdit.Stated(at, control.Curved(response))), key: KeyOf(key, path)));
    }

    // --- [COMPARISON]

    [Description("""
        Every control of a record inside a stage, by its path from the record, through the entries its lists have.
        An entry is called by its name where it has one, and a choice of several cases is one control
        """)]
    internal static Seq<(string Path, Field<MaterialDesign> Field)> Leaves(MaterialStep step, MaterialRecord record, string within)
        => step.Members(record, within).Bind(parameter => {
            string at = MaterialMembers.Joined(within, parameter.Name);
            return step.Placed(at).Bind(place => MaterialDrawings.Of(step, place)).Map(drawn => Seq((Path: parameter.Name, Field: (Field<MaterialDesign>)drawn))).IfNone(() => step.Inside(parameter).Match(
                Some: inner => Parts(step, parameter, at).Bind(part => Leaves(step, inner, at + part).Map(held => (Path: MaterialMembers.Joined(parameter.Name + part, held.Path), held.Field))),
                None: () => step.Placed(at).ToSeq().Bind(place => (parameter is MaterialParameter.Choice { Flags: true } choice
                        ? Seq(Several(step, place, choice)) : Entered(step, place, parameter.Title, s_even))
                    .Bind(static field => field.Cons(field.Folded.ToSeq().Bind(static group => group.Rows).Choose(static row => row is Field<MaterialDesign> inner ? Some(inner) : None)))
                    .Map(field => (Path: parameter.Name + PathOf(field.Property.Key)[place.Path.Length..], Field: field)))));
        });

    [Description("Lists of a record inside a stage, by their paths from the record")]
    internal static Seq<string> Lists(MaterialStep step, MaterialRecord record, string within)
        => step.Members(record, within).Bind(parameter => step.Inside(parameter).ToSeq().Bind(inner => {
            string at = MaterialMembers.Joined(within, parameter.Name);
            Seq<string> inside = Parts(step, parameter, at).Bind(part => Lists(step, inner, at + part).Map(list => MaterialMembers.Joined(parameter.Name + part, list)));
            return step.Placed(at).Exists(place => MaterialDrawings.Of(step, place).IsSome) ? [] : Repeats(parameter) ? parameter.Name.Cons(inside) : inside;
        }));

    [Description("Ends of the paths of the entries a list holds, as .red or [2]")]
    internal static Seq<string> Entries(MaterialStep step, string list)
        => toSeq(Enumerable.Range(0, step.Count(list))).Map(number => step.Entry($"{list}[{number}]").Bind(static entry => entry.Name).Map(static name => $".{name}").IfNone($"[{number}]")).Strict();

    private static Seq<string> Parts(MaterialStep step, MaterialParameter parameter, string at) => Repeats(parameter) ? Entries(step, at) : [""];

    private static bool Repeats(MaterialParameter parameter) => parameter is MaterialParameter.Rows || parameter.Count.IsSome;

    private static Field<MaterialDesign> Several(MaterialStep step, MaterialPlace place, MaterialParameter.Choice choice) {
        (string key, string path) = (step.Key, place.Path);
        return new Field<MaterialDesign, Seq<MaterialCase>>(new Property<MaterialDesign, Seq<MaterialCase>>(KeyOf(key, path), choice.Title,
            design => design.Step(key).Bind(now => now.Lanes(path)).Bind(static lanes => lanes.Head)
                .Map(bits => choice.Cases.Filter(held => held.Value is not 0L && ((long)bits & held.Value) == held.Value).Strict())) {
            Section = Sectioned(step, place),
            Help = choice.Meaning,
            Write = Some<Func<MaterialDesign, Seq<MaterialCase>, Fin<MaterialDesign>>>((design, cases) =>
                design.Edit(MaterialEdit.Set($"{key}.{path}", cases.Fold(0L, static (bits, held) => bits | held.Value)))),
        }) { Face = static (_, cases) => new Item<Seq<MaterialCase>>(string.Join(", ", cases.Map(static held => held.Title))) };
    }

    // --- [PLACES]

    [Description("A list beside a member, or in the nearest record around it")]
    private static Option<string> Around(MaterialStep step, MaterialPlace place, string list)
        => Outer(place).Map(static outer => outer.Path).Add("").Choose(within => step.Placed(MaterialMembers.Joined(within, list)).Map(static found => found.Path)).Head;

    internal static Seq<string> Sectioned(MaterialStep step, MaterialPlace place)
        => step.Title.Cons(Outer(place).Rev().Map(outer => outer.Entry.Bind(_ => step.Entry(outer.Path)).Bind(static entry => entry.Name).IfNone(outer.Parameter.Title))).Strict();

    private static Seq<MaterialPlace> Outer(MaterialPlace place) => place.Within.Map(static outer => outer.Cons(Outer(outer))).IfNone([]);

    [Description("Fields a control can follow, and the one it follows now where it reads another lane of it or reads it elsewhere")]
    private static Seq<Driver> Drivers(MaterialStep step, string path, MaterialParameter parameter, Spread spread) {
        bool pieces = parameter is MaterialParameter.Valued { PerPiece: true };
        Seq<Driver> offered = step.Fields.Filter(field => field.Name.IsSome && !ReferenceEquals(field, step)).Map(field => Drive(field, FieldDriver.Of(field.Key,
            parameter.Lanes > 1 && field.Stage.Lanes > 1 ? field_lane.each : field_lane.x, pieces ? field_reach.piece : field_reach.texel), field.Title)).Strict();
        return (offered + step.Numbers(path).Map(static held => held.Curves).IfNone([]).Filter(curve => !offered.Exists(driver => driver.Key == curve.Driver))
            .Choose(curve => from held in FieldDriver.Read(curve.Driver)
                             from field in step.Fields.Find(field => string.Equals(field.Key, held.Field, StringComparison.Ordinal))
                             select Drive(field, curve.Driver, $"{field.Title}, {held.Lane.Map(static lane => lane.ToString()).IfNone("")}, {held.Reach}"))).Strict();

        Driver Drive(MaterialStep field, Key key, string name) => new(key, name) {
            Section = field.Stage.Title, Help = field.Stage.Meaning, Distribution = FieldDriver.Read(key).Bind(static held => held.Lane).Bind(lane => spread(field.Key, lane)),
            Scale = field.Record<field_value>().Map(static value => Scaled(value.unit, "", whole: false, Some(((double)value.least, (double)value.most)).Filter(static ends => ends.Item1 < ends.Item2))).IfNone(Scale.Free),
        };
    }

    // --- [UNITS]

    private static Scale Scaled(MaterialParameter parameter, bool whole)
        => Scaled(parameter.Unit, parameter.Code, whole, from low in parameter.UsualLeast || parameter.Least from high in parameter.UsualMost || parameter.Most where low < high select (low, high))
            .Within(parameter.Least.IfNone(double.NegativeInfinity), parameter.Most.IfNone(double.PositiveInfinity));

    private static Scale Scaled(parameter_unit unit, string code, bool whole, Option<(double Low, double High)> usual) {
        int decimals = usual.Map(static range => int.Clamp(2 - (int)double.Floor(double.Log10(range.High - range.Low)), 0, 6)).IfNone(2);
        return Quantity(unit).Map(static key => new Scale(Notation.Storing(key))).IfNone(() => (unit, whole) switch {
            (parameter_unit.one, true) => Scale.Count,
            (parameter_unit.one, _) => new Scale(new Notation.Number(decimals)),
            _ => new Scale(new Notation.Number(decimals) { Suffix = $" {code.Trim('{', '}').Replace('_', ' ')}" }),
        }) with { Usual = usual };
    }

    [Description("Unit of the units package for a unit of the records, none where the package has no such quantity")]
    private static Option<UnitKey> Quantity(parameter_unit unit)
        => unit switch {
            parameter_unit.meter => UnitKey.ForUnit(LengthUnit.Meter),
            parameter_unit.micrometer => UnitKey.ForUnit(LengthUnit.Micrometer),
            parameter_unit.per_meter => UnitKey.ForUnit(ReciprocalLengthUnit.InverseMeter),
            parameter_unit.per_square_meter => UnitKey.ForUnit(ReciprocalAreaUnit.InverseSquareMeter),
            parameter_unit.radian => UnitKey.ForUnit(AngleUnit.Radian),
            parameter_unit.second => UnitKey.ForUnit(DurationUnit.Second),
            parameter_unit.year => UnitKey.ForUnit(DurationUnit.Year365),
            parameter_unit.hertz => UnitKey.ForUnit(FrequencyUnit.Hertz),
            parameter_unit.meter_per_second => UnitKey.ForUnit(SpeedUnit.MeterPerSecond),
            parameter_unit.millimeter_per_hour => UnitKey.ForUnit(SpeedUnit.MillimeterPerHour),
            parameter_unit.meter_per_second_squared => UnitKey.ForUnit(AccelerationUnit.MeterPerSecondSquared),
            parameter_unit.square_meter_per_second => UnitKey.ForUnit(KinematicViscosityUnit.SquareMeterPerSecond),
            parameter_unit.radian_per_second => UnitKey.ForUnit(RotationalSpeedUnit.RadianPerSecond),
            parameter_unit.kilogram_per_meter => UnitKey.ForUnit(LinearDensityUnit.KilogramPerMeter),
            parameter_unit.kilogram_per_square_meter => UnitKey.ForUnit(AreaDensityUnit.KilogramPerSquareMeter),
            parameter_unit.kilogram_per_cubic_meter => UnitKey.ForUnit(DensityUnit.KilogramPerCubicMeter),
            parameter_unit.newton_per_meter => UnitKey.ForUnit(ForcePerLengthUnit.NewtonPerMeter),
            parameter_unit.newton_per_cubic_meter => UnitKey.ForUnit(SpecificWeightUnit.NewtonPerCubicMeter),
            parameter_unit.pascal => UnitKey.ForUnit(PressureUnit.Pascal),
            parameter_unit.pascal_second => UnitKey.ForUnit(DynamicViscosityUnit.PascalSecond),
            parameter_unit.kelvin => UnitKey.ForUnit(TemperatureUnit.Kelvin),
            parameter_unit.per_kelvin => UnitKey.ForUnit(CoefficientOfThermalExpansionUnit.PerKelvin),
            parameter_unit.joule => UnitKey.ForUnit(EnergyUnit.Joule),
            parameter_unit.joule_per_square_meter => UnitKey.ForUnit(IrradiationUnit.JoulePerSquareMeter),
            parameter_unit.joule_per_kilogram => UnitKey.ForUnit(SpecificEnergyUnit.JoulePerKilogram),
            parameter_unit.joule_per_kilogram_kelvin => UnitKey.ForUnit(SpecificEntropyUnit.JoulePerKilogramKelvin),
            parameter_unit.watt_per_square_meter => UnitKey.ForUnit(IrradianceUnit.WattPerSquareMeter),
            parameter_unit.candela_per_square_meter => UnitKey.ForUnit(LuminanceUnit.CandelaPerSquareMeter),
            _ => None,
        };

    private static string Titled(string name) => $"{char.ToUpperInvariant(name[0])}{name[1..]}";
}
