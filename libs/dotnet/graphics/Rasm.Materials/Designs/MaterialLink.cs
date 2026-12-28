using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Nodes;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Wacton.Unicolour;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a stage or field can take from another: a surface to lie on, to join or to read, or the field a control follows")]
public sealed record MaterialInput([property: Description("As on, with or joints.mortar.roughness")] string Path, string Title) {
    [Description("Takes the surface a stage made, and no field")]
    public bool IsSurface { get; init; }

    [Description("What a person reads of all that holds the control, from the stage inward. Empty for the surface a stage lies on or joins")]
    public Seq<string> Section { get; init; }

    public Option<string> Help { get; init; }
}

[Description("One thing a stage or field takes from another. Both go by the name or place MaterialDesign.Step finds them with")]
public sealed record MaterialLink(string From, string To, MaterialInput Input) {
    [Description("Lane of the field a control follows, none where it takes a surface or names the field")]
    public Option<FieldLane> Lane { get; init; }
}

[Description("Entry of a list of stages: a stage with the branches inside it, or a chain laid there, which takes a surface by its first stage and makes one by its last")]
internal sealed record StageRow(string List, string Place, Option<string> Name, string Taking, string Making, Seq<string> Stages) {
    [Description("The surface it names, or the stages of its branch, where it does not lie on the entry before it")]
    internal Option<JsonNode> On { get; init; }

    internal bool Lays { get; init; }

    internal string Key => Name.IfNone(Place);

    internal bool Inner => List.StartsWith("chains.", StringComparison.Ordinal);

    internal bool Takes(string key) => Name == Some(key) || string.Equals(Taking, key, StringComparison.Ordinal);

    internal bool Makes(string key) => Name == Some(key) || string.Equals(Making, key, StringComparison.Ordinal);

    [Description("Whether anything of it is left once some stages are gone")]
    internal bool Stays(HashSet<string> gone) => Lays ? !Stages.ForAll(gone.Contains) : !gone.Contains(Making);

    [Description("Every entry of every list of stages, those of a chain after the entries that lay it")]
    internal static Seq<StageRow> Of(MaterialDesign design) {
        Seq<MaterialStep> steps = toSeq(design.Steps.DistinctBy(static step => step.Place, StringComparer.Ordinal)).Strict();
        return toSeq((Seq(StageList.Formed.Place, StageList.Weathered.Place) + steps.Choose(static step => step.Place.LastIndexOf('[') is >= 0 and var start ? Some(step.Place[..start]) : None)).Distinct()
            .AsEnumerable().OrderBy(static list => list.StartsWith("chains.", StringComparison.Ordinal))).Bind(Listed).Strict();

        Seq<StageRow> Listed(string list)
            => design.Stated(list).ToSeq().Bind(static node => node is JsonArray rows ? toSeq(rows) : []).Map((node, index) => (Node: node, Place: string.Create(CultureInfo.InvariantCulture, $"{list}[{index}]"))).Choose(row => {
                Option<string> chain = Text(row.Node, "chain").Map(static name => $"chains.{name}.stages");
                string inside = chain.IfNone(row.Place);
                Seq<MaterialStep> held = steps.Filter(step => MaterialPath.Within(step.Place, inside)).Strict();
                Seq<MaterialStep> own = chain.IsNone ? held.Filter(step => string.Equals(step.Place, row.Place, StringComparison.Ordinal)).Strict()
                    : held.Filter(step => step.Place.IndexOf(']', inside.Length) == step.Place.Length - 1).Strict();
                return from first in own.Head
                       from last in own.Last
                       select new StageRow(list, row.Place, Text(row.Node, "name"), first.Key, last.Key, held.Map(static step => step.Key).Strict()) { On = Optional(row.Node?[MaterialLinks.Lies]), Lays = chain.IsSome };
            });

        static Option<string> Text(JsonNode? row, string key) => row?[key] is JsonValue value && value.TryGetValue(out string? text) ? Optional(text) : None;
    }
}

