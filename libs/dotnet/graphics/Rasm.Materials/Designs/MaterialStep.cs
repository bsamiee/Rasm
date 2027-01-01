using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialEntry(string Place, Option<string> Name, Option<string> Base, Option<string> Source);

internal sealed record StepCurve(Key Driver, Seq<(double At, Seq<double> Value)> Knots, ResponseBlend Blend, ResponseMeasure Measure, bool InUse);

internal sealed record StepNumbers(MaterialPlace Place, Seq<double> Lanes, Seq<StepCurve> Curves, bool Divided);

public sealed unsafe class MaterialStep {
    internal static Seq<(Func<string, StageList> List, MaterialInput Input, Func<MaterialStep, Option<MaterialStep>> Source)> Inputs { get; } = [
        (StageList.On, new MaterialInput(MaterialLinks.Lies, "Starts from") { IsSurface = true }, static step => step.Before),
        (StageList.With, new MaterialInput(MaterialLinks.Joins, "Joined with") { IsSurface = true }, static step => step.Second),
    ];

    private readonly MaterialDesign.Held _design;
    private readonly material_node* _node;
    private readonly Lazy<bool> _earlier;
    private readonly Seq<(string Place, string Alias)> _aliases;
    private readonly Seq<(field_control Control, bool InUse)> _controls;

    public string Place { get; }
    internal MaterialRecord Stage { get; }
    public Seq<MaterialEntry> Entries { get; }
    public Seq<string> Stated { get; }
    public Option<MaterialStep> Before { get; }
    public Option<MaterialStep> Second { get; }
    internal Seq<(MaterialInput Input, Func<string, StageList> List, Option<MaterialStep> Source)> SurfaceInputs
        => Inputs.Take(Stage.Surfaces).Map(surface => (surface.Input, surface.List, surface.Source(this)));
    public Option<string> Name { get; }
    internal Seq<MaterialStep> Earlier => Stage.Role == Some(MaterialRole.Field) ? _design.Steps : field;

    internal MaterialStep(MaterialDesign.Held design, material_node* node, MaterialRecord stage, Seq<MaterialStep> earlier) {
        const string FieldPrefix = "fields.";
        _node = node;
        (_design, Stage, Place) = (design, stage, MaterialLibrary.Text(node->place));
        Entries = Seq(new ReadOnlySpan<material_entry>(node->entries, checked((int)node->entry_count)))
            .Map(static entry => new MaterialEntry(MaterialLibrary.Text(entry.place), Given(entry.name), Given(entry.@base), Given(entry.source))).Strict();
        Stated = Seq(new ReadOnlySpan<nint>(node->stated, checked((int)node->stated_count))).Map(static place => MaterialLibrary.Text((sbyte*)place)).Strict();
        _aliases = Entries.Choose(static entry => from name in entry.Name
                                                  from list in Some(entry.Place.LastIndexOf('[')).Filter(static at => at > 0)
                                                  select (entry.Place, Alias: $"{entry.Place[..list]}.{name}")).Strict();
        _controls = (Seq(new ReadOnlySpan<field_control>(node->controls, checked((int)node->control_count))).Map(static control => (Control: control, InUse: true))
            + Seq(new ReadOnlySpan<field_control>(node->held, checked((int)node->held_count))).Map(static control => (Control: control, InUse: false))).Strict();
        Name = Entries.Find(static entry => entry.Place.Length is 0).Bind(static entry => entry.Name)
            || Some(Place.LastIndexOf(FieldPrefix, StringComparison.Ordinal)).Filter(static at => at >= 0)
                .Map(at => Place[(at + FieldPrefix.Length)..]).Filter(static name => !name.AsSpan().ContainsAny('.', '['));
        (Earlier, Before, Second) = (earlier, Counted(earlier, node->before), Counted(earlier, node->second));
        _earlier = new(() => Places(Stage).Exists(place => !place.IsList && Origin(place.Path) == Some(MaterialOrigin.Earlier)));

        static Option<string> Given(sbyte* text) => MaterialLibrary.Text(text) switch { "" => None, var held => held };
    }

    public string Kind => Stage.Title;
    public Option<string> Preset => Entry("").Bind(static entry => entry.Base).Bind(Stage.Preset).Map(static preset => preset.Title);
    public Option<string> Chain => Place.StartsWith("chains.", StringComparison.Ordinal) && Place.Split('.', 3) is [_, var chain, ..] ? Some(chain) : None;
    public string Key => Name.IfNone(Place);
    public string Title => Name.IfNone(Kind);
    internal bool IsEarlier => _earlier.Value;
    internal MaterialListing Listing => _design.Library.Listing;
    internal Seq<MaterialStep> Fields => _design.Fields;
    private Seq<MaterialPlace> Held => Listing.Places(Stage, None, static _ => true, Count);

