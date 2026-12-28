using System.ComponentModel;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stage, field, part or list entry that has a name, a preset or a source. The stage itself stands at the empty place")]
public sealed record MaterialEntry(string Place, Option<string> Name, Option<string> Base, Option<string> Source);

[Description("Points a control or curve answers with, and what it reads")]
internal sealed record StepCurve(Key Driver, Seq<(double At, Seq<double> Value)> Knots, ResponseBlend Blend, ResponseMeasure Measure, bool InUse);

[Description("Numbers a control holds and every field it can follow. Divided where its lanes follow apart from one another")]
internal sealed record StepNumbers(MaterialPlace Place, Seq<double> Lanes, Seq<StepCurve> Curves, bool Divided);

[Description("One stage or field of a design, as the design holds it")]
public sealed unsafe class MaterialStep {
    private readonly MaterialDesign.Held _design;
    private readonly material_node* _node;
    private readonly Lazy<bool> _earlier;

    [Description("Where it stands, as formed[1].with[0] or fields.heat")]
    public string Place { get; }

    internal MaterialRecord Stage { get; }

    [Description("What it is, as Fired clay")]
    public string Kind => Stage.Title;

    public Seq<MaterialEntry> Entries { get; }

    [Description("Places inside the record its author set, as kiln.heat. The rest comes from presets")]
    public Seq<string> Stated { get; }

    [Description("Made the surface it starts from, or the first field it reads")]
    public Option<MaterialStep> Before { get; }

    [Description("Made the surface or field a join adds")]
    public Option<MaterialStep> Second { get; }

    public Option<string> Name { get; }

    [Description("What a person reads of the preset it stands on")]
    public Option<string> Preset => Entry("").Bind(static entry => entry.Base).Bind(Stage.Preset).Map(static preset => preset.Title);

    [Description("Chain of the design it is a stage of, none where it stands in a list by itself")]
    public Option<string> Chain => Place.Split('.') is ["chains", var chain, ..] ? Some(chain) : None;

    [Description("What edits and controls call it: its name, else its place")]
    public string Key => Name.IfNone(Place);

    [Description("What a person reads")]
    public string Title => Name.IfNone(Kind);

    [Description("Whether the presets give another value today for a control its author never set")]
    internal bool IsEarlier => _earlier.Value;

    internal MaterialListing Listing => _design.Library.Listing;
    internal Seq<MaterialStep> Fields => _design.Fields;

    [Description("Stages whose surface it can read by their number: those that form before a stage, and every one for a field, which stands beside them")]
    internal Seq<MaterialStep> Earlier => Stage.Role == Some(MaterialRole.Field) ? _design.Steps : field;

    [Description("Surfaces a stage takes, the one it starts from first")]
    internal static Seq<(Func<string, StageList> List, string Title, Func<MaterialStep, Option<MaterialStep>> Source)> Inputs { get; } = [
        (StageList.On, "Starts from", static step => step.Before),
        (StageList.With, "Joined with", static step => step.Second),
    ];

    internal MaterialStep(MaterialDesign.Held design, material_node* node, MaterialRecord stage, Seq<MaterialStep> earlier) {
        const string fields = "fields.";
        _node = node;
        (_design, Stage, Place) = (design, stage, MaterialLibrary.Text(node->place));
        Entries = toSeq(new ReadOnlySpan<material_entry>(node->entries, (int)node->entry_count).ToArray())
            .Map(static entry => new MaterialEntry(MaterialLibrary.Text(entry.place), Given(entry.name), Given(entry.@base), Given(entry.source))).Strict();
        Stated = toSeq(new ReadOnlySpan<nint>(node->stated, (int)node->stated_count).ToArray()).Map(static place => MaterialLibrary.Text((sbyte*)place)).Strict();
        Name = Entries.Find(static entry => entry.Place.Length is 0).Bind(static entry => entry.Name)
            || Some(Place.LastIndexOf(fields, StringComparison.Ordinal)).Filter(static at => at >= 0)
                .Map(at => Place[(at + fields.Length)..]).Filter(static name => !name.AsSpan().ContainsAny('.', '['));
        (Earlier, Before, Second) = (earlier, Counted(earlier, node->before), Counted(earlier, node->second));
        _earlier = new(() => Places(Stage).Exists(place => !place.IsList && Origin(place.Path) == Some(MaterialOrigin.Earlier)));

        static Option<string> Given(sbyte* text) => MaterialLibrary.Text(text) switch { "" => None, var held => held };
    }

