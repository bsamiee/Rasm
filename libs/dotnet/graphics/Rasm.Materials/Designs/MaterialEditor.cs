using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Nodes;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Files;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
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

[Description("""
    One lane of a property measured on the object at hand, as the rain that reaches a wall, which any control can follow. One that is followed joins the fields of the design by its name.
    A curve that follows it is drawn over how it spreads, and a point can stand at a share of the surface
    """)]
public sealed record MeasuredProperty(MaterialProperty Property, string Name) {
    public int Lane { get; init; }
    public Scale Scale { get => field ?? Property.Scale; init; }
    public Option<string> Help { get; init; }
    public Option<EmpiricalDistribution> Spread { get; init; }
}

[Description("Entry of a list as an editor holds it: the design it stands in, and its number there")]
internal sealed record MaterialRow(Key Id, MaterialDesign Design, int Number);

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("A design as rows a person edits: every control with its name, unit, limits, presets and fields to follow, all as the listing states them")]
public static class MaterialEditor {
    public static Group<MaterialDesign> Of(MaterialGrouping grouping, params Seq<MeasuredProperty> measures)
        => new() {
            Content = (snapshot, _) => snapshot.Targets.Head.Filter(static design => design.Library.IsSucc).ToSeq().Bind(design =>
                grouping.Switch(new Rows(design, measures), stage: static rows => rows.Staged, subject: static rows => rows.Grouped)),
        };

    [Description("Named states of a design: the one shown and edited, a new one from what is shown, its name, its approval, what it sets for itself, and its end")]
    public static Group<MaterialDesign> States(
        [Description("What a person calls the design itself, as As built")]
        string made, TimeProvider clock, Func<DateTimeOffset, string> approvedOn) => new(
        Row.Of<MaterialDesign, Option<string>>("State", static held => Some(held.State), static (held, state) => state.Match(Some: held.In, None: () => held.Whole()),
            static held => new Domain<Option<string>>.Offered([None, .. held.States.Map(static state => Some(state.Name))])) with {
            Shown = static held => !held.States.IsEmpty,
            Face = (held, state) => new Item<Option<string>>(state.IfNone(made)) { Note = Approved(held, state).Map(approvedOn) },
            Help = "Edits go to the state shown here. A change to the design itself reaches every state that did not set that value.",
        },
        Row.Of<MaterialDesign, string>("New state from this", static _ => Some(""), static (held, name) => name.Trim() switch {
            "" => held,
            var known when held.States.Exists(state => string.Equals(state.Name, known, StringComparison.Ordinal)) => held.In(known),
            var wanted => from shown in Stated(held, wanted, MaterialEdit.Approve(wanted, None))
                          from own in held.Whole().Differences(held)
                          from copied in own.Over(shown)
                          select copied,
        }, static _ => new Domain<string>.Text(new TextRules { Placeholder = "After 30 years" })) with {
            Help = "Type a name to keep the design as it is now beside the others. Naming one that exists shows it.",
        },
        Row.Of<MaterialDesign, string>("Name of this state", static held => held.State, static (held, name) => held.State.Filter(state => name.Trim() is { Length: > 0 } wanted && !string.Equals(wanted, state, StringComparison.Ordinal))
            .Match(Some: state => Stated(held, name.Trim(), MaterialEdit.Rename(Variant(state), name.Trim())), None: () => held)) with { Shown = static held => held.State.IsSome },
        Row.Of<MaterialDesign, bool>(nameof(Approved), static held => held.State.Map(state => Approved(held, state).IsSome),
            (held, approved) => held.State.Match(Some: state => Stated(held, state, MaterialEdit.Approve(state, approved ? Some(clock.GetUtcNow()) : None)), None: () => held)) with {
            Shown = static held => held.State.IsSome,
            Help = "Protects this state. An edit to it is refused until you turn this off.",
        },
        Row.Each<MaterialDesign, Difference<MaterialDesign>>("Only in this state", static held => held.State.Map(_ => Own(held)),
            static (held, kept) => held.Edit([.. Own(held).Filter(row => !kept.Exists(other => other.Key == row.Key)).Choose(static row => Optional(row as MaterialDifference))
                .Map(static row => MaterialEdit.Remove(row.There.Length > 0 ? row.There : row.Here))])) with {
            Ordered = false,
            Identity = Some<Func<Difference<MaterialDesign>, Key>>(static row => row.Key),
            Face = static (_, row) => new Item<Difference<MaterialDesign>>(MaterialLibrary.Text(row.Place.Last)) { Section = string.Join(" · ", row.Place.Init) },
            Shown = static held => !Own(held).IsEmpty,
            Help = "Values this state sets for itself. Remove one, and it follows the design again.",
        },
        Row.Change<MaterialDesign>("Remove This State", static held => held.State.Match(Some: state => held.Whole().Edit(MaterialEdit.Remove(Variant(state))), None: () => held)) with {
            Shown = static held => held.State.IsSome && Approved(held, held.State).IsNone,
        });