    private static Option<MaterialStep> Counted(Seq<MaterialStep> steps, uint number) => number switch { 0u => None, _ => steps.At((int)number - 1) };

    // --- [RECORDS]

    public Option<TRecord> Record<TRecord>(string path = "") where TRecord : unmanaged => _design.Retained(() => Record<TRecord>(path, _node->record));

    private Option<TRecord> Record<TRecord>(string path, void* record) where TRecord : unmanaged
        => record is null ? None : (path switch {
            "" => Some((nint)record).Filter(_ => MaterialPath.Names<TRecord>(Stage)),
            _ => Placed(path).Filter(place => Listing.Inside(place.Parameter).Exists(MaterialPath.Names<TRecord>)).Bind(place => Address((nint)record, place)),
        }).Map(static at => *(TRecord*)at);

    public Option<MaterialEntry> Entry(string path) {
        string place = Numbered(path);
        return Entries.Find(entry => string.Equals(entry.Place, place, StringComparison.Ordinal));
    }

    public int Count(string path) => Placed(path).Map(Count).IfNone(0);

    private int Count(MaterialPlace list) => _design.Retained(() => Entered((nint)_node->record, list)).IfNone(0);

    internal Seq<Option<string>> Names(string list) => toSeq(Range(0, Count(list))).Map(number => Entry(MaterialPath.Indexed(list, number)).Bind(static entry => entry.Name)).Strict();

    internal Seq<double> Each(string list, string member)
        => _design.Retained(() => (from rows in Placed(list)
                                   from inner in Listing.Inside(rows.Parameter)
                                   from place in Listing.Place(inner, member)
                                   from start in Start((nint)_node->record, rows)
                                   select toSeq(Range(0, Count(rows)))
                                       .Choose(entry => Row(start, rows.At(entry)).Bind(at => Read(at, place)).Bind(static lanes => lanes.Head)).Strict()).IfNone([]));

    // --- [PLACES]

    public Seq<string> Draws => Paths(static member => member is MaterialParameter.Number { Seed: true });
    public Seq<string> Ages => Paths(static member => member is MaterialParameter.Number { Unit: parameter_unit.year, Name: nameof(material_growing_years.age) or nameof(material_fading.years) });
    internal Seq<string> Words => Held.Filter(static place => place.Parameter is MaterialParameter.Word).Map(static place => place.Path);

    internal Seq<(string Path, MaterialRecord Record)> Records
        => (Path: "", Record: Stage).Cons(Held.Filter(static place => !place.IsList).Choose(place => Listing.Inside(place.Parameter).Map(record => (place.Path, Record: record)))).Strict();

    private Seq<string> Paths(Func<MaterialParameter, bool> asked)
        => Listing.Places(Stage).Filter(place => asked(place.Parameter) && place.Around.ForAll(static outer => outer.Entry.IsNone)).Map(static place => place.Path).Strict();

    internal Seq<MaterialPlace> Places(MaterialRecord record, Option<MaterialPlace> within = default)
        => Listing.Places(record, within, Shown,
            place => Listing.Inside(place.Parameter).IsNone ? place.Parameter.Count.IfNone(0) : MaterialRows.Drawn(this, place).IsSome ? 0 : Count(place));

    internal bool Shown(MaterialPlace place)
        => place.Parameter is { Supplied: false, Counts.IsNone: true } and not MaterialParameter.Word { Name: "name" }
            && place.Parameter.When.ForAll(when => Case(MaterialPath.Joined(MaterialLibrary.Text(place.Within.Map(static outer => outer.Path)), when.Path)) == Some(when.Case));

    private Option<string> Case(string path)
        => from place in Placed(path)
           from choice in place.Parameter is MaterialParameter.Choice held ? Some(held) : None
           from value in _design.Retained(() => Read((nint)_node->record, place)).Bind(static lanes => lanes.Head)
           from named in choice.Cases.Find(held => held.Value == (long)value)
           select named.Name;

    internal string Numbered(string path) => _aliases.Fold(path, static (held, entry) => MaterialPath.Moved(held, entry.Alias, entry.Place));
    internal string Called(string path) => _aliases.Rev().Fold(path, static (held, entry) => MaterialPath.Moved(held, entry.Place, entry.Alias));

    internal Seq<string> Section(MaterialPlace place)
        => Title.Cons(place.Around.Rev().Map(outer => outer.Entry.Bind(_ => Entry(outer.Path)).Bind(static entry => entry.Name).IfNone(outer.Parameter.Title))).Strict();