    private static Option<MaterialStep> Counted(Seq<MaterialStep> steps, uint number) => number switch { 0u => None, _ => steps.At((int)number - 1) };

    // --- [RECORDS]

    [Description("The record at a path, or of the stage itself at an empty one, where it is of the type asked for. Its lists can be read while the design is held")]
    public Option<TRecord> Record<TRecord>(string path = "") where TRecord : unmanaged => Record<TRecord>(path, _node->record);

    private Option<TRecord> Record<TRecord>(string path, void* record) where TRecord : unmanaged
        => record is null ? None : _design.Retained(() => (path switch {
            "" => Some((nint)record).Filter(_ => MaterialPath.Names<TRecord>(Stage)),
            _ => Placed(path).Filter(place => Listing.Inside(place.Parameter).Exists(MaterialPath.Names<TRecord>)).Bind(place => Address((nint)record, place)),
        }).Map(static at => *(TRecord*)at));

    [Description("Name, preset and source of what stands at a path")]
    public Option<MaterialEntry> Entry(string path) {
        string place = Numbered(path);
        return Entries.Find(entry => string.Equals(entry.Place, place, StringComparison.Ordinal));
    }

    [Description("Entries a list or an array of parts holds now")]
    public int Count(string path) => Placed(path).Map(Count).IfNone(0);

    private int Count(MaterialPlace list) => _design.Retained(() => Entered((nint)_node->record, list)).IfNone(0);

    [Description("Name of every entry of a list, in order")]
    internal Seq<Option<string>> Names(string list) => toSeq(Range(0, Count(list))).Map(number => Entry(string.Create(CultureInfo.InvariantCulture, $"{list}[{number}]")).Bind(static entry => entry.Name)).Strict();

    [Description("Numbers of one control in every entry of a list, in order")]
    internal Seq<double> Each(string list, string member)
        => _design.Retained(() => (from rows in Placed(list)
                                   from inner in Listing.Inside(rows.Parameter)
                                   from place in Listing.Place(inner, member)
                                   from start in Start((nint)_node->record, rows)
                                   select toSeq(Range(0, Count(rows)))
                                       .Choose(entry => Row(start, rows with { Entry = Some(entry) }).Bind(at => Read(at, place)).Bind(static lanes => lanes.Head)).Strict()).IfNone([]));

    // --- [PLACES]

    [Description("Every place inside the stage, through the entries its lists have")]
    private Seq<MaterialPlace> Held => Listing.Places(Stage, None, static (record, _) => record.Parameters, Count);

    [Description("Paths of the numbers that draw how its pieces lie and differ. Another number there is another load of the same")]
    public Seq<string> Draws => Paths(static member => member is MaterialParameter.Number { Seed: true });

    [Description("Paths of the years that it or what grew on it has stood")]
    public Seq<string> Ages => Paths(static member => member is MaterialParameter.Number { Unit: parameter_unit.year, Name: nameof(material_growing_years.age) or nameof(material_fading.years) });

    private Seq<string> Paths(Func<MaterialParameter, bool> asked)
        => Listing.Places(Stage).Filter(place => asked(place.Parameter) && place.Around.ForAll(static outer => outer.Entry.IsNone)).Map(static place => place.Path).Strict();

    [Description("Every place that holds a name of a lot, a kind or a joint")]
    internal Seq<string> Words => Held.Filter(static place => place.Parameter is MaterialParameter.Word).Map(static place => place.Path);

