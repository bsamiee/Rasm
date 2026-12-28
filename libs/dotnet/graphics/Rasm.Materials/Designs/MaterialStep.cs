using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;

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
    private readonly Lazy<bool> _moved;

    [Description("Where it stands, as formed[1].with[0] or fields.heat")]
    public string Place { get; }

    public MaterialRecord Stage { get; }

    public Seq<MaterialEntry> Entries { get; }

    [Description("Places inside the record its author set, as kiln.heat. The rest comes from presets")]
    public Seq<string> Stated { get; }

    [Description("Made the surface it starts from, or the first field it reads")]
    public Option<MaterialStep> Before { get; }

    [Description("Made the surface or field a join adds")]
    public Option<MaterialStep> Second { get; }

    public Option<string> Name { get; }

    [Description("Preset it stands on")]
    public Option<string> Base => Entries.Find(static entry => entry.Place.Length is 0).Bind(static entry => entry.Base);

    [Description("What edits and controls call it: its name, else its place")]
    public string Key => Name.IfNone(Place);

    [Description("What a person reads")]
    public string Title => Name.IfNone(Stage.Title);

    [Description("Whether the presets give another value today for a control its author never set")]
    internal bool Moved => _moved.Value;

    internal MaterialListing Listing => _design.Library.Listing;
    internal Seq<MaterialStep> Fields => _design.Fields;

    [Description("Stages that form before it")]
    internal Seq<MaterialStep> Earlier { get; }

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
        _moved = new(() => MaterialMembers.Numbers(Listing, Stage).Exists(place => MaterialControls.Origin(this, place.Path) == Some(MaterialOrigin.Earlier)));

        static Option<string> Given(sbyte* text) => MaterialLibrary.Text(text) switch { "" => None, var held => held };
    }

    private static Option<MaterialStep> Counted(Seq<MaterialStep> steps, uint number) => number switch { 0u => None, _ => steps.At((int)number - 1) };

    // --- [RECORDS]

    [Description("The record at a path, or of the stage itself at an empty one, where it is of the type asked for. Its lists can be read while the design is held")]
    public Option<TRecord> Record<TRecord>(string path = "") where TRecord : unmanaged
        => _design.Retained(() => (path switch {
            "" => Some((nint)_node->record).Filter(_ => Holds<TRecord>(Stage)),
            _ => Placed(path).Filter(place => Inside(place.Parameter).Exists(Holds<TRecord>)).Bind(place => Address((nint)_node->record, place)),
        }).Map(static at => *(TRecord*)at));

    [Description("Name, preset and source of what stands at a path")]
    public Option<MaterialEntry> Entry(string path) {
        string place = Numbered(path);
        return Entries.Find(entry => string.Equals(entry.Place, place, StringComparison.Ordinal));
    }

    [Description("Paths of every part and list entry that is a record of one type")]
    public Seq<string> Parts<TRecord>() where TRecord : unmanaged => Contained("", Stage).Filter(static held => Holds<TRecord>(held.Record)).Map(static held => held.Path).Strict();

    [Description("Entries a list or an array of parts holds now")]
    public int Count(string path) => _design.Retained(() => Placed(path).Bind(list => Entered((nint)_node->record, list)).IfNone(0));

    [Description("Numbers of one control in every entry of a list, in order")]
    internal Seq<double> Each(string list, string member)
        => _design.Retained(() => (from rows in Placed(list)
                                   from inner in Inside(rows.Parameter)
                                   from place in Listing.Place(inner, member)
                                   from start in Start((nint)_node->record, rows)
                                   select toSeq(Enumerable.Range(0, Entered((nint)_node->record, rows).IfNone(0)))
                                       .Choose(entry => Row(start, rows with { Entry = Some(entry) }).Bind(at => Read(at, place)).Bind(static lanes => lanes.Head)).Strict()).IfNone([]));

    [Description("The record of the stage at the empty path, and every part and list entry inside it")]
    internal Seq<(string Path, MaterialRecord Record)> Records => (Path: "", Record: Stage).Cons(Contained("", Stage)).Strict();

    private Seq<(string Path, MaterialRecord Record)> Contained(string path, MaterialRecord record)
        => record.Parameters.Bind(parameter => Inside(parameter).ToSeq().Bind(inner => Entered(MaterialMembers.Joined(path, parameter.Name), parameter)
            .Bind(place => (Path: place, Record: inner).Cons(Contained(place, inner)))));

    private Seq<string> Entered(string path, MaterialParameter parameter)
        => parameter is MaterialParameter.Rows || parameter.Count.IsSome ? toSeq(Enumerable.Range(0, Count(path))).Map(entry => $"{path}[{entry}]") : [path];

    [Description("Members of a record inside the stage that a person sets: none an operation fills, none that only counts a list, and of those that share memory the one its choice names")]
    internal Seq<MaterialParameter> Members(MaterialRecord record, string within)
        => record.Parameters.Filter(parameter => parameter is { Supplied: false, Counts.IsNone: true } and not MaterialParameter.Word { Name: "name" }
            && parameter.When.ForAll(when => Case(MaterialMembers.Joined(within, when.Path)) == Some(when.Case)));

    private Option<string> Case(string path)
        => from place in Placed(path)
           from choice in place.Parameter is MaterialParameter.Choice held ? Some(held) : None
           from value in Lanes(path).Bind(static lanes => lanes.Head)
           from named in choice.Cases.Find(held => held.Value == (long)value)
           select named.Name;

    internal Option<MaterialRecord> Inside(MaterialParameter parameter)
        => parameter switch {
            MaterialParameter.Part part => Listing.Record(part.Record),
            MaterialParameter.Rows rows => Listing.Record(rows.Record),
            MaterialParameter.Valued or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => None,
        };

    private static bool Holds<TRecord>(MaterialRecord record) where TRecord : unmanaged => string.Equals(record.Name, typeof(TRecord).Name, StringComparison.Ordinal);

    // --- [CONTROLS]

    [Description("Numbers of a control in the unit of its record, none where something else stands at the path")]
    public Option<Seq<double>> Lanes(string path) => Numbers(path).Map(static held => held.Lanes);

    [Description("Numbers the presets of the stage give there")]
    public Option<Seq<double>> Standard(string path)
        => _node->standard is null ? None : _design.Retained(() => Placed(path).Bind(place => Read((nint)_node->standard, place)));

    [Description("Whether its author set what stands at a path, or anything inside it")]
    public bool States(string path) {
        string held = Numbered(path);
        return Stated.Exists(place => MaterialMembers.Within(place, held) || MaterialMembers.Within(held, place));
    }

    [Description("Path with every entry by its number, as lots[2].share for lots.red.share")]
    internal string Numbered(string path)
        => Entries.Choose(static entry => from name in entry.Name
                                          from list in Some(entry.Place.LastIndexOf('[')).Filter(static at => at > 0)
                                          select (entry.Place, Alias: $"{entry.Place[..list]}.{name}"))
            .Fold(path, static (held, entry) => MaterialMembers.Within(held, entry.Alias) ? string.Concat(entry.Place, held.AsSpan(entry.Alias.Length)) : held);

    internal Option<MaterialPlace> Placed(string path) => Listing.Place(Stage, Numbered(path));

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
            MaterialParameter.Response => Some((Curve(Driver(0u, field_lane.x, field_reach.texel), *(field_response*)at, 0, int.Max(1, parameter.Lanes), inUse: true), Seq<double>())),
            MaterialParameter.Guide => Some(Guided(*(material_guide*)at)),
            MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Rows or MaterialParameter.Picture => None,
        };

        (StepCurve Curve, Seq<double> Extent) Guided(material_guide guide)
            => (Curve(Driver(guide.field, guide.lane, field_reach.texel), guide.response, 0, int.Max(1, parameter.Lanes), inUse: guide.field is not 0u), [guide.extent.X, guide.extent.Y]);
    }

    // --- [FOLLOWING]

    [Description("Paths of the controls that follow a field")]
    public Seq<string> Following(string field) => Reads.Filter(read => string.Equals(read.Field, field, StringComparison.Ordinal)).Map(static read => read.Path).Distinct().Strict();

    [Description("Every control that takes its value from a field, with the field")]
    internal Seq<(string Path, string Field)> Reads
        => _design.Retained(() => (Controls.Filter(static held => held.InUse).Choose(held => from path in Path(held.Control)
                                                                                             from source in Counted(_design.Fields, held.Control.field)
                                                                                             select (Path: path, Field: source.Key))
            + Records.Bind(held => held.Record.Parameters.Filter(static parameter => parameter is MaterialParameter.Guide or MaterialParameter.Field)
                    .Bind(parameter => Entered(MaterialMembers.Joined(held.Path, parameter.Name), parameter)))
                .Choose(path => (Response(path).Filter(static held => held.Curve.InUse).Bind(static held => FieldDriver.Read(held.Curve.Driver)).Map(static driver => driver.Field)
                    || Lanes(path).Bind(static lanes => lanes.Head).Bind(number => Counted(_design.Fields, (uint)number)).Map(static source => source.Key))
                    .Map(source => (Path: path, Field: source)))).Strict());

    private Seq<(field_control Control, bool InUse)> Controls
        => toSeq(new ReadOnlySpan<field_control>(_node->controls, (int)_node->control_count).ToArray()).Map(static control => (Control: control, InUse: true))
            + toSeq(new ReadOnlySpan<field_control>(_node->held, (int)_node->held_count).ToArray()).Map(static control => (Control: control, InUse: false));

    private Option<string> Path(field_control control) {
        int size = (int)control.lanes * control.scalar.Size;
        return control.rows switch {
            0u => Listing.Place(Stage, (int)control.offset, size).Map(static place => place.Path),
            var list => from rows in Listing.Place(Stage, (int)list - 1, sizeof(field_knot_rows))
                        from row in Inside(rows.Parameter)
                        from place in Listing.Place(row, (int)control.offset, size)
                        select $"{rows.Path}[{control.row}].{place.Path}",
        };
    }

    [Description("What the fields over a control say for the lanes asked for. A field that drives a whole vector answers for one of its lanes too")]
    private Seq<StepCurve> Answers(Seq<(field_control Control, bool InUse, int First)> over, int lanes)
        => over.Filter(held => held.First <= 0 && held.First + held.Control.lanes >= lanes && (held.Control.lanes == lanes || lanes is 1))
            .Map(held => Curve(
                Driver(held.Control.field, held.Control.lanes > lanes && held.Control.lane is field_lane.each ? (field_lane)(-held.First) : held.Control.lane, held.Control.reach),
                held.Control.response, -held.First, lanes, held.InUse)).Strict();

    [Description("Fields over the lanes a place names, with the first lane they drive counted from the first it names")]
    private Seq<(field_control Control, bool InUse, int First)> Overlaid(MaterialPlace place) {
        Seq<MaterialPlace> lists = Around(place).Filter(static outer => outer.Parameter is MaterialParameter.Rows).Strict();
        (uint list, uint row) = lists switch { [] => (0u, 0u), [var outer] => ((uint)outer.Offset + 1u, (uint)outer.Entry.IfNone(0)), _ => (uint.MaxValue, 0u) };
        return place.Parameter is MaterialParameter.Valued valued
            ? Controls.Filter(held => held.Control.rows == list && held.Control.row == row)
                .Map(held => (held.Control, held.InUse, First: ((int)held.Control.offset - place.Offset) / valued.Scalar.Size))
                .Filter(held => held.First < (place.Lane.IsSome ? 1 : valued.Lanes) && held.First + held.Control.lanes > 0).Strict()
            : [];
    }

    private static Seq<MaterialPlace> Around(MaterialPlace place) => place.Within.Map(static outer => outer.Cons(Around(outer))).IfNone([]);

    private static StepCurve Curve(Key driver, field_response response, int first, int lanes, bool inUse)
        => new(driver, toSeq(new ReadOnlySpan<field_knot>(response.knots.first, (int)response.knots.count).ToArray())
                .Map(knot => (At: (double)knot.at, Value: toSeq(Enumerable.Range(first, lanes)).Map(lane => (double)knot.value[lane]).Strict())).Strict(),
            ResponseBlend.Get(response.blend.ToString()), ResponseMeasure.Get(response.measure.ToString()), inUse);

    private Key Driver(uint field, field_lane lane, field_reach reach) => FieldDriver.Of(Counted(_design.Fields, field).Map(static step => step.Key).IfNone(""), lane, reach);

    // --- [MEMORY]

    private Option<nint> Address(nint record, MaterialPlace place)
        => Start(record, place).Bind(start => (place.Parameter, place.Entry) switch {
            (MaterialParameter.Rows, { IsSome: true }) => Row(start, place),
            (MaterialParameter.Rows, _) => None,
            _ => Some(start + place.Offset),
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
        return Inside(list.Parameter).Filter(_ => entry < rows.count).Map(row => first + entry * row.Size);
    }

    private Option<int> Entered(nint record, MaterialPlace list)
        => Start(record, list).Map(start => (list.Parameter, list.Parameter.Count) switch {
            (MaterialParameter.Rows, _) => (int)((field_knot_rows*)(start + list.Offset))->count,
            ( { Stride: var stride }, { IsSome: true } most) => int.Max(
                (new ReadOnlySpan<byte>((void*)(start + list.Offset), most.IfNone(0) * stride).LastIndexOfAnyExcept((byte)0) + stride) / stride,
                Entries.Choose(entry => entry.Place.StartsWith($"{list.Path}[", StringComparison.Ordinal) ? parseInt(entry.Place[(list.Path.Length + 1)..].Split(']')[0]) : None)
                    .Map(static entry => entry + 1).Max(0)),
            _ => 0,
        });

    private Option<Seq<double>> Read(nint record, MaterialPlace place)
        => from valued in place.Parameter is MaterialParameter.Valued held ? Some(held) : None
           from start in Start(record, place)
           from lanes in place.Read(new ReadOnlySpan<byte>((void*)start, place.Offset + (place.Lane.IsSome ? 1 : valued.Lanes) * valued.Scalar.Size))
           select toSeq(lanes).Strict();
}