    private static string Variant(string state) => $"variants.{state}";

    private static Option<DateTimeOffset> Approved(MaterialDesign design, Option<string> state)
        => design.States.Find(held => Some(held.Name) == state).Bind(static held => held.Approved);

    private static Fin<MaterialDesign> Stated(MaterialDesign design, string state, MaterialEdit edit) => design.Whole().Edit(edit).Bind(whole => whole.In(state));

    private static Seq<Difference<MaterialDesign>> Own(MaterialDesign design)
        => design.State.IsNone ? [] : design.Whole().Differences(design).Map(static all => all.Rows).IfFail([]);

    [Description("Every control of a record inside a stage, its parts in groups of their own")]
    internal static Seq<Row<MaterialDesign>> Fields(MaterialDesign design, MaterialStep step, MaterialRecord record, string within, Seq<MeasuredProperty> measures)
        => new Rows(design, measures).Record(step, record, within, flat: false).Map(static held => held.Row).Strict();

    [Description("The one control at a path of a stage")]
    internal static Option<Field<MaterialDesign>> Field(MaterialStep step, string path)
        => step.Placed(path).Bind(place => MaterialRows.Drawn(step, place).Map<Field<MaterialDesign>>(static drawn => drawn) || Controls(step, place, place.Title, []).Head);

    [Description("""
        Every control of a record inside a stage by its path from the record, through the entries its lists have.
        An entry is called by its name where it has one, and a choice of several cases is one control
        """)]
    internal static Seq<(string Path, Field<MaterialDesign> Field)> Leaves(MaterialStep step, MaterialRecord record, string within) {
        string outer = step.Called(within);
        return step.Places(record, step.Placed(within)).Bind(place => MaterialRows.Drawn(step, place).Map(static drawn => Seq<Field<MaterialDesign>>(drawn)).IfNone(() => place switch {
                { IsList: true } => [],
                { Parameter: MaterialParameter.Choice { Flags: true } choice } => Seq(Several(step, place, choice)),
            _ => Controls(step, place, place.Label, []),
        })).Bind(static field => field.Cons(field.Folded.ToSeq().Bind(static group => group.Rows).Choose(static row => Optional(row as Field<MaterialDesign>))))
            .Map(field => (MaterialPath.Inside(step.Called(MaterialPath.PathOf(field.Property.Key)), outer), field));
    }

    // --- [GROUPS]

    private sealed record Rows(MaterialDesign Design, Seq<MeasuredProperty> Measures) {
        internal Seq<Row<MaterialDesign>> Staged
            => Shared.Cons(Seq((StageList.Formed, "Formed"), (StageList.Weathered, "Weathered")).Map<Row<MaterialDesign>>(list => Listed(list.Item1, list.Item2))
                + Design.Steps.Choose(static step => step.Place.StartsWith("chains.", StringComparison.Ordinal) ? Some(step.Place.Split('.')[1]) : None).Distinct()
                    .Map<Row<MaterialDesign>>(chain => new Group<MaterialDesign>(Laid($"chains.{chain}.stages")) { Name = chain, Key = new Key.Named(chain) }));

        internal Seq<Row<MaterialDesign>> Grouped {
            get {
                Seq<(MaterialStep Step, Option<parameter_subject> Subject, Row<MaterialDesign> Row)> rows = toSeq((Design.Steps + Design.Fields).DistinctBy(static step => step.Place, StringComparer.Ordinal))
                    .Bind(step => Record(step, step.Stage, "", flat: true).Map(held => (step, held.Subject, held.Row))).Strict();
                return Shared.Cons(toSeq(Enum.GetValues<parameter_subject>()).Choose(subject => rows.Filter(row => row.Subject == Some(subject)).Strict() switch {
                    [] => None,
                    var about => Some<Row<MaterialDesign>>(new Group<MaterialDesign>(toSeq(about.GroupBy(static row => row.Step.Key, StringComparer.Ordinal)).Map<Row<MaterialDesign>>(static held =>
                        new Group<MaterialDesign>(toSeq(held).Map(static row => row.Row)) { Name = held.First().Step.Title, Key = new Key.Named(held.Key) })) {
                        Name = Titled(subject.ToString()), Key = new Key.Named(subject.ToString()),
                    }),
                }));
            }
        }

        [Description("Named fields, single values first. Any control can follow them")]
        private Row<MaterialDesign> Shared
            => new Group<MaterialDesign>(toSeq(Design.Fields.Filter(static step => step.Name.IsSome).OrderByDescending(static step => step.Record<field_value>().IsSome)).Map(Stage)) {
                Name = "Shared", Key = new Key.Named("fields"),
                Actions = [Adding("Add field", static role => role is MaterialRole.Field, static (name, record, preset) => MaterialEdit.Field(name, record, preset))],
            };

        private Group<MaterialDesign> Listed(StageList list, string name)
            => new(Laid(list.Place)) {
                Name = name, Key = new Key.Named(list.Place),
                Actions = [Adding("Add stage", static role => role is not MaterialRole.Field and not MaterialRole.Part, (stage, record, preset) => MaterialEdit.Add(stage, record, preset, list))],
            };