    [Description("The record of the stage at the empty path, and every part and list entry inside it")]
    internal Seq<(string Path, MaterialRecord Record)> Records
        => (Path: "", Record: Stage).Cons(Held.Filter(static place => !place.IsList).Choose(place => Listing.Inside(place.Parameter).Map(record => (place.Path, Record: record)))).Strict();

    [Description("Every place a person sets in a record of the stage, through the entries its lists have. A drawing is one place")]
    internal Seq<MaterialPlace> Places(MaterialRecord record, Option<MaterialPlace> within = default)
        => Listing.Places(record, within, (inner, held) => Members(inner, MaterialLibrary.Text(held.Map(static place => place.Path))),
            place => Listing.Inside(place.Parameter).IsNone ? place.Parameter.Count.IfNone(0) : MaterialRows.Drawn(this, place).IsSome ? 0 : Count(place));

    [Description("Members of a record inside the stage that a person sets: none an operation fills, none that only counts a list, and of those that share memory the one its choice names")]
    internal Seq<MaterialParameter> Members(MaterialRecord record, string within)
        => record.Parameters.Filter(parameter => parameter is { Supplied: false, Counts.IsNone: true } and not MaterialParameter.Word { Name: "name" }
            && parameter.When.ForAll(when => Case(MaterialPath.Joined(within, when.Path)) == Some(when.Case)));

    private Option<string> Case(string path)
        => from place in Placed(path)
           from choice in place.Parameter is MaterialParameter.Choice held ? Some(held) : None
           from value in Lanes(path).Bind(static lanes => lanes.Head)
           from named in choice.Cases.Find(held => held.Value == (long)value)
           select named.Name;

    [Description("Path with every entry by its number, as lots[2].share for lots.red.share")]
    internal string Numbered(string path) => Aliases.Fold(path, static (held, entry) => MaterialPath.Moved(held, entry.Alias, entry.Place));

    [Description("Path with every entry by its name where it has one, as lots.red.share for lots[2].share")]
    internal string Called(string path) => Aliases.Rev().Fold(path, static (held, entry) => MaterialPath.Moved(held, entry.Place, entry.Alias));

    private Seq<(string Place, string Alias)> Aliases
        => Entries.Choose(static entry => from name in entry.Name
                                          from list in Some(entry.Place.LastIndexOf('[')).Filter(static at => at > 0)
                                          select (entry.Place, Alias: $"{entry.Place[..list]}.{name}"));

    [Description("What a person reads of all that holds a place, from the stage inward")]
    internal Seq<string> Section(MaterialPlace place)
        => Title.Cons(place.Around.Rev().Map(outer => outer.Entry.Bind(_ => Entry(outer.Path)).Bind(static entry => entry.Name).IfNone(outer.Parameter.Title))).Strict();

    internal Option<MaterialPlace> Placed(string path) => Listing.Place(Stage, Numbered(path));

    // --- [CONTROLS]

    [Description("Numbers of a control in the unit of its record, none where something else stands at the path")]
    public Option<Seq<double>> Lanes(string path) => Numbers(path).Map(static held => held.Lanes);

    [Description("Numbers the presets of the stage give there")]
    public Option<Seq<double>> Standard(string path)
        => _node->standard is null ? None : _design.Retained(() => Placed(path).Bind(place => Read((nint)_node->standard, place)));

    [Description("Whether its author set what stands at a path, or anything inside it")]
    public bool States(string path) {
        string held = Numbered(path);
        return Stated.Exists(place => MaterialPath.Within(place, held) || MaterialPath.Within(held, place));
    }

    [Description("Who set the number at a path, none where no number stands there")]
    internal Option<MaterialOrigin> Origin(string path)
        => Lanes(path).Map(lanes => (States(path), Standard(path)) switch {
            (true, _) or (_, { IsNone: true }) => MaterialOrigin.Author,
            (_, var standard) when standard == Some(lanes) => MaterialOrigin.Preset,
            _ => MaterialOrigin.Earlier,
        });