    internal Option<MaterialPlace> Placed(string path) => Listing.Place(Stage, Numbered(path));

    // --- [CONTROLS]

    public Option<Seq<double>> Lanes(string path) => _design.Retained(() => Placed(path).Bind(place => Read((nint)_node->record, place)));

    public Option<Seq<double>> Standard(string path)
        => _design.Retained(() => _node->standard is null ? None : Placed(path).Bind(place => Read((nint)_node->standard, place)));

    public bool States(string path) {
        string held = Numbered(path);
        return Stated.Exists(place => MaterialPath.Within(place, held) || MaterialPath.Within(held, place));
    }

    internal Option<MaterialOrigin> Origin(string path)
        => Lanes(path).Map(lanes => (States(path), Standard(path)) switch {
            (true, _) or (_, { IsNone: true }) => MaterialOrigin.Author,
            (_, var standard) when standard == Some(lanes) => MaterialOrigin.Preset,
            _ => MaterialOrigin.Earlier,
        });

    internal Option<TRecord> Usual<TRecord>(string path) where TRecord : unmanaged => _design.Retained(() => Record<TRecord>(path, _node->standard));

    internal Option<(MaterialEdit Edit, double Times)> Moved(string path, double part) {
        return from numbers in Numbers(path)
               from parameter in numbers.Place.Value
               from moved in numbers.Divided ? Joined(numbers.Lanes.Map((_, lane) => Moved(MaterialPath.Indexed(path, lane), part)).Somes().Strict()) : Whole(numbers, parameter)
               select moved;

        static Option<(MaterialEdit Edit, double Times)> Joined(Seq<(MaterialEdit Edit, double Times)> lanes)
            => lanes.IsEmpty ? None : Some((lanes.Fold(MaterialEdit.Empty, static (held, lane) => held + lane.Edit), lanes.Map(static lane => lane.Times).Max(1d)));

        Option<(MaterialEdit Edit, double Times)> Whole(StepNumbers numbers, MaterialParameter.Valued parameter) {
            MaterialValue<Seq<double>> value = MaterialValue.Lanes(parameter);
            return from held in value.In(numbers)
                   let curve = held.Following.Map(following => following.Response.Knots.IsEmpty ? following with { Response = Through(parameter, held.Value.Count) } : following)
                   from moved in parameter.Moved(curve.Map(static following => following.Response.Knots.Map(static knot => knot.Value).Strict()).IfNone([held.Value]), part)
                   select (value.Set($"{Key}.{path}", curve.Match(
                       Some: following => held with {
                           Followed = (following with {
                               Response = following.Response with { Knots = following.Response.Knots.Zip(moved.Values, static (knot, value) => knot with { Value = value }).Strict() },
                           }).Cons(held.Followed.Tail).Strict(),
                       },
                       None: () => held with { Value = moved.Values[0] })), moved.Times);
        }

        static Response<Seq<double>> Through(MaterialParameter.Valued parameter, int lanes)
            => new(Seq(parameter.Low.IfNone(0d), parameter.High.IfNone(1d)).Map(end => new Knot<Seq<double>>(end, toSeq(Enumerable.Repeat(end, lanes)).Strict())).Strict()) { Blend = ResponseBlend.Linear };
    }

    internal Option<StepNumbers> Numbers(string path)
        => _design.Retained(() => from place in Placed(path)
                                  from lanes in Read((nint)_node->record, place)
                                  let over = Overlaid(place)
                                  select new StepNumbers(place, lanes, Answers(over, lanes.Count), over.Exists(held => held.Control.lanes < lanes.Count)));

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

    public Seq<(string Path, string Field)> Reads
        => _design.Retained(() => (_controls.Filter(static held => held.InUse).Choose(held => from path in Path(held.Control)
                                                                                              from source in Counted(_design.Fields, held.Control.field)
                                                                                              select (Path: path, Field: source.Key))
            + Sources(Fields, static parameter => parameter is MaterialParameter.Guide or MaterialParameter.Field)).Strict());

    internal Seq<(string Path, string Field)> Surfaces
        => _design.Retained(() => Sources(Earlier, static parameter => parameter is MaterialParameter.Surface));

    public Seq<string> Following(string field) => Reads.Filter(read => string.Equals(read.Field, field, StringComparison.Ordinal)).Map(static read => read.Path).Distinct().Strict();