        private Seq<Row<MaterialDesign>> Laid(string list)
            => toSeq(Design.Steps.Filter(step => step.Place.StartsWith($"{list}[", StringComparison.Ordinal) && step.Place.IndexOf(']', list.Length) == step.Place.Length - 1)
                .DistinctBy(static step => step.Place, StringComparer.Ordinal)).Map(Stage);

        private static Command<MaterialDesign> Adding(string name, Func<MaterialRole, bool> fits, Func<string, MaterialRecord, Option<MaterialPreset>, MaterialEdit> added)
            => Row.Choose<MaterialDesign, (MaterialRecord Record, Option<MaterialPreset> Preset)>(name,
                held => held.Library.Map(static library => library.Listing.Records).IfFail([]).Filter(record => record.Role.Exists(fits))
                    .Bind(static record => record.Presets.IsEmpty ? Seq((record, Option<MaterialPreset>.None)) : record.Presets.Map(preset => (record, Some(preset)))),
                (held, choice) => held.Edit(added(held.Unused(choice.Record.Title), choice.Record, choice.Preset))) with {
                Face = static (_, choice) => new Item<(MaterialRecord Record, Option<MaterialPreset> Preset)>(choice.Preset.Map(static preset => preset.Title).IfNone(choice.Record.Title)) {
                    Section = choice.Record.Title, Note = choice.Record.Meaning, Terms = choice.Record.Synonyms + choice.Preset.Map(static preset => preset.Synonyms).IfNone([]),
                },
            };

        // --- [STAGES]

        private Row<MaterialDesign> Stage(MaterialStep step) {
            string key = step.Key;
            return new Group<MaterialDesign>([
                Row.Of<MaterialDesign, string>("Name", held => held.Step(key).Map(static now => MaterialLibrary.Text(now.Name)), (held, name) => held.Edit(MaterialEdit.Rename(key, name)),
                    static _ => new Domain<string>.Text(new TextRules { Placeholder = "Lets edits, and stages that take this surface, refer to it" }), MaterialPath.KeyOf(key, "name")),
                .. Preset(step, "", step.Stage).ToSeq(),
                .. MaterialStep.Inputs.Take(step.Stage.Surfaces).Bind(input => Input(input.List(step.Place), input.Title, input.Source(step))),
                .. Record(step, step.Stage, "", flat: false).Map(static held => held.Row),
            ]) {
                Name = step.Title, Key = new Key.Named(key), Help = step.Stage.Meaning,
                Actions = [
                    Row.Change<MaterialDesign>("Remove", held => held.Edit(MaterialEdit.Remove(key))),
                    Row.Change<MaterialDesign>("Take today's presets", held => held.Edit(MaterialEdit.Update(key))) with { Shown = Earlier },
                    Row.Change<MaterialDesign>("Keep as it is", held => held.Edit(MaterialEdit.Keep(key))) with { Shown = Earlier },
                ],
            };

            bool Earlier(MaterialDesign held) => held.Step(key).Exists(static now => now.IsEarlier);

            Seq<Row<MaterialDesign>> Input(StageList list, string name, Option<MaterialStep> source) {
                Seq<string> named = toSeq(Design.Steps.TakeWhile(prior => !string.Equals(prior.Place, step.Place, StringComparison.Ordinal))).Choose(static prior => prior.Name).Distinct().Strict();
                string slot = key + list.Place[step.Place.Length..];
                return [
                    Row.Of<MaterialDesign, string>(name, _ => source.Bind(static prior => prior.Name), (held, wanted) => held.Edit(MaterialEdit.Set(slot, wanted)),
                        _ => new Domain<string>.Offered(named), MaterialPath.KeyOf(key, list.Place)),
                    .. Some(Listed(list, name)).Filter(static branch => !branch.Rows.IsEmpty).ToSeq(),
                ];
            }
        }

        private static Option<Row<MaterialDesign>> Preset(MaterialStep step, string path, MaterialRecord record) {
            string place = MaterialPath.Joined(step.Key, path);
            return record.Presets.IsEmpty ? None : Row.Of<MaterialDesign, string>("Preset", held => held.Step(step.Key).Bind(now => now.Entry(path)).Bind(static entry => entry.Base),
                (held, preset) => held.Edit(MaterialEdit.Preset(place, preset)), _ => new Domain<string>.Offered(record.Presets.Map(static preset => preset.Name).Strict()), MaterialPath.KeyOf(step.Key, $"{path}.base")) with {
                Face = (_, name) => record.Preset(name).Map(static preset => new Item<string>(preset.Title) { Section = preset.Family, Note = preset.Source, Terms = preset.Synonyms }).IfNone(() => new Item<string>(name)),
            };
        }

        // --- [RECORDS]