    [Description("The record the presets of the stage give at a path")]
    internal Option<TRecord> Usual<TRecord>(string path) where TRecord : unmanaged => Record<TRecord>(path, _node->standard);

    [Description("""
        The edit that moves a control a part of its usual range, to see where it acts, and the times such a move goes into that range.
        One that follows a field moves at every point of its curve
        """)]
    internal Option<(MaterialEdit Edit, double Times)> Moved(string path, double part) {
        return from numbers in Numbers(path)
               from parameter in numbers.Place.Parameter is MaterialParameter.Valued valued ? Some(valued) : None
               from moved in numbers.Divided ? Joined(numbers.Lanes.Map((_, lane) => Moved(string.Create(CultureInfo.InvariantCulture, $"{path}[{lane}]"), part)).Somes().Strict()) : Whole(parameter)
               select moved;

        static Option<(MaterialEdit Edit, double Times)> Joined(Seq<(MaterialEdit Edit, double Times)> lanes)
            => lanes.IsEmpty ? None : Some((lanes.Fold(MaterialEdit.Empty, static (held, lane) => held + lane.Edit), lanes.Map(static lane => lane.Times).Max(1d)));

        Option<(MaterialEdit Edit, double Times)> Whole(MaterialParameter.Valued parameter)
            => from held in MaterialValue.Lanes(parameter).In(this, path)
               let curve = held.Following.Map(following => following.Response.Knots.IsEmpty ? following with { Response = Through(parameter, held.Value.Count) } : following)
               from moved in parameter.Moved(curve.Map(static following => following.Response.Knots.Map(static knot => knot.Value).Strict()).IfNone([held.Value]), part)
               select (MaterialValue.Lanes(parameter).Set($"{Key}.{path}", curve.Match(
                   Some: following => held with {
                       Followed = (following with {
                           Response = following.Response with { Knots = following.Response.Knots.Zip(moved.Values, static (knot, value) => knot with { Value = value }).Strict() },
                       }).Cons(held.Followed.Tail).Strict(),
                   },
                   None: () => held with { Value = moved.Values[0] })), moved.Times);

        static Response<Seq<double>> Through(MaterialParameter.Valued parameter, int lanes)
            => new(Seq(parameter.Low.IfNone(0d), parameter.High.IfNone(1d)).Map(end => new Knot<Seq<double>>(end, toSeq(Enumerable.Repeat(end, lanes)).Strict())).Strict()) { Blend = ResponseBlend.Linear };
    }

    internal Option<StepNumbers> Numbers(string path)
        => _design.Retained(() => from place in Placed(path)
                                  from lanes in Read((nint)_node->record, place)
                                  let over = Overlaid(place)
                                  select new StepNumbers(place, lanes, Answers(over, lanes.Count), over.Exists(held => held.Control.lanes < lanes.Count)));

    [Description("Points of a response, or of a guide with the field it reads and the area it is prepared over")]
    internal Option<(StepCurve Curve, Seq<double> Extent)> Response(string path)
        => _design.Retained(() => from place in Placed(path)
                                  from at in Address((nint)_node->record, place)
                                  from held in Curved(at, place.Parameter)
                                  select held);

    private Option<(StepCurve Curve, Seq<double> Extent)> Curved(nint at, MaterialParameter parameter) {
        return parameter switch {
            MaterialParameter.Response => Some((Curve(Driver(0u, FieldLane.X, FieldReach.Texel), *(field_response*)at, 0, int.Max(1, parameter.Lanes), inUse: true), Seq<double>())),
            MaterialParameter.Guide => Some(Guided(*(material_guide*)at)),
            MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Rows or MaterialParameter.Picture => None,
        };

        (StepCurve Curve, Seq<double> Extent) Guided(material_guide guide)
            => (Curve(Driver(guide.field, guide.lane, FieldReach.Texel), guide.response, 0, int.Max(1, parameter.Lanes), inUse: guide.field is not 0u), [guide.extent.X, guide.extent.Y]);
    }