    private Seq<(string Path, string Field)> Sources(Seq<MaterialStep> steps, Func<MaterialParameter, bool> takes)
        => Held.Filter(place => !place.IsList && takes(place.Parameter)).Choose(place =>
            from number in place.Parameter is MaterialParameter.Guide
                ? Address((nint)_node->record, place).Map(static at => ((material_guide*)at)->field)
                : Read((nint)_node->record, place).Bind(static lanes => lanes.Head).Map(static lane => (uint)lane)
            from source in Counted(steps, number)
            select (place.Path, Field: source.Key)).Strict();

    internal Seq<string> Keeping(Func<string, bool> fields)
        => _design.Retained(() => _controls.Filter(held => Counted(_design.Fields, held.Control.field).Exists(step => fields(step.Key))).Choose(held => Path(held.Control)).Distinct().Strict());

    private Option<string> Path(field_control control) {
        int size = control.lanes * control.scalar.Size;
        return control.rows switch {
            0u => Listing.Place(Stage, (int)control.offset, size).Map(static place => place.Path),
            var list => from rows in Listing.Place(Stage, (int)list - 1, sizeof(field_knot_rows))
                        from row in Listing.Inside(rows.Parameter)
                        from place in Listing.Place(row, (int)control.offset, size)
                        select $"{rows.Path}[{control.row}].{place.Path}",
        };
    }

    private Seq<StepCurve> Answers(Seq<(field_control Control, bool InUse, int First)> over, int lanes)
        => over.Filter(held => held.First <= 0 && held.First + held.Control.lanes >= lanes && (held.Control.lanes == lanes || lanes is 1))
            .Map(held => Curve(
                Driver(held.Control.field, held.Control.lanes > lanes && held.Control.lane is FieldLane.Each ? (FieldLane)(-held.First) : held.Control.lane, held.Control.reach),
                held.Control.response, -held.First, lanes, held.InUse)).Strict();

    private Seq<(field_control Control, bool InUse, int First)> Overlaid(MaterialPlace place) {
        Seq<MaterialPlace> lists = place.Around.Filter(static outer => outer.Parameter is MaterialParameter.Rows).Strict();
        (uint list, uint row) = lists switch { [] => (0u, 0u), [var outer] => ((uint)outer.Offset + 1u, (uint)outer.Entry.IfNone(0)), _ => (uint.MaxValue, 0u) };
        return place.Parameter is MaterialParameter.Valued valued
            ? _controls.Filter(held => held.Control.rows == list && held.Control.row == row)
                .Map(held => (held.Control, held.InUse, First: ((int)held.Control.offset - place.Offset) / valued.Scalar.Size))
                .Filter(held => held.First < place.Lanes && held.First + held.Control.lanes > 0).Strict()
            : [];
    }

    private static StepCurve Curve(Key driver, field_response response, int first, int lanes, bool inUse)
        => new(driver, Seq(new ReadOnlySpan<field_knot>(response.knots.first, checked((int)response.knots.count)))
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

    private Option<nint> Start(nint record, MaterialPlace place)
        => place.Within.Match(
            Some: outer => outer.Parameter is MaterialParameter.Rows ? Start(record, outer).Bind(start => Row(start, outer)) : Start(record, outer),
            None: () => Some(record));

    private Option<nint> Row(nint start, MaterialPlace list) {
        field_knot_rows rows = *(field_knot_rows*)(start + list.Offset);
        int entry = list.Entry.IfNone(0);
        nint first = (nint)rows.first;
        return Listing.Inside(list.Parameter).Filter(_ => entry >= 0 && entry < rows.count).Map(row => first + (nint)entry * row.Size);
    }

    private Option<int> Entered(nint record, MaterialPlace list)
        => Start(record, list).Map(start => (list.Parameter, list.Parameter.Count) switch {
            (MaterialParameter.Rows, _) => checked((int)((field_knot_rows*)(start + list.Offset))->count),
            ( { Stride: var stride }, { IsSome: true } most) => int.Max(
                (new ReadOnlySpan<byte>((void*)(start + list.Offset), most.IfNone(0) * stride).LastIndexOfAnyExcept((byte)0) + stride) / stride,
                Entries.Choose(entry => entry.Place.StartsWith($"{list.Path}[", StringComparison.Ordinal) ? parseInt(entry.Place[(list.Path.Length + 1)..].Split(']')[0]) : None)
                    .Map(static entry => entry + 1).Max(0)),
            (MaterialParameter.Valued or MaterialParameter.Part or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response, _) => 0,
        });

    private Option<Seq<double>> Read(nint record, MaterialPlace place)
        => from valued in place.Value
           from at in Address(record, place)
           select valued.Conversion.Read(new ReadOnlySpan<byte>((void*)at, place.Lanes * valued.Scalar.Size), place.Lanes);
}