        [Description("Members of a record inside a stage, a part in a group of its own, or all of them side by side where the rows are flat")]
        internal Seq<(Option<parameter_subject> Subject, Row<MaterialDesign> Row)> Record(MaterialStep step, MaterialRecord record, string within, bool flat)
            => step.Members(record, within).Choose(parameter => step.Placed(MaterialPath.Joined(within, parameter.Name))).Bind(place => MemberRows(step, place, flat));

        private Seq<(Option<parameter_subject> Subject, Row<MaterialDesign> Row)> MemberRows(MaterialStep step, MaterialPlace place, bool flat) {
            MaterialParameter parameter = place.Parameter;
            string title = flat ? place.Title : place.Label;
            return MaterialRows.Drawn(step, place).Map(field => Seq((place.Subject, (Row<MaterialDesign>)field))).IfNone(() => step.Listing.Inside(parameter).Match(
                Some: inner => (place.IsList, flat) switch {
                    (true, _) => Seq((place.Subject, (Row<MaterialDesign>)List(step, place, inner, title))),
                    (false, true) => Record(step, inner, place.Path, flat),
                    (false, false) => Seq((place.Subject, (Row<MaterialDesign>)new Group<MaterialDesign>(
                        [.. Preset(step, place.Path, inner).ToSeq(), .. Record(step, inner, place.Path, flat).Map(static held => held.Row)]) {
                        Name = title, Key = MaterialPath.KeyOf(step.Key, place.Path), Help = parameter.Meaning, Folded = true,
                    })),
                },
                None: () => (place.IsList ? toSeq(Range(0, parameter.Count.IfNone(0))).Choose(entry => step.Placed(string.Create(CultureInfo.InvariantCulture, $"{place.Path}[{entry}]"))) : Seq(place))
                    .Bind(held => {
                        string label = flat ? held.Title : held.Label;
                        Seq<Field<MaterialDesign>> controls = Controls(step, held, label, Measures);
                        return held.Parameter is MaterialParameter.Number { ColorSpread: true } ? Spread(step, held.Path, label, controls) : controls;
                    }).Map(field => (place.Subject, (Row<MaterialDesign>)field))));
        }

        private static Seq<Field<MaterialDesign>> Spread(MaterialStep step, string path, string title, Seq<Field<MaterialDesign>> controls) {
            string place = $"{step.Key}.{path}";
            Field<MaterialDesign> choice = Row.Of<MaterialDesign, Option<string>>($"{title} by measured color", Current,
                (design, chosen) => chosen.Match(
                    Some: name => design.Edit(MaterialEdit.Stated(place, ("field", MaterialEdit.Text(name)), ("knots", new JsonArray()))),
                    None: () => design.Step(step.Key).Bind(now => now.Lanes(path)).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(place)))
                        .Bind(lanes => design.Edit(MaterialEdit.Json(place, () => lanes switch {
                            [var number] => JsonValue.Create(number),
                            _ => new JsonArray([.. lanes.Map(static lane => (JsonNode)JsonValue.Create(lane))]),
                        })))),
                design => new Domain<Option<string>>.Offered([None, .. Names(design).Map(static name => Some(name))]), MaterialPath.KeyOf(step.Key, $"{path}.field")) with {
                Face = static (_, name) => new Item<Option<string>>(name.IfNone("Custom")),
            };
            return choice.Cons(controls.Map(field => field with { Shown = design => Current(design).Exists(static name => name.IsNone) && field.Shown(design) }));

            Seq<string> Names(MaterialDesign design) => design.Listing.MeasuredSpreads.Filter(name => !design.Fields.Exists(field => field.Name == Some(name)));