    // --- [FOLLOWING]

    [Description("Paths of the controls that follow a field")]
    public Seq<string> Following(string field) => Reads.Filter(read => string.Equals(read.Field, field, StringComparison.Ordinal)).Map(static read => read.Path).Distinct().Strict();

    [Description("Every control that takes its value from a field, with the field")]
    internal Seq<(string Path, string Field)> Reads
        => _design.Retained(() => (Controls.Filter(static held => held.InUse).Choose(held => from path in Path(held.Control)
                                                                                             from source in Counted(_design.Fields, held.Control.field)
                                                                                             select (Path: path, Field: source.Key))
            + Held.Filter(static place => place is { IsList: false, Parameter: MaterialParameter.Guide or MaterialParameter.Field }).Map(static place => place.Path)
                .Choose(path => (Response(path).Filter(static held => held.Curve.InUse).Bind(static held => FieldDriver.Read(held.Curve.Driver)).Map(static driver => driver.Field)
                    || Lanes(path).Bind(static lanes => lanes.Head).Bind(number => Counted(_design.Fields, (uint)number)).Map(static source => source.Key))
                    .Map(source => (Path: path, Field: source)))).Strict());

    [Description("Every place that reads the surface of a stage by its number, with that stage")]
    internal Seq<(string Path, string Field)> Surfaces
        => Held.Filter(static place => place is { IsList: false, Parameter: MaterialParameter.Surface }).Map(static place => place.Path)
            .Choose(path => Lanes(path).Bind(static lanes => lanes.Head).Bind(number => Counted(Earlier, (uint)number)).Map(stage => (Path: path, Field: stage.Key))).Strict();

    [Description("Paths of the controls that follow one of these fields, or keep it to follow again")]
    internal Seq<string> Keeping(Func<string, bool> fields)
        => _design.Retained(() => Controls.Filter(held => Counted(_design.Fields, held.Control.field).Exists(step => fields(step.Key))).Choose(held => Path(held.Control)).Distinct().Strict());

    private Seq<(field_control Control, bool InUse)> Controls
        => toSeq(new ReadOnlySpan<field_control>(_node->controls, (int)_node->control_count).ToArray()).Map(static control => (Control: control, InUse: true))
            + toSeq(new ReadOnlySpan<field_control>(_node->held, (int)_node->held_count).ToArray()).Map(static control => (Control: control, InUse: false));

    private Option<string> Path(field_control control) {
        int size = (int)control.lanes * control.scalar.Size;
        return control.rows switch {
            0u => Listing.Place(Stage, (int)control.offset, size).Map(static place => place.Path),
            var list => from rows in Listing.Place(Stage, (int)list - 1, sizeof(field_knot_rows))
                        from row in Listing.Inside(rows.Parameter)
                        from place in Listing.Place(row, (int)control.offset, size)
                        select $"{rows.Path}[{control.row}].{place.Path}",
        };
    }

    [Description("What the fields over a control say for the lanes asked for. A field that drives a whole vector answers for one of its lanes too")]
    private Seq<StepCurve> Answers(Seq<(field_control Control, bool InUse, int First)> over, int lanes)
        => over.Filter(held => held.First <= 0 && held.First + held.Control.lanes >= lanes && (held.Control.lanes == lanes || lanes is 1))
            .Map(held => Curve(
                Driver(held.Control.field, held.Control.lanes > lanes && held.Control.lane is FieldLane.Each ? (FieldLane)(-held.First) : held.Control.lane, held.Control.reach),
                held.Control.response, -held.First, lanes, held.InUse)).Strict();