[Description("What a design took from what before, what it is to take now, and what leaves it")]
internal sealed record MaterialRewiring(Seq<(string From, string To, string Input)> Before, Seq<(string From, string To, string Input)> After, HashSet<string> Gone) {

    // --- [STAGES]

    [Description("Lays a new stage or field in front of the stage that takes it, else on the one it takes, else where its kind belongs")]
    internal Fin<MaterialDesign> Laid(MaterialDesign design, string name, MaterialDesign added) {
        Seq<StageRow> rows = StageRow.Of(design);
        Option<string> place = After.Filter(link => string.Equals(link.From, name, StringComparison.Ordinal) && MaterialLinks.Orders(link.Input))
                .Choose(link => rows.Find(row => row.Takes(link.To))).Head.Map(static row => row.Place)
            || After.Find(link => string.Equals(link.To, name, StringComparison.Ordinal) && MaterialLinks.Orders(link.Input))
                .Bind(link => rows.Find(row => row.Makes(link.From))).Map(static row => $"{row.List}[]");
        StageList kind = added.Steps.Last.Bind(static step => step.Stage.Role) == Some(MaterialRole.Wear) ? StageList.Weathered : StageList.Formed;
        return added.Edit(MaterialEdit.Rename(added.Steps.IsEmpty ? MaterialLibrary.Text(added.Fields.Last.Map(static field => field.Place)) : $"{StageList.Formed.Place}[0]", name))
            .Bind(part => design.Edit(MaterialEdit.Lay(part, kind, place)));
    }

    [Description("Every stage in an order where it follows what it takes, each naming what it takes where that is not the entry before it")]
    internal Fin<MaterialDesign> Arranged(MaterialDesign design) {
        Seq<StageRow> rows = StageRow.Of(design);
        HashMap<string, HashSet<string>> behind = toHashMap(rows.Map(row => (row.Place, Behind(toHashSet(row.Stages.Add(row.Key))))));
        return from ordered in rows.Map(static row => row.List).Distinct().Traverse(list => Ordered(rows.Filter(row => string.Equals(row.List, list, StringComparison.Ordinal)).Strict())).As()
               let finished = ordered.Flatten().Filter(row => string.Equals(row.List, StageList.Formed.Place, StringComparison.Ordinal) && row.Stays(Gone)).Last.Map(static row => row.Making)
               from arranged in design.Edit([.. ordered.Bind(list => Sources(list.Filter(row => row.Stays(Gone)).Strict(), finished)), .. ordered.Bind(list => Moves(rows.Filter(row => list.Exists(row.Equals)).Strict(), list))])
               select arranged;

        HashSet<string> Behind(HashSet<string> keys) {
            HashSet<string> next = keys.Union(After.Filter(link => keys.Contains(link.To)).Map(static link => link.From));
            return next.Count == keys.Count ? keys : Behind(next);
        }

        Fin<Seq<StageRow>> Ordered(Seq<StageRow> list) {
            (Seq<StageRow> left, Seq<StageRow> done) = list.Fold((Left: list, Done: Seq<StageRow>()), (held, _) => held.Left
                .Find(row => !held.Left.Exists(other => other != row && !row.Makes(other.Making) && behind[row.Place].Exists(other.Makes)))
                .Match(Some: next => (held.Left.Filter(row => row != next).Strict(), held.Done.Add(next)), None: () => held));
            return left.Head.Match<Fin<Seq<StageRow>>>(Some: static row => Refused(MaterialReason.Circular, row, MaterialLinks.Lies), None: () => done);
        }

        Seq<MaterialEdit> Sources(Seq<StageRow> list, Option<string> finished)
            => list.Map((row, index) => (Row: row, Below: index > 0 ? Some(list[index - 1].Making) : finished.Filter(_ => string.Equals(row.List, StageList.Weathered.Place, StringComparison.Ordinal))))
                .Bind(held => Lying(held.Row, held.Below).ToSeq() + Joining(held.Row).ToSeq());

        Option<MaterialEdit> Lying(StageRow row, Option<string> below) {
            Option<string> current = design.Step(row.Taking).Bind(static step => step.Before).Map(static step => step.Key);
            string place = $"{row.Key}.{MaterialLinks.Lies}";
            return Wanted(row, MaterialLinks.Lies, current).Match(
                Some: from => (from == current && (row.On.IsSome || from == below || below.IsNone), from == below) switch {
                    (true, _) => None,
                    (_, true) => row.On.Map(_ => MaterialEdit.Remove(place)),
                    _ => from.Map(key => MaterialEdit.Set(place, Maker(key))),
                },
                None: () => Some(row.On.IsSome ? MaterialEdit.Remove(place) : MaterialEdit.Failed(Refused(MaterialReason.Unfit, row, MaterialLinks.Lies))));
        }

        Option<MaterialEdit> Joining(StageRow row)
            => Some(row).Filter(static held => !held.Lays).Bind(held => design.Step(held.Making)).Filter(static step => step.Stage.Surfaces > 1).Bind(step => {
                Option<string> current = step.Second.Map(static second => second.Key);
                return Wanted(row, MaterialLinks.Joins, current).Flatten().Match(
                    Some: key => Some(key) == current ? None : Some(MaterialEdit.Set($"{row.Key}.{MaterialLinks.Joins}", Maker(key))),
                    None: () => Some(MaterialEdit.Failed(Refused(MaterialReason.Unfit, row, MaterialLinks.Joins))));
            });

        string Maker(string key) => rows.Find(row => row.Makes(key)).Map(static row => row.Key).IfNone(key);

        Option<Option<string>> Wanted(StageRow row, string input, Option<string> current) {
            return Given(After).Map(static link => Some(link.From))
                || (current.Exists(key => !Gone.Contains(key)) && Given(Before).IsSome ? None : Some(Standing(current)));

            Option<(string From, string To, string Input)> Given(Seq<(string From, string To, string Input)> links)
                => links.Find(link => string.Equals(link.Input, input, StringComparison.Ordinal) && rows.Find(taker => taker.Takes(link.To)) == Some(row));
        }

        Option<string> Standing(Option<string> key)
            => key.Bind(held => Gone.Contains(held) ? Standing(design.Step(held).Bind(static step => step.Before).Map(static step => step.Key)) : Some(held));
    }