            Option<Option<string>> Current(MaterialDesign design)
                => design.Step(step.Key).Map(now => design.Word($"{now.Place}.{path}.field")
                    .Filter(name => Names(design).Exists(candidate => string.Equals(candidate, name, StringComparison.Ordinal)) && design.Stated($"{now.Place}.{path}.follows").ForAll(static state => state.GetValue<bool>())));
        }

        // --- [LISTS]

        private Items<MaterialDesign, MaterialRow> List(MaterialStep step, MaterialPlace place, MaterialRecord record, string title) {
            (string key, string path) = (step.Key, place.Path);
            string list = $"{key}.{path}";
            MaterialRows rows = new(step.Listing, key, path, record);
            return Row.Each<MaterialDesign, MaterialRow>(title, held => held.Step(key).Map(now => now.Names(path).Map((name, number) =>
                    new MaterialRow(name.Map<Key>(static called => new Key.Named(called)).IfNone(() => new Key.Ordinal((uint)number)), held, number)).Strict()), Arranged, MaterialPath.KeyOf(key, path)) with {
                Help = place.Parameter.Meaning,
                Identity = Some<Func<MaterialRow, Key>>(static row => row.Id),
                Face = (_, row) => row.Design.Step(key).Map(now => new Item<MaterialRow>(
                    now.Entry(string.Create(CultureInfo.InvariantCulture, $"{path}[{row.Number}]")).Bind(static entry => entry.Name).IfNone(() => string.Create(CultureInfo.InvariantCulture, $"{record.Title} {row.Number + 1}"))) {
                    Note = now.Entry(string.Create(CultureInfo.InvariantCulture, $"{path}[{row.Number}]")).Bind(static entry => entry.Base).Bind(record.Preset).Map(static preset => preset.Title),
                    Body = [new Group<MaterialDesign>(Inside(now, row.Number)).Under<MaterialRow>(static held => Some(held.Design), static (held, next) => held with { Design = next })],
                }).IfNone(() => new Item<MaterialRow>(title)),
                Weight = rows.Weight.ToOption().Map<Func<MaterialDesign, MaterialRow, float>>(_ => (_, row) => rows.Weights.Read(row.Design).Bind(shares => shares.Rows.At(row.Number)).Map(static share => (float)share.Part).IfNone(0f)),
                Added = Row.Choose<MaterialDesign, Option<MaterialPreset>>("Add", _ => record.Presets.IsEmpty ? [None] : record.Presets.Map(static preset => Some(preset)),
                    (held, preset) => held.Edit(MaterialEdit.Stated($"{list}[]", ("base", MaterialEdit.Text(preset.Map(static chosen => chosen.Name)))))) with {
                    Face = (_, preset) => new Item<Option<MaterialPreset>>(preset.Map(static chosen => chosen.Title).IfNone(record.Title)) { Section = preset.Bind(static chosen => chosen.Family) },
                },
            };

            Seq<Row<MaterialDesign>> Inside(MaterialStep now, int number) {
                string entry = string.Create(CultureInfo.InvariantCulture, $"{path}[{number}]");
                return [
                    Row.Of<MaterialDesign, string>("Name", held => held.Step(key).Map(current => MaterialLibrary.Text(current.Entry(entry).Bind(static found => found.Name))),
                        (held, name) => held.Edit(MaterialEdit.Rename(string.Create(CultureInfo.InvariantCulture, $"{list}[{number}]"), name)), key: MaterialPath.KeyOf(key, $"{entry}.name")),
                    .. Preset(now, entry, record).ToSeq(),
                    .. rows.Weight.ToOption().Map<Row<MaterialDesign>>(_ => Row.Of<MaterialDesign, double>("Share", held => rows.Weights.Read(held).Bind(shares => shares.Rows.At(number)).Map(static row => row.Part),
                        (held, part) => rows.Weights.Read(held).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(list))).Bind(shares => shares.With(number, part)).Bind(shares => rows.Weights.Written(held, shares)),
                        static _ => new Domain<double>.Measured(Scale.Percent), MaterialPath.KeyOf(key, $"{entry}.part")) with { Help = "Part of the whole. The others give way in proportion" }).ToSeq(),
                    .. Record(now, record, entry, flat: false).Map(static held => held.Row),
                ];
            }

            Fin<MaterialDesign> Arranged(MaterialDesign held, Seq<MaterialRow> wanted) {
                Seq<int> present = toSeq(Range(0, held.Step(key).Map(now => now.Count(path)).IfNone(0)));
                Seq<int> kept = present.Filter(number => wanted.Exists(row => row.Number == number)).Strict();
                MaterialEdit removals = present.Filter(number => !kept.Exists(other => other == number)).Rev().Fold(MaterialEdit.Empty, (edits, number) => edits + MaterialEdit.Remove(string.Create(CultureInfo.InvariantCulture, $"{list}[{number}]")));
                (MaterialEdit edits, _) = wanted.Map(static (row, at) => (row.Number, At: at)).Fold((Edits: removals, Order: kept), (state, row) =>
                    state.Order.Map(static (number, at) => (Number: number, At: at)).Find(entry => entry.Number == row.Number).Filter(entry => entry.At != row.At).Match(
                        Some: entry => (state.Edits + MaterialEdit.Move(string.Create(CultureInfo.InvariantCulture, $"{list}[{entry.At}]"), string.Create(CultureInfo.InvariantCulture, $"{list}[{row.At}]")),
                            (state.Order.Take(row.At).Add(row.Number) + state.Order.Skip(row.At).Filter(number => number != row.Number)).Strict()),
                        None: () => state));
                return wanted.Find(row => row.Design != held).Map(static row => row.Design).IfNone(held).Edit(edits);
            }
        }
    }

    // --- [CONTROLS]

    private static Seq<Field<MaterialDesign>> Controls(MaterialStep step, MaterialPlace place, string title, Seq<MeasuredProperty> measures) {
        (string key, string path) = (step.Key, place.Path);
        string at = $"{key}.{path}";
        return place.Parameter switch {
            MaterialParameter.Color color when place.Lane.IsNone && !step.Numbers(path).Exists(static held => held.Divided) => [
                Driven(MaterialValue.Color(color), new Domain<Unicolour>.Any(), None), .. toSeq(Range(3, int.Max(0, color.Lanes - 3))).Bind(Lane),
            ],
            MaterialParameter.Choice { Flags: true } choice => choice.Cases.Map(Flagged),
            MaterialParameter.Choice choice => [Driven(MaterialValue.Case(choice), new Domain<MaterialCase>.Offered(choice.Cases),
                Some<Func<MaterialCase, Item<MaterialCase>>>(static held => new(held.Title) { Note = held.Meaning }))],
            MaterialParameter.Entry entry => [Choosing("None", now => place.Around.Map(static outer => outer.Path).Add("")
                .Choose(within => now.Placed(MaterialPath.Joined(within, entry.List))).Head.Map(list => now.Names(list.Path)).IfNone([]))],
            MaterialParameter.Surface => [Choosing("The one below", static now => now.Earlier.Map(static prior => prior.Name))],
            MaterialParameter.Field => [Choosing("None", static now => now.Fields.Map(static field => field.Name))],
            MaterialParameter.Word => [Own(Row.Of<MaterialDesign, string>(title, held => held.Word($"{step.Place}.{path}"), (held, word) => held.Edit(MaterialEdit.Set(at, word)),
                held => new Domain<string>.Text(new TextRules { Suggestions = held.Step(key).Map(static now => now.Entries.Choose(static entry => entry.Name).Distinct().Strict()).IfNone([]) }), MaterialPath.KeyOf(key, path)))],
            MaterialParameter.Valued { Lanes: > 1 } vector when place.Lane.IsNone => toSeq(Range(0, vector.Lanes)).Bind(Lane),
            MaterialParameter.Valued valued => [Driven(MaterialValue.Number, new Domain<double>.Measured(Scaled(valued, valued.Whole)), None)],
            MaterialParameter.Picture => [Own(Row.Of<MaterialDesign, string>(title, held => held.Images.Find(image => string.Equals(image.Place, $"{step.Place}.{path}", StringComparison.Ordinal)).Map(static image => image.Path),
                (held, file) => held.Edit(MaterialEdit.Set(at, file)), static _ => new Domain<string>.File(new FileRules(FileChoice.Open) { Kinds = [("Pictures", toSeq(PictureFile.Extensions).Strict())] }), MaterialPath.KeyOf(key, path)))],
            MaterialParameter.Guide guide => [Guided(guide)],
            MaterialParameter.Response { Lanes: >= 3 } response => [Curved(MaterialValue.Color(new MaterialParameter.Color { Name = response.Name, Title = response.Title, Offset = 0, Lanes = response.Lanes }))],
            MaterialParameter.Response => [Curved(MaterialValue.Number)],
            MaterialParameter.Part or MaterialParameter.Rows => [],
        };

        Seq<Field<MaterialDesign>> Lane(int lane)
            => step.Placed(string.Create(CultureInfo.InvariantCulture, $"{path}[{lane}]")).ToSeq().Bind(found => Controls(step, found,
                $"{title} {(place.Parameter is MaterialParameter.Valued valued ? valued.LaneNames.At(lane) : None).IfNone("XYZW"[lane].ToString())}", measures));

        Field<MaterialDesign, T> Own<T>(Field<MaterialDesign, T> field) where T : notnull => new(field.Member with { Section = step.Section(place), Help = place.Parameter.Meaning }) { Face = field.Face };

        Field<MaterialDesign, Driven<T>> Driven<T>(MaterialValue<T> value, Domain<T> domain, Option<Func<T, Item<T>>> face) where T : notnull {
            Field<MaterialDesign, Driven<T>> field = new(new Property<MaterialDesign, Driven<T>>(MaterialPath.KeyOf(key, path), title, design => design.Step(key).Bind(now => value.In(now, path))) {
                Section = step.Section(place),
                Help = place.Parameter.Meaning,
                Domain = design => domain.Driven(design.Step(key).ToSeq().Bind(now => Drivers(now, path, place.Parameter, measures))),
                Default = Some<Func<MaterialDesign, Option<Driven<T>>>>(design => design.Step(key).Bind(now => now.Standard(path)).Bind(value.Of).Map(static usual => new Driven<T>(usual))),
                Write = Some<Func<MaterialDesign, Driven<T>, Fin<MaterialDesign>>>((design, next) => Some(next).Filter(static held => held.Followed.IsEmpty).Bind(held => value.Unset(design, key, path, held.Value)).Match(
                    Some: static back => back, None: () => design.Edit(Measured(design, next.Following.Map(static held => held.Driver), measures) + value.Set(at, next)))),
            }) {
                Actions = [Row.Change<MaterialDesign>("Take today's preset", design => design.Edit(MaterialEdit.Remove(at))) with {
                    Shown = design => design.Step(key).Bind(now => now.Origin(path)) == Some(MaterialOrigin.Earlier),
                }],
            };
            return face.Match(Some: faced => field with { Face = (_, held) => new Item<Driven<T>>(faced(held.Value).Name) { Note = faced(held.Value).Note } }, None: () => field);
        }

        Field<MaterialDesign> Flagged(MaterialCase held)
            => Own(Row.Of<MaterialDesign, bool>(held.Title, design => Bits(design, key, path).Map(bits => (bits & held.Value) == held.Value),
                (design, on) => design.Edit(MaterialEdit.Set(at, (Bits(design, key, path).IfNone(0L) & ~held.Value) | (on ? held.Value : 0L))), key: MaterialPath.KeyOf(key, $"{path}.{held.Name}")));

        Field<MaterialDesign> Choosing(string none, Func<MaterialStep, Seq<Option<string>>> names)
            => Own(Row.Of<MaterialDesign, string>(title,
                design => from now in design.Step(key)
                          from number in now.Lanes(path).Bind(static lanes => lanes.Head)
                          select number is 0d ? "" : MaterialPath.Called(names(now).At((int)number - 1).Flatten(), (int)number - 1),
                (design, name) => design.Edit(MaterialPath.Numbered(name).Match(Some: number => MaterialEdit.Json(at, () => JsonValue.Create(number)), None: () => MaterialEdit.Set(at, name))),
                design => new Domain<string>.Offered(["", .. design.Step(key).Map(now => names(now).Map(MaterialPath.Called)).IfNone([])]), MaterialPath.KeyOf(key, path)) with {
                Face = (_, name) => new Item<string>(name.Length is 0 ? none : MaterialPath.Numbered(name).Map(static number => number.ToString(CultureInfo.InvariantCulture)).IfNone(name)),
            });

        Field<MaterialDesign> Guided(MaterialParameter.Guide guide) {
            return new Field<MaterialDesign, Driven<double>>(new Property<MaterialDesign, Driven<double>>(MaterialPath.KeyOf(key, path), title, design => Read(design).Map(held =>
                new Driven<double>(held.Curve.Knots.Head.Bind(static knot => knot.Value.Head).IfNone(0d)) {
                    Followed = held.Curve.InUse ? [new Following<double>(held.Curve.Driver, MaterialValue.Number.Response(held.Curve))] : [], Follows = held.Curve.InUse,
                })) {
                Section = step.Section(place),
                Help = guide.Meaning,
                Domain = design => new Domain<double>.Measured(Scaled(guide, whole: false)).Driven(design.Step(key).ToSeq().Bind(now => Drivers(now, path, guide, measures))),
                Write = Some<Func<MaterialDesign, Driven<double>, Fin<MaterialDesign>>>((design, value) => design.Edit(Measured(design, value.Following.Map(static held => held.Driver), measures) + value.Following.Match(
                    Some: held => MaterialEdit.Stated(at, [("field", MaterialEdit.Text(FieldDriver.Read(held.Driver).Map(static driver => driver.Field))),
                        ("lane", MaterialEdit.Text(FieldDriver.Read(held.Driver).Bind(static driver => driver.Lane).Map(static lane => lane.ToString()))), .. MaterialValue.Number.Curved(held.Response)]),
                    None: () => MaterialEdit.Json(at, () => JsonValue.Create(value.Value))))),
            }) { Folded = new Group<MaterialDesign>(Extent(0, "Width"), Extent(1, "Height")) };

            Option<(StepCurve Curve, Seq<double> Extent)> Read(MaterialDesign design) => design.Step(key).Bind(now => now.Response(path));

            Field<MaterialDesign, double> Extent(int side, string name)
                => Row.Of<MaterialDesign, double>(name, design => Read(design).Bind(held => held.Extent.At(side)), (design, value) => design.Edit(MaterialEdit.Set($"{at}.extent",
                    Read(design).Map(static held => held.Extent).IfNone([0d, 0d]).Map((length, index) => index == side ? value : length))),
                    static _ => new Domain<double>.Measured(Scale.Length.Above(0d)), MaterialPath.KeyOf(key, string.Create(CultureInfo.InvariantCulture, $"{path}.extent[{side}]"))) with { Help = "Area the field is prepared over, 0 for all of it" };
        }

        Field<MaterialDesign> Curved<T>(MaterialValue<T> value) where T : notnull
            => Own(Row.Of<MaterialDesign, Response<T>>(title, design => design.Step(key).Bind(now => now.Response(path)).Map(held => value.Response(held.Curve)),
                (design, response) => design.Edit(MaterialEdit.Stated(at, value.Curved(response))), key: MaterialPath.KeyOf(key, path)));
    }

    [Description("A choice of several cases as one control")]
    private static Field<MaterialDesign> Several(MaterialStep step, MaterialPlace place, MaterialParameter.Choice choice) {
        (string key, string path) = (step.Key, place.Path);
        return new Field<MaterialDesign, Seq<MaterialCase>>(new Property<MaterialDesign, Seq<MaterialCase>>(MaterialPath.KeyOf(key, path), choice.Title,
            design => Bits(design, key, path).Map(bits => choice.Cases.Filter(held => held.Value is not 0L && (bits & held.Value) == held.Value).Strict())) {
            Section = step.Section(place),
            Help = choice.Meaning,
            Write = Some<Func<MaterialDesign, Seq<MaterialCase>, Fin<MaterialDesign>>>((design, cases) =>
                design.Edit(MaterialEdit.Set($"{key}.{path}", cases.Fold(0L, static (bits, held) => bits | held.Value)))),
        }) { Face = static (_, cases) => new Item<Seq<MaterialCase>>(string.Join(", ", cases.Map(static held => held.Title))) };
    }

    private static Option<long> Bits(MaterialDesign design, string key, string path) => design.Step(key).Bind(now => now.Lanes(path)).Bind(static lanes => lanes.Head).Map(static bits => (long)bits);

    [Description("Fields a control can follow, each lane of a reading by itself, then what is measured and no field reads yet, and the one it follows now where it reads another lane or reads it elsewhere")]
    private static Seq<Driver> Drivers(MaterialStep step, string path, MaterialParameter parameter, Seq<MeasuredProperty> measures) {
        FieldReach reach = parameter is MaterialParameter.Valued { PerPiece: true } ? FieldReach.Piece : FieldReach.Texel;
        Seq<Driver> offered = (step.Fields.Filter(field => field.Name.IsSome && !ReferenceEquals(field, step)).Bind(field => Lanes(field).Map(lane => Drive(field, FieldDriver.Of(field.Key, lane, reach), lane)))
            + measures.Filter(measure => !step.Fields.Exists(field => string.Equals(field.Key, measure.Name, StringComparison.Ordinal) || Read(field) == Some(measure.Property)))
                .Map(measure => Reading(FieldDriver.Of(measure.Name, (FieldLane)measure.Lane, reach), measure.Name, measure) with { Section = "Measured here", Help = measure.Help })).Strict();
        return (offered + step.Numbers(path).Map(static held => held.Curves).IfNone([]).Filter(curve => !offered.Exists(driver => driver.Key == curve.Driver))
            .Choose(curve => from held in FieldDriver.Read(curve.Driver)
                             from field in step.Fields.Find(field => string.Equals(field.Key, held.Field, StringComparison.Ordinal))
                             select Drive(field, curve.Driver, held.Lane.IfNone(FieldLane.X)) with { Name = $"{field.Title}, {held.Lane.Map(static lane => lane.ToString()).IfNone("")}, {held.Reach}" })).Strict();

        Seq<FieldLane> Lanes(MaterialStep field) => (parameter.Lanes > 1 && field.Stage.Lanes > 1, Read(field).Map(static property => property.Lanes).IfNone(1)) switch {
            (true, _) => [FieldLane.Each],
            (_, var lanes) => toSeq(Range(0, lanes)).Map(static lane => (FieldLane)lane),
        };

        Driver Drive(MaterialStep field, Key key, FieldLane lane) {
            Option<MaterialProperty> read = Read(field);
            Option<MeasuredProperty> measured = measures.Find(measure => Some(measure.Property) == read && measure.Lane == (int)lane);
            Driver driver = measured.Map(measure => Reading(key, field.Title, measure)).IfNone(() => new Driver(key, field.Title) {
                Scale = (field.Record<field_value>().Map(static value => Scaled(value.unit, "", whole: false, Some(((double)value.least, (double)value.most)).Filter(static ends => ends.Item1 < ends.Item2)))
                    || read.Map(static property => property.Scale)).IfNone(Scale.Free),
            });
            return driver with {
                Name = read.Exists(static property => property.Lanes > 1) && lane is not FieldLane.Each ? measured.Map(static measure => measure.Name).IfNone($"{field.Title} {"XYZW"[(int)lane]}") : field.Title,
                Section = field.Stage.Title,
                Help = field.Stage.Meaning,
            };
        }

        static Driver Reading(Key key, string name, MeasuredProperty measure) => new(key, name) { Scale = measure.Scale, Distribution = measure.Spread };

        static Option<MaterialProperty> Read(MaterialStep field) => field.Record<material_reading>().Map(static read => read.property);
    }

    [Description("Adds the field that reads a measure, where a control follows one the design has no field for")]
    private static MaterialEdit Measured(MaterialDesign design, Option<Key> driver, Seq<MeasuredProperty> measures)
        => (from held in driver.Bind(static key => FieldDriver.Read(key))
            from measure in measures.Find(measure => string.Equals(measure.Name, held.Field, StringComparison.Ordinal))
            where !design.Fields.Exists(field => string.Equals(field.Key, held.Field, StringComparison.Ordinal))
            select MaterialEdit.Field(measure.Name, new material_reading { property = measure.Property })).IfNone(MaterialEdit.Empty);

    // --- [UNITS]

    internal static Scale Scaled(MaterialParameter parameter, bool whole)
        => Scaled(parameter.Unit, parameter.Code, whole, from low in parameter.Low from high in parameter.High where low < high select (low, high))
            .Within(parameter.Least.IfNone(double.NegativeInfinity), parameter.Most.IfNone(double.PositiveInfinity));

    internal static Scale Scaled(parameter_unit unit, string code, bool whole, Option<(double Low, double High)> usual) {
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