    [Description("Fields over the lanes a place names, with the first lane they drive counted from the first it names")]
    private Seq<(field_control Control, bool InUse, int First)> Overlaid(MaterialPlace place) {
        Seq<MaterialPlace> lists = place.Around.Filter(static outer => outer.Parameter is MaterialParameter.Rows).Strict();
        (uint list, uint row) = lists switch { [] => (0u, 0u), [var outer] => ((uint)outer.Offset + 1u, (uint)outer.Entry.IfNone(0)), _ => (uint.MaxValue, 0u) };
        return place.Parameter is MaterialParameter.Valued valued
            ? Controls.Filter(held => held.Control.rows == list && held.Control.row == row)
                .Map(held => (held.Control, held.InUse, First: ((int)held.Control.offset - place.Offset) / valued.Scalar.Size))
                .Filter(held => held.First < (place.Lane.IsSome ? 1 : valued.Lanes) && held.First + held.Control.lanes > 0).Strict()
            : [];
    }

    private static StepCurve Curve(Key driver, field_response response, int first, int lanes, bool inUse)
        => new(driver, toSeq(new ReadOnlySpan<field_knot>(response.knots.first, (int)response.knots.count).ToArray())
                .Map(knot => (At: (double)knot.at, Value: toSeq(Enumerable.Range(first, lanes)).Map(lane => (double)knot.value[lane]).Strict())).Strict(),
            ResponseBlend.Get(response.blend.ToString()), ResponseMeasure.Get(response.measure.ToString()), inUse);

    private Key Driver(uint field, FieldLane lane, FieldReach reach) => FieldDriver.Of(MaterialLibrary.Text(Counted(_design.Fields, field).Map(static step => step.Key)), lane, reach);

    // --- [MEMORY]

    private Option<nint> Address(nint record, MaterialPlace place)
        => Start(record, place).Bind(start => (place.Parameter, place.Entry) switch {
            (MaterialParameter.Rows, { IsSome: true }) => Row(start, place),
            (MaterialParameter.Rows, _) => None,
            (MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response, _) => Some(start + place.Offset),
        });

    [Description("Start of the record or list entry the offset of a place is counted from")]
    private Option<nint> Start(nint record, MaterialPlace place)
        => place.Within.Match(
            Some: outer => outer.Parameter is MaterialParameter.Rows ? Start(record, outer).Bind(start => Row(start, outer)) : Start(record, outer),
            None: () => Some(record));

    private Option<nint> Row(nint start, MaterialPlace list) {
        field_knot_rows rows = *(field_knot_rows*)(start + list.Offset);
        int entry = list.Entry.IfNone(0);
        nint first = (nint)rows.first;
        return Listing.Inside(list.Parameter).Filter(_ => entry < rows.count).Map(row => first + (nint)entry * row.Size);
    }

    private Option<int> Entered(nint record, MaterialPlace list)
        => Start(record, list).Map(start => (list.Parameter, list.Parameter.Count) switch {
            (MaterialParameter.Rows, _) => (int)((field_knot_rows*)(start + list.Offset))->count,
            ( { Stride: var stride }, { IsSome: true } most) => int.Max(
                (new ReadOnlySpan<byte>((void*)(start + list.Offset), most.IfNone(0) * stride).LastIndexOfAnyExcept((byte)0) + stride) / stride,
                Entries.Choose(entry => entry.Place.StartsWith($"{list.Path}[", StringComparison.Ordinal) ? parseInt(entry.Place[(list.Path.Length + 1)..].Split(']')[0]) : None)
                    .Map(static entry => entry + 1).Max(0)),
            (MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response, _) => 0,
        });

    private Option<Seq<double>> Read(nint record, MaterialPlace place)
        => from valued in place.Parameter is MaterialParameter.Valued held ? Some(held) : None
           from start in Start(record, place)
           from lanes in place.Read(new ReadOnlySpan<byte>((void*)start, place.Offset + (place.Lane.IsSome ? 1 : valued.Lanes) * valued.Scalar.Size))
           select toSeq(lanes).Strict();
}