    private static Seq<MaterialEdit> Moves(Seq<StageRow> laid, Seq<StageRow> order)
        => order.Rev().Fold((Edits: Seq<MaterialEdit>(), Now: laid, Next: Option<StageRow>.None), static (held, row) => {
            Seq<StageRow> rest = held.Now.Filter(other => other != row).Strict();
            Seq<StageRow> before = rest.TakeWhile(other => held.Next != Some(other)).Strict();
            Seq<StageRow> now = (before.Add(row) + rest.Skip(before.Count)).Strict();
            return (now == held.Now ? held.Edits : held.Edits.Add(MaterialEdit.Move(row.Key, held.Next.Map(static next => next.Key).IfNone(() => $"{row.List}[]"))), now, Some(row));
        }).Edits;

    [Description("Takes stages and fields out from the end, a branch with the stage that holds it and a chain whole where all its stages go")]
    internal Fin<MaterialDesign> Left(MaterialDesign design) {
        Seq<StageRow> gone = StageRow.Of(design).Filter(row => !row.Stays(Gone)).Strict();
        return design.Edit([
            .. gone.Rev().Filter(row => !gone.Exists(other => other != row && (MaterialPath.Within(row.Place, other.Place) || (row.Inner && other.Lays && other.Stages.Exists(row.Makes)))))
                .Map(static row => MaterialEdit.Remove(row.Key)),
            .. design.Fields.Filter(field => Gone.Contains(field.Key)).Map(static field => MaterialEdit.Remove(field.Place)),
        ]);
    }

    // --- [CONTROLS]

