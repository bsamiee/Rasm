using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Nodes;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    One thing two designs have otherwise. Its key and names are those of the first design, and it writes there.
    Carrying it over brings the fields, chains and pictures the value uses where the design in hand has none of that name
    """)]
public abstract record MaterialDifference : Difference<MaterialDesign> {
    [Description("Place in the first design, as wall.joints.width. [] stands past the end of a list")]
    public string Here { get; }

    [Description("Place in the second, of another name where unlike stages have a like part. Empty where only the first has it")]
    public string There { get; }

    private protected MaterialDifference(Key key, Seq<string> names, string here, string there) : base(key, names) => (Here, There, Turn) = (here, there, 1d);
}

[Description("Control both have, at another value")]
internal sealed record ControlDifference<T> : MaterialDifference where T : notnull {
    private readonly (MaterialDesign Design, Field<MaterialDesign, T> Field, T Value) _from;
    private readonly (MaterialDesign Design, Field<MaterialDesign, T> Field, T Value) _to;
    private readonly Loan _loan;
    private readonly Differences<T> _between;

    internal ControlDifference((MaterialDesign Design, Field<MaterialDesign, T> Field, T Value) from, (MaterialDesign Design, Field<MaterialDesign, T> Field, T Value) to,
        string here, string there, Loan loan, bool seeds) : base(from.Field.Property.Key, from.Field.Member.Section.Add(from.Field.Member.Name), here, there) {
        Domain<T> domain = to.Field.Member.Domain(to.Design);
        (_from, _to, _loan) = (from, to, loan);
        _between = new(new Property<T, T>(new Key.Path([]), from.Field.Member.Name, static value => Some(value)) {
            Domain = _ => domain,
            Write = Some<Func<T, T, Fin<T>>>(static (_, value) => value),
        }.Differences(from.Value, to.Value));
        Divides = !seeds && domain is not Domain<T>.Offered && _between.Rows.ForAll(static row => row.Divides);
    }

    public override (Option<string> From, Option<string> To) Values(QuantityFormat format) => (Said(format, _from), Said(format, _to));

    private static string Said(QuantityFormat format, (MaterialDesign Design, Field<MaterialDesign, T> Field, T Value) end)
        => end.Field.Member.Domain(end.Design).Worded(format, end.Value).Filter(static text => text.Length > 0).IfNone(() => end.Field.Face(end.Design, end.Value).Name);

    public override Option<double> Share(MaterialDesign state) => _from.Field.Member.Read(state).Map(value => Divides ? _between.Share(value) : EqDefault<T>.Equals(value, _to.Value) ? 1d : 0d);

    protected override Func<MaterialDesign, Fin<MaterialDesign>> Moved(MaterialDesign state, double by) {
        MaterialEdit brought = by > 0d ? _loan.To(state) : MaterialEdit.Empty;
        return (from value in _from.Field.Member.Read(state) from write in _from.Field.Member.Write select (Value: value, Write: write)).Match<Func<MaterialDesign, Fin<MaterialDesign>>>(
            Some: held => {
                Fin<T> next = Divides ? _between.Moved(held.Value, 0d, by) : (by > 0d ? _to : _from).Value;
                return design => next.Bind(value => _from.Field.Member.Read(design) == Some(value) ? design : design.Edit(brought).Bind(ready => held.Write(ready, value)));
            },
            None: static () => static design => design);
    }
}

[Description("What stands at one place of both, written over as a whole")]
internal sealed record PlaceDifference : MaterialDifference {
    private readonly Loan _from;
    private readonly Loan _to;

    internal PlaceDifference(Key key, Seq<string> names, string here, string there, Loan from, Loan to) : base(key, names, here, there) => (_from, _to) = (from, to);

    public override (Option<string> From, Option<string> To) Values(QuantityFormat format) => (_from.Called, _to.Called);

    public override Option<double> Share(MaterialDesign state) => Some(state.Json(Here) == _to.Json ? 1d : 0d);

    protected override Func<MaterialDesign, Fin<MaterialDesign>> Moved(MaterialDesign state, double by) {
        Loan next = by > 0d ? _to : _from;
        MaterialEdit edit = next.Json.Match(Some: text => next.To(state) + MaterialEdit.Of(new Change.Text(Here, text)), None: () => MaterialEdit.Remove(Here));
        return design => design.Json(Here) == next.Json ? design : design.Edit(edit);
    }
}

[Description("Stage or list entry that one of the two has and the other has not")]
internal sealed record EntryDifference : MaterialDifference {
    private readonly string _list;
    private readonly Loan _loan;

    internal EntryDifference(Key key, Seq<string> names, string here, string there, string list, Loan loan) : base(key, names, here, there) => (_list, _loan) = (list, loan);

    private bool Joins => There.Length > 0;

    public override (Option<string> From, Option<string> To) Values(QuantityFormat format) => Joins ? (None, _loan.Called) : (_loan.Called, None);

    public override Option<double> Share(MaterialDesign state) => Some(At(state).IsSome == Joins ? 1d : 0d);

    protected override Func<MaterialDesign, Fin<MaterialDesign>> Moved(MaterialDesign state, double by) {
        bool stands = (by > 0d) == Joins;
        MaterialEdit edit = At(state).Match(
            Some: at => MaterialEdit.Remove(Entry(at)),
            None: () => _loan.To(state) + _loan.Json.Map(text => MaterialEdit.Of(new Change.Text($"{_list}[]", text))).IfNone(MaterialEdit.Empty) + Returned(state.Entries(_list).Count));
        return design => At(design).IsSome == stands ? design : design.Edit(edit);
    }

    [Description("Puts an entry of the first design back where it stood")]
    private MaterialEdit Returned(int count)
        => Some(_loan.Place.LastIndexOf('[')).Filter(at => !Joins && at >= 0).Bind(at => parseInt(_loan.Place[(at + 1)..^1])).Filter(at => at < count)
            .Map(at => MaterialEdit.Move(Entry(count), Entry(at))).IfNone(MaterialEdit.Empty);

    private Option<int> At(MaterialDesign design) => design.Entries(_list).Map(static (text, at) => (Text: text, At: at)).Find(held => Some(held.Text) == _loan.Json).Map(static held => held.At);

    private string Entry(int at) => string.Create(CultureInfo.InvariantCulture, $"{_list}[{at}]");
}

// --- [LENDING]

[Description("Place of a design that another can take")]
internal sealed record Loan(MaterialDesign Design, string Place) {
    internal Option<string> Json => Design.Json(Place);

    [Description("What a person calls it")]
    internal Option<string> Called
        => Design.Stated(Place).Map(static node => node switch {
            JsonObject held => Seq("name", "base", "stage", "chain").Choose(key => Optional(held[key])).Head.Map(static named => $"{named}").IfNone(held.ToJsonString()),
            JsonValue value => $"{value}",
            _ => node.ToJsonString(),
        });

    [Description("Adds the fields, chains and pictures in memory that the place uses. What the other design has by the same name stays")]
    internal MaterialEdit To(MaterialDesign borrower) {
        Seq<string> used = Used([], [Place]);
        HashMap<string, PixelFrame> pictures = Design.Images.Filter(image => Place.Cons(used).Exists(place => MaterialPath.Within(image.Place, place)))
            .Fold(HashMap<string, PixelFrame>(), static (held, image) => image.Picture.Map(picture => held.AddOrUpdate(image.Path, picture)).IfNone(held));
        return used.Filter(place => borrower.Stated(place).IsNone).Choose(place => Design.Json(place).Map(text => MaterialEdit.Of(new Change.Text(place, text))))
            .Fold(MaterialEdit.Holding(pictures), static (edits, edit) => edits + edit);
    }

    private Seq<string> Used(Seq<string> known, Seq<string> places)
        => places.Bind(Uses).Distinct().Filter(place => !known.Exists(held => string.Equals(held, place, StringComparison.Ordinal))).Strict() switch {
            [] => known,
            var found => Used((known + found).Strict(), found),
        };

    private Seq<string> Uses(string place)
        => (Design.Steps + Design.Fields).Bind(step => MaterialPath.Within(step.Place, place) ? step.Reads
                : MaterialPath.Within(place, step.Place) ? step.Reads.Filter(read => MaterialPath.Within(read.Path, MaterialPath.Inside(place, step.Place)))
                : []).Map(static read => $"fields.{read.Field}")
            + Design.Stated(place).ToSeq().Bind(Laid);

    [Description("Chains that a text lays, and the fields it hands them")]
    private static Seq<string> Laid(JsonNode node)
        => node switch {
            JsonObject lay when lay["chain"] is JsonValue chain => $"chains.{chain}".Cons(
                (Optional(lay["fields"]).ToSeq().Bind(static handed => handed is JsonObject rows ? toSeq(rows).Choose(static row => Optional(row.Value)) : [])
                    + Optional(lay["repeat"]).Bind(static repeat => Optional(repeat["field"])).ToSeq()).Map(static field => $"fields.{field}")),
            JsonObject members => toSeq(members).Choose(static member => Optional(member.Value)).Bind(Laid),
            JsonArray rows => toSeq(rows).Choose(static row => Optional(row)).Bind(Laid),
            _ => [],
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Finds what two designs have otherwise: stages of one name, then of one kind in order, then parts of one kind inside stages of different kinds")]
internal static class MaterialComparison {
    [Description("Record of one kind that each design has, with its path inside its stage")]
    private sealed record Pair(MaterialStep Mine, string Here, MaterialStep Theirs, string There, MaterialRecord Record);

    [Description("Stage, field or laid chain of a design, by its place in the text")]
    private sealed record Standing(string Key, string Place) {
        internal string List => Place[..(Place.EndsWith(']') ? Place.LastIndexOf('[') : Place.LastIndexOf('.'))];
        internal bool Named => !Place.EndsWith(']');
    }

    [Description("Gives the second design the names of the first where their stages answer one another, so that all it refers to reads alike")]
    internal static Fin<Seq<Difference<MaterialDesign>>> Between(MaterialDesign from, MaterialDesign to, Seq<string> states) {
        Seq<(string Place, string Before, string After)> names = Answered(Steps(from), Steps(to))
            .Choose(pair => pair.Mine.Name.Filter(name => pair.Theirs.Name != Some(name) && to.Step(name).IsNone)
                .Map(name => (pair.Theirs.Place, Before: pair.Theirs.Key, After: name))).Strict();
        return to.Edit([.. names.Map(static row => MaterialEdit.Rename(row.Place, row.After))])
            .Map(other => Rows(from, other, key => names.Find(row => string.Equals(row.After, key, StringComparison.Ordinal)).Map(static row => row.Before).IfNone(key), states));
    }

    private static Seq<Difference<MaterialDesign>> Rows(MaterialDesign from, MaterialDesign to, Func<string, string> called, Seq<string> states) {
        (Seq<MaterialStep> mine, Seq<MaterialStep> theirs) = (Steps(from), Steps(to));
        Seq<Pair> stages = Answered(mine, theirs);
        Seq<Pair> pairs = stages + Parted(Left(mine, stages, static pair => pair.Mine), Left(theirs, stages, static pair => pair.Theirs));
        Seq<(Standing Mine, Standing Theirs)> chains = Matched(Chains(from, mine), Chains(to, theirs), Alike);
        Seq<Standing> leaving = (Stood(Left(mine, pairs, static pair => pair.Mine)) + Chains(from, mine).Filter(own => !chains.Exists(held => held.Mine == own)))
            .Filter(own => Theirs(own.List).IsSome).Strict();
        Seq<Standing> joining = (Stood(Left(theirs, pairs, static pair => pair.Theirs)) + Chains(to, theirs).Filter(other => !chains.Exists(held => held.Theirs == other)))
            .Filter(other => Mine(other.List).IsSome).Strict();
        Seq<(Standing Mine, Standing Theirs)> replaced = Matched(leaving, joining, Alike);
        return (pairs.Bind(pair => Compared(from, to, called, pair))
            + stages.Bind(pair => MaterialStep.Inputs.Choose(input => Surface(pair, input.List, input.Title)))
            + (chains + replaced).Choose(held => Replaced(new Key.Named(held.Mine.Key), held.Mine.Key, held.Mine.Named ? held.Mine.Place : held.Mine.Key, called(held.Theirs.Key), held.Mine.Place, held.Theirs.Place))
            + joining.Filter(other => !replaced.Exists(held => held.Theirs == other)).Choose(Joining)
            + leaving.Filter(own => !replaced.Exists(held => held.Mine == own)).Choose(Leaving)
            + states.Map(static state => (Name: state, Place: $"variants.{state}")).Choose(state => Replaced(new Key.Named(state.Place), state.Name, state.Place, state.Place, state.Place, state.Place)))
            .Map<Difference<MaterialDesign>>(static row => row).Strict();

        static bool Alike(Standing own, Standing other) => own.Named == other.Named && string.Equals(own.Key, other.Key, StringComparison.Ordinal);

        Option<string> Mine(string list) => Answering(from, stages.Map(static pair => (pair.Theirs, pair.Mine)), list);

        Option<string> Theirs(string list) => Answering(to, stages.Map(static pair => (pair.Mine, pair.Theirs)), list);

        Option<MaterialDifference> Replaced(Key key, string name, string here, string there, string own, string other)
            => from.Json(own) == to.Json(other) ? None : new PlaceDifference(key, [name], here, there, new Loan(from, own), new Loan(to, other));

        Option<MaterialDifference> Surface(Pair pair, Func<string, StageList> list, string title) {
            (string own, string other) = (list(pair.Mine.Key).Place, list(pair.Theirs.Key).Place);
            return (Listed(from, own) && Listed(to, other)) || from.Json(own) == to.Json(other) ? None
                : new PlaceDifference(MaterialPath.KeyOf(pair.Mine.Key, list("").Place.TrimStart('.')), [pair.Mine.Title, title], own, list(called(pair.Theirs.Key)).Place, new Loan(from, own), new Loan(to, other));
        }

        Option<MaterialDifference> Joining(Standing stood)
            => Mine(stood.List).Bind<MaterialDifference>(list => stood.Named
                ? new PlaceDifference(new Key.Named(stood.Key), [stood.Key], $"{list}.{stood.Key}", called(stood.Key), new Loan(from, $"{list}.{stood.Key}"), new Loan(to, stood.Place))
                : new EntryDifference(new Key.Named(stood.Key), [stood.Key], $"{list}[]", called(stood.Key), list, new Loan(to, stood.Place)));

        Option<MaterialDifference> Leaving(Standing stood)
            => Theirs(stood.List).Bind<MaterialDifference>(list => stood.Named
                ? new PlaceDifference(new Key.Named(stood.Key), [stood.Key], stood.Place, "", new Loan(from, stood.Place), new Loan(to, $"{list}.{stood.Key}"))
                : new EntryDifference(new Key.Named(stood.Key), [stood.Key], stood.Key, "", stood.List, new Loan(from, stood.Place)));
    }

    // --- [STAGES]

    private static Seq<MaterialStep> Steps(MaterialDesign design) => toSeq((design.Fields + design.Steps).DistinctBy(static step => step.Place, StringComparer.Ordinal)).Strict();

    private static Seq<Standing> Stood(Seq<MaterialStep> steps) => steps.Map(static step => new Standing(step.Key, step.Place)).Strict();

    [Description("Lays of a chain, which stand in the lists beside the stages")]
    private static Seq<Standing> Chains(MaterialDesign design, Seq<MaterialStep> steps)
        => (Seq(StageList.Formed.Place, StageList.Weathered.Place)
                + design.Stated("chains").ToSeq().Bind(static node => node is JsonObject chains ? toSeq(chains).Map(static chain => $"chains.{chain.Key}.stages") : [])
                + steps.Bind(static step => MaterialStep.Inputs.Map(input => input.List(step.Place).Place)))
            .Bind(list => design.Stated(list).ToSeq().Bind(static node => node is JsonArray rows ? toSeq(rows) : []).Map(static (row, at) => (Row: row, At: at))
                .Choose(held => held.Row is JsonObject lay && lay["chain"] is { } chain ? Some(new Standing($"{lay["name"] ?? chain}", string.Create(CultureInfo.InvariantCulture, $"{list}[{held.At}]"))) : None)).Strict();

    private static Seq<MaterialStep> Left(Seq<MaterialStep> steps, Seq<Pair> pairs, Func<Pair, MaterialStep> side)
        => steps.Filter(step => !pairs.Exists(pair => ReferenceEquals(side(pair), step))).Strict();

    [Description("Each with the first of the others that fits and none took before")]
    private static Seq<(T Mine, T Theirs)> Matched<T>(Seq<T> mine, Seq<T> theirs, Func<T, T, bool> fits) where T : class
        => mine.Fold((Pairs: Seq<(T Mine, T Theirs)>(), Left: theirs), (held, own) => held.Left.Find(other => fits(own, other)).Match(
            Some: other => (held.Pairs.Add((own, other)), held.Left.Filter(kept => !ReferenceEquals(kept, other)).Strict()),
            None: () => held)).Pairs;

    [Description("Stages of one kind, by name and then in order")]
    private static Seq<Pair> Answered(Seq<MaterialStep> mine, Seq<MaterialStep> theirs) {
        Seq<Pair> named = Paired(mine, theirs, static (own, other) => string.Equals(own.Key, other.Key, StringComparison.Ordinal));
        return named + Paired(Left(mine, named, static pair => pair.Mine), Left(theirs, named, static pair => pair.Theirs), static (_, _) => true);

        static Seq<Pair> Paired(Seq<MaterialStep> mine, Seq<MaterialStep> theirs, Func<MaterialStep, MaterialStep, bool> fits)
            => Matched(mine, theirs, (own, other) => string.Equals(own.Stage.Name, other.Stage.Name, StringComparison.Ordinal) && fits(own, other))
                .Map(static held => new Pair(held.Mine, "", held.Theirs, "", held.Mine.Stage)).Strict();
    }

    [Description("Outermost parts of one kind inside stages of different kinds, one at the same path first")]
    private static Seq<Pair> Parted(Seq<MaterialStep> mine, Seq<MaterialStep> theirs) {
        Seq<(MaterialStep Step, string Path, MaterialRecord Record)> offered = Parts(theirs);
        return Parts(mine).Fold(Seq<Pair>(), (held, own) => held.Exists(pair => ReferenceEquals(pair.Mine, own.Step) && MaterialPath.Within(own.Path, pair.Here)) ? held
            : (Offered(held, own, static (path, other) => string.Equals(path, other, StringComparison.Ordinal)) || Offered(held, own, static (_, _) => true))
                .Map(other => held.Add(new Pair(own.Step, own.Path, other.Step, other.Path, own.Record))).IfNone(held));

        Option<(MaterialStep Step, string Path, MaterialRecord Record)> Offered(Seq<Pair> held, (MaterialStep Step, string Path, MaterialRecord Record) own, Func<string, string, bool> fits)
            => offered.Find(other => string.Equals(other.Record.Name, own.Record.Name, StringComparison.Ordinal) && fits(own.Path, other.Path)
                && !held.Exists(pair => ReferenceEquals(pair.Theirs, other.Step) && (MaterialPath.Within(other.Path, pair.There) || MaterialPath.Within(pair.There, other.Path))));

        static Seq<(MaterialStep Step, string Path, MaterialRecord Record)> Parts(Seq<MaterialStep> steps)
            => steps.Bind(static step => step.Records.Filter(static part => part.Path.Length > 0).Map(part => (Step: step, part.Path, part.Record))).Strict();
    }

    private static bool Listed(MaterialDesign design, string list) => design.Stated(list).Exists(static node => node is JsonArray or JsonObject);

    [Description("List that answers one of the other design, none where a stage comes or goes with what holds it")]
    private static Option<string> Answering(MaterialDesign design, Seq<(MaterialStep Own, MaterialStep Answer)> stages, string list)
        => Seq(StageList.Formed.Place, StageList.Weathered.Place, "fields").Find(held => string.Equals(held, list, StringComparison.Ordinal))
            || (MaterialStep.Inputs.Bind(input => stages.Filter(pair => string.Equals(input.List(pair.Own.Place).Place, list, StringComparison.Ordinal))
                    .Map(pair => input.List(pair.Answer.Key).Place)).Head
                || Some(list).Filter(static held => held.StartsWith("chains.", StringComparison.Ordinal))).Filter(held => Listed(design, held));

    // --- [CONTROLS]

    [Description("A row for each control the two hold otherwise, and for each list entry only one of them has")]
    private static Seq<MaterialDifference> Compared(MaterialDesign from, MaterialDesign to, Func<string, string> called, Pair pair) {
        Seq<(string Path, Field<MaterialDesign> Field)> theirs = MaterialEditor.Leaves(pair.Theirs, pair.Record, pair.There).Strict();
        Seq<string> lists = Lists(pair.Theirs, pair.Record, pair.There).Strict();
        return toSeq(MaterialEditor.Leaves(pair.Mine, pair.Record, pair.Here).Choose(own => theirs.Find(other => string.Equals(other.Path, own.Path, StringComparison.Ordinal)).Match(
                Some: other => Unnamed(MaterialPath.PathOf(other.Field.Property.Key)) ? Whole(own.Path, own.Field.Property)
                    : own.Field.Read(new Valued(from, to, other.Field, (here, there) => ($"{pair.Mine.Key}.{here}", $"{called(pair.Theirs.Key)}.{there}", Lent(there), Seeds(here)))),
                None: () => theirs.Find(other => MaterialPath.Within(other.Path, own.Path) || MaterialPath.Within(own.Path, other.Path))
                    .Bind(other => Whole(other.Path.Length < own.Path.Length ? other.Path : own.Path, own.Field.Property)))).DistinctBy(static row => row.Key))
            + Lists(pair.Mine, pair.Record, pair.Here).Filter(list => lists.Exists(held => string.Equals(held, list, StringComparison.Ordinal))).Bind(Unshared);

        bool Unnamed(string path) => pair.Theirs.Reads.Exists(read => MaterialPath.Within(read.Path, path) && read.Field.Contains('.', StringComparison.Ordinal));

        bool Seeds(string path) => pair.Mine.Placed(path).Exists(static place => place.Parameter is MaterialParameter.Number { Seed: true });

        Loan Lent(string path) => new(to, $"{pair.Theirs.Place}.{pair.Theirs.Numbered(path)}");

        Loan Own(string path) => new(from, $"{pair.Mine.Place}.{pair.Mine.Numbered(path)}");

        Option<MaterialDifference> Whole(string path, Property<MaterialDesign> named) {
            (string here, string there) = (MaterialPath.Joined(pair.Here, path), MaterialPath.Joined(pair.There, path));
            (Loan own, Loan other) = (Own(here), Lent(there));
            return own.Json == other.Json ? None
                : new PlaceDifference(MaterialPath.KeyOf(pair.Mine.Key, pair.Mine.Numbered(here)), named.Section.Add(named.Name),
                    $"{pair.Mine.Key}.{here}", $"{called(pair.Theirs.Key)}.{there}", own, other);
        }

        Seq<MaterialDifference> Unshared(string list) {
            (string here, string there) = (MaterialPath.Joined(pair.Here, list), MaterialPath.Joined(pair.There, list));
            (Seq<string> own, Seq<string> other) = (Entries(pair.Mine, here), Entries(pair.Theirs, there));
            return own.Filter(entry => !other.Exists(held => string.Equals(held, entry, StringComparison.Ordinal)))
                    .Map<MaterialDifference>(entry => Entry(entry, $"{pair.Mine.Key}.{here}{entry}", "", Own(here + entry)))
                + other.Filter(entry => !own.Exists(held => string.Equals(held, entry, StringComparison.Ordinal)))
                    .Map<MaterialDifference>(entry => Entry(entry, $"{pair.Mine.Key}.{here}[]", $"{called(pair.Theirs.Key)}.{there}{entry}", Lent(there + entry)));

            EntryDifference Entry(string entry, string at, string answer, Loan loan)
                => new(MaterialPath.KeyOf(pair.Mine.Key, here + entry), [pair.Mine.Title, .. pair.Mine.Placed(here).Map(static place => place.Parameter.Title).ToSeq(), entry.TrimStart('.')],
                    at, answer, $"{pair.Mine.Key}.{here}", loan);
        }
    }

    [Description("Lists of a record inside a stage, by their paths from the record. A drawing is one control and no list")]
    private static Seq<string> Lists(MaterialStep step, MaterialRecord record, string within) {
        string outer = step.Called(within);
        return step.Places(record, step.Placed(within)).Filter(place => place.IsList && step.Listing.Inside(place.Parameter).IsSome && MaterialRows.Drawn(step, place).IsNone)
            .Map(place => MaterialPath.Inside(step.Called(place.Path), outer));
    }

    [Description("Ends of the paths of the entries a list holds, as .red or [2]")]
    private static Seq<string> Entries(MaterialStep step, string list) => step.Names(list).Map(static (name, index) => name.Map(static called => $".{called}").IfNone(() => MaterialPath.Called(None, index))).Strict();

    [Description("Reads a control of the first design beside the one of the second at the same path")]
    private sealed record Valued(MaterialDesign From, MaterialDesign To, Field<MaterialDesign> Other, Func<string, string, (string Here, string There, Loan Loan, bool Seeds)> Places)
        : FieldReader<MaterialDesign, Option<MaterialDifference>> {
        public override Option<MaterialDifference> Read<T>(Field<MaterialDesign, T> field)
            => from other in Optional(Other as Field<MaterialDesign, T>)
               from own in field.Member.Read(From)
               from value in other.Member.Read(To)
               where !EqDefault<T>.Equals(own, value)
               let places = Places(MaterialPath.PathOf(field.Property.Key), MaterialPath.PathOf(other.Property.Key))
               select (MaterialDifference)new ControlDifference<T>((From, field, own), (To, other, value), places.Here, places.There, places.Loan, places.Seeds);

        public override Option<MaterialDifference> Read<T>(Items<MaterialDesign, T> items) => None;
    }
}