    [Description("""
        Lets each control follow what it is to, as picking it in the row of the control does. One that loses its field goes back to its number and keeps the field for later,
        unless that leaves too
        """)]
    internal Fin<MaterialDesign> Followed(MaterialDesign design) {
        Seq<(string From, string To, string Input)> ended = Before.Filter(link => !MaterialLinks.Orders(link.Input) && !Gone.Contains(link.To)
            && !After.Exists(other => (other.To, other.Input) == (link.To, link.Input))).Strict();
        return from led in After.Filter(link => !MaterialLinks.Orders(link.Input) && !Before.Exists(link.Equals)).FoldM(design, static (held, link) => Following(held, $"{link.To}.{link.Input}", Some(link.From))).As()
               from held in ended.FoldM(led, static (held, link) => Following(held, $"{link.To}.{link.Input}", None)).As()
               from freed in held.Edit([.. toSeq((held.Steps + held.Fields).DistinctBy(static step => step.Place, StringComparer.Ordinal)).Filter(step => !Gone.Contains(step.Key))
                   .Bind(step => step.Keeping(Gone.Contains).Map(path => MaterialEdit.Remove($"{step.Key}.{path}.field")))])
               select freed;
    }

    private static Fin<MaterialDesign> Following(MaterialDesign design, string place, Option<string> source) {
        return design.Field(place).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(place))).Bind(field => field switch {
            Field<MaterialDesign, Driven<double>> number => Driven(number),
            Field<MaterialDesign, Driven<Unicolour>> color => Driven(color),
            Field<MaterialDesign, Driven<MaterialCase>> choice => Driven(choice),
            Field<MaterialDesign, string> named => named.Member.Written(design, MaterialLibrary.Text(source)),
            _ => Fault.Of(MaterialReason.Unfit, new MaterialRefusal(place)),
        });

        Fin<MaterialDesign> Driven<T>(Field<MaterialDesign, Driven<T>> field) where T : notnull {
            Domain<Driven<T>> domain = field.Member.Domain(design);
            return from held in field.Member.Read(design).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(place)))
                   from next in source.Match<Fin<Driven<T>>>(
                       Some: name => Read(domain.Drivers, name).Map(driver => held.Follow(driver, domain.Inner)).ToFin(Fault.Of(MaterialReason.Unknown, new MaterialRefusal(place))),
                       None: () => held.Hold())
                   from written in field.Member.Written(design, next)
                   select written;
        }

        Option<Driver> Read(Seq<Driver> drivers, string field) {
            Seq<(Driver Driver, Option<FieldLane> Lane)> offered = drivers.Choose(driver => FieldDriver.Read(driver.Key)
                .Filter(read => string.Equals(read.Field, field, StringComparison.Ordinal)).Map(read => (Driver: driver, read.Lane))).Strict();
            Option<FieldLane> read = MaterialLinks.Of(design).Filter(link => string.Equals(link.From, field, StringComparison.Ordinal)).Choose(static link => link.Lane).Head;
            return (offered.Find(held => held.Lane == read) || offered.Head).Map(static held => held.Driver);
        }
    }

    private static Fault<MaterialReason> Refused(MaterialReason reason, StageRow row, string input) => Fault.Of(reason, new MaterialRefusal($"{row.Key}.{input}"));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialLinks {
    internal const string Lies = "on";
    internal const string Joins = "with";

    [Description("Whether an input takes the surface that decides where a stage stands among the others")]
    internal static bool Orders(string input) => input is Lies or Joins;

    // --- [READING]

    internal static Seq<MaterialLink> Of(MaterialDesign design)
        => toSeq((design.Fields + design.Steps).DistinctBy(static step => step.Place, StringComparer.Ordinal)).Bind(step => Surfaces(step).Choose(input => input.Source.Map(from => new MaterialLink(from.Key, step.Key, input.Input)))
            + (step.Reads + step.Surfaces).Choose(read => MaterialEditor.Field(step, read.Path).Map(field => new MaterialLink(read.Field, step.Key, Input(step, field)) {
                Lane = step.Numbers(read.Path).Bind(static held => held.Curves.Find(static curve => curve.InUse)).Bind(static curve => FieldDriver.Read(curve.Driver)).Bind(static driver => driver.Lane),
            }))).Strict();

    internal static Seq<MaterialInput> Inputs(MaterialStep step)
        => (Surfaces(step).Map(static input => input.Input) + MaterialEditor.Leaves(step, step.Stage, "").Map(static leaf => leaf.Field)
            .Filter(field => field is Field<MaterialDesign, Driven<double>> or Field<MaterialDesign, Driven<Unicolour>> or Field<MaterialDesign, Driven<MaterialCase>>
                || Is(step, field, static parameter => parameter is MaterialParameter.Surface or MaterialParameter.Field))
            .Map(field => Input(step, field))).Strict();

    private static Seq<(MaterialInput Input, Option<MaterialStep> Source)> Surfaces(MaterialStep step)
        => MaterialStep.Inputs.Take(step.Stage.Surfaces).Zip(Seq(Lies, Joins), (input, path) => (Input: new MaterialInput(path, input.Title) { IsSurface = true }, Source: input.Source(step)));

    private static MaterialInput Input(MaterialStep step, Field<MaterialDesign> field)
        => new(step.Called(MaterialPath.PathOf(field.Property.Key)), field.Property.Name) {
            IsSurface = Is(step, field, static parameter => parameter is MaterialParameter.Surface), Section = field.Property.Section, Help = field.Property.Help,
        };

    private static bool Is(MaterialStep step, Field<MaterialDesign> field, Func<MaterialParameter, bool> kind)
        => step.Placed(MaterialPath.PathOf(field.Property.Key)).Exists(place => kind(place.Parameter));

    // --- [EDITING]

    internal static Fin<MaterialDesign> Linked(MaterialDesign design, Seq<(string From, string To, string Input)> links, Seq<(string Name, MaterialDesign Part)> added, Seq<string> removed) {
        Seq<(string From, string To, string Input)> held = Joints(design);
        HashSet<string> stages = toHashSet(design.Steps.Map(static step => step.Key));
        bool arranges = removed.Exists(stages.Contains) || added.Exists(static part => !part.Part.Steps.IsEmpty)
            || links.Exists(link => stages.Contains(link.From) && !held.Exists(link.Equals)) || held.Exists(link => stages.Contains(link.From) && !links.Exists(link.Equals));
        HashMap<string, string> names = arranges ? Renamed(Nameless(design), name => design.Step(name).IsSome) : [];
        MaterialRewiring wanted = new(Called(held), Called(links), toHashSet(removed.Map(key => names.Find(key).IfNone(key))));
        return from named in Naming(design, names)
               from grown in added.FoldM(named, (laid, part) => wanted.Laid(laid, part.Name, part.Part)).As()
               from led in wanted.Followed(grown)
               from arranged in arranges ? wanted.Arranged(led) : led
               from left in wanted.Left(arranged)
               select left;

        Seq<(string From, string To, string Input)> Called(Seq<(string From, string To, string Input)> all)
            => all.Map(link => (From: names.Find(link.From).IfNone(link.From), To: names.Find(link.To).IfNone(link.To), link.Input)).Strict();
    }

    internal static Fin<MaterialDesign> Lifted(MaterialDesign design, Seq<string> keys) {
        HashSet<string> chosen = toHashSet(keys);
        Seq<StageRow> rows = StageRow.Of(design).Filter(row => !row.Inner && row.Stages.Exists(chosen.Contains)).Strict();
        HashSet<string> kept = toHashSet(rows.Bind(static row => row.Stages) + design.Fields.Map(static field => field.Key));
        Seq<string> places = Seq(StageList.Formed.Place, StageList.Weathered.Place).Filter(list => rows.Exists(row => string.Equals(row.List, list, StringComparison.Ordinal)))
            + design.Fields.Filter(field => chosen.Contains(field.Key)).Map(static field => field.Place);
        return from alone in rows.IsEmpty ? design : Linked(design, Joints(design).Filter(link => kept.Contains(link.From) && kept.Contains(link.To)).Strict(), [],
                   design.Steps.Map(static step => step.Key).Filter(key => !kept.Contains(key)).Distinct().Strict())
               from library in design.Library
               from empty in MaterialDesign.Of(MaterialEdit.Empty, library)
               from part in places.FoldM(empty, (held, place) => alone.Lifted(place).Bind(each => held.Edit(MaterialEdit.Lay(each)))).As()
               select part;
    }

    internal static Fin<MaterialDesign> With(MaterialDesign design, MaterialDesign part, Option<string> before) {
        HashMap<string, string> own = before.IsSome ? Renamed(Nameless(design), name => design.Step(name).IsSome || part.Step(name).IsSome) : [];
        return from fresh in Naming(part, Renamed(toSeq(part.Steps.DistinctBy(static step => step.Place, StringComparer.Ordinal)).Filter(step => step.Chain.IsNone && step.Name.Exists(name => design.Step(name).IsSome))
                       .Map(static step => (step.Place, Wanted: step.Title)) + Nameless(part), name => design.Step(name).IsSome || part.Step(name).IsSome || own.Exists(held => string.Equals(held, name, StringComparison.Ordinal))))
               from named in Naming(design, own)
               from laid in before.Map(key => own.Find(key).IfNone(key)).Match(Some: key => Under(named, fresh, key), None: () => named.Edit(MaterialEdit.Lay(fresh)))
               select laid;
    }

    [Description("Lays stages under one of a design, on what it lay on until then")]
    private static Fin<MaterialDesign> Under(MaterialDesign design, MaterialDesign part, string taker) {
        Seq<StageRow> rows = StageRow.Of(part).Filter(static row => string.Equals(row.List, StageList.Formed.Place, StringComparison.Ordinal) || string.Equals(row.List, StageList.Weathered.Place, StringComparison.Ordinal)).Strict();
        return from row in StageRow.Of(design).Find(row => row.Takes(taker)).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(taker)))
               from laid in design.Edit(MaterialEdit.Lay(part, place: row.Place))
               from joined in (from first in rows.Head
                               from last in rows.Last
                               where !row.Inner
                               select Linked(laid, (Joints(laid).Filter(link => !string.Equals(link.Input, Lies, StringComparison.Ordinal) || !(row.Takes(link.To) || first.Takes(link.To)))
                                   + design.Step(row.Taking).Bind(static step => step.Before).Map(below => (From: below.Key, To: first.Key, Input: Lies)).ToSeq()
                                   + Seq((From: last.Key, To: row.Key, Input: Lies))).Strict(), [], [])).IfNone(laid)
               select joined;
    }

    private static Seq<(string From, string To, string Input)> Joints(MaterialDesign design) => Of(design).Map(static link => (link.From, link.To, link.Input.Path)).Strict();

    [Description("Entries of the lists of stages that have no name, each with what a name for it can be made of")]
    private static Seq<(string Place, string Wanted)> Nameless(MaterialDesign design)
        => StageRow.Of(design).Filter(static row => row.Name.IsNone && !row.Inner).Map(row => (row.Place, Wanted: design.Step(row.Making).Map(static step => step.Kind).IfNone(row.Place))).Strict();

    private static Fin<MaterialDesign> Naming(MaterialDesign design, HashMap<string, string> names) => design.Edit([.. names.AsIterable().Select(static name => MaterialEdit.Rename(name.Key, name.Value))]);

    [Description("A name for each place, like the one wanted there and unlike every one taken")]
    private static HashMap<string, string> Renamed(Seq<(string Place, string Wanted)> places, Func<string, bool> taken)
        => places.Fold(HashMap<string, string>(), (names, at) => names.Add(at.Place, MaterialDesign.Unused(at.Wanted, name => taken(name) || names.Exists(held => string.Equals(held, name, StringComparison.Ordinal)))));
}
