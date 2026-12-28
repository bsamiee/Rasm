using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Member of a stage, field or part, as (ref material_fired_clay brick) => ref brick.kiln.temperature")]
public delegate ref TControl MaterialMember<TStage, TControl>(ref TStage stage) where TStage : unmanaged where TControl : unmanaged;

[SmartEnum]
[Description("Where the value of a control comes from")]
public sealed partial class MaterialOrigin {
    [Description("Its author set it")]
    public static readonly MaterialOrigin Author = new();

    [Description("The presets of the stage give it")]
    public static readonly MaterialOrigin Preset = new();

    [Description("The presets gave it when the design was made, and give another today")]
    public static readonly MaterialOrigin Earlier = new();
}

// --- [CONTROLS]

[Description("""
    Control of a stage, a field or a list entry, named by its stage and its member. It holds no design, so one serves every design,
    and the stage may be one an earlier edit of the same call adds. Values are in the unit of the record
    """)]
public sealed class MaterialControl<T> where T : notnull {
    private readonly Fin<string> _path;
    private readonly Func<T, Seq<double>> _lanes;
    private readonly Func<Seq<double>, Option<T>> _value;

    [Description("Names something by its number, which no field can drive")]
    private readonly bool _counts;

    [Description("Name of its stage or field, or the place of one without a name")]
    public string Step { get; }

    [Description("As wall.kiln.heat, or why the stage has no such control")]
    public Fin<string> Place => _path.Map(path => $"{Step}.{path}");

    internal MaterialControl(string step, Fin<string> path, Func<T, Seq<double>> lanes, Func<Seq<double>, Option<T>> value, bool counts = false)
        => (Step, _path, _lanes, _value, _counts) = (step, path, lanes, value, counts);

    // --- [READING]

    [Description("Its number and the field it can follow, and which of the two it uses")]
    public Option<Driven<T>> In(MaterialDesign design)
        => from held in Held(design)
           from numbers in held.Step.Numbers(held.Path)
           from value in _value(numbers.Lanes)
           select new Driven<T>(value) {
               Followed = (numbers.Curves.Filter(static curve => curve.InUse) + numbers.Curves.Filter(static curve => !curve.InUse))
                   .Map(curve => new Following<T>(curve.Driver, Response(curve))).Strict(),
               Follows = numbers.Curves.Exists(static curve => curve.InUse),
           };

    [Description("What the presets of its stage give")]
    public Option<T> Standard(MaterialDesign design) => Held(design).Bind(static held => held.Step.Standard(held.Path)).Bind(_value);

    public Option<MaterialOrigin> Origin(MaterialDesign design) => Held(design).Bind(static held => MaterialControls.Origin(held.Step, held.Path));

    [Description("The control as an editor shows it, in the unit a person reads")]
    public Option<Field<MaterialDesign>> Field(MaterialDesign design) => Held(design).Bind(static held => MaterialControls.Field(held.Step, held.Path));

    private Option<(MaterialStep Step, string Path)> Held(MaterialDesign design) => from path in _path.ToOption() from step in design.Step(Step) select (step, path);

    internal Response<T> Response(StepCurve curve)
        => new(curve.Knots.Choose(knot => _value(knot.Value).Map(value => new Knot<T>(knot.At, value))).Strict()) { Blend = curve.Blend, Measure = curve.Measure };

    // --- [EDITS]

    [Description("Sets the number. A field it followed is kept for later")]
    public MaterialEdit Set(T value) => At(place => _counts ? MaterialEdit.Json(place, () => Json(value)) : MaterialEdit.Set(place, _lanes(value)));

    [Description("Sets the number, the field and which of the two it uses")]
    public MaterialEdit Set(Driven<T> value)
        => At(place => value.Followed.Head.Match(
            Some: followed => MaterialEdit.Stated(place, [
                .. Followed(FieldDriver.Read(followed.Driver), followed.Response), ("value", Json(value.Value)), ("follows", JsonValue.Create(value.Follows)),
            ]),
            None: () => MaterialEdit.Json(place, () => Json(value.Value))));

    [Description("""
        Lets a field drive the control through points, each a value of the field and the value the control takes there.
        One point gives a constant, and none passes the field through
        """)]
    public MaterialEdit Follow(string field, params ReadOnlySpan<(double At, T Value)> knots)
        => Follow(field, new Response<T>(toSeq(knots.ToArray()).Map(static knot => new Knot<T>(knot.At, knot.Value)).Strict()));

    public MaterialEdit Follow(string field, Response<T> response, Option<field_lane> lane = default, field_reach reach = default)
        => At(place => MaterialEdit.Stated(place, Followed(Some((field, lane, reach)), response)));

    [Description("Goes back to the number and keeps the field and its points")]
    public MaterialEdit Hold() => At(static place => MaterialEdit.Stated(place, ("follows", JsonValue.Create(false))));

    [Description("Goes back to the number and forgets the field")]
    public MaterialEdit Release() => At(static place => MaterialEdit.Remove($"{place}.field"));

    [Description("Goes back to what the presets give")]
    public MaterialEdit Reset() => At(MaterialEdit.Remove);

    private MaterialEdit At(Func<string, MaterialEdit> edit) => Place.Match(Succ: edit, Fail: MaterialEdit.Failed);

    private Seq<(string Key, Option<JsonNode> Value)> Followed(Option<(string Field, Option<field_lane> Lane, field_reach Reach)> driver, Response<T> response)
        => [
            ("field", MaterialEdit.Text(driver.Map(static held => held.Field).Filter(static field => field.Length > 0 && !field.Contains('.', StringComparison.Ordinal)))),
            ("lane", MaterialEdit.Text(driver.Bind(static held => held.Lane).Map(static lane => lane.ToString()))),
            ("reach", MaterialEdit.Text(driver.Map(static held => held.Reach.ToString()))),
            .. Curved(response),
        ];

    internal Seq<(string Key, Option<JsonNode> Value)> Curved(Response<T> response)
        => [
            ("knots", new JsonArray([.. response.Knots.Map(knot => (JsonNode)new JsonArray(JsonValue.Create(knot.At), Json(knot.Value)))])),
            ("blend", MaterialEdit.Text(response.Blend.Key)),
            ("measure", MaterialEdit.Text(response.Measure.Key)),
        ];

    internal JsonNode Json(T value) => _lanes(value) switch {
        [var only] => JsonValue.Create(only),
        var lanes => new JsonArray([.. lanes.Map(static lane => (JsonNode)JsonValue.Create(lane))]),
    };
}

// --- [RECORDS]

[Description("Part of a stage, or an entry of one of its lists, read and written as the record it is")]
public sealed class MaterialPart<TPart> where TPart : unmanaged {
    private readonly MaterialListing _listing;
    private readonly Fin<string> _path;
    private readonly Option<string> _entry;

    public string Step { get; }

    internal Fin<string> Path => _path;

    [Description("As wall.joints.beds, or why the stage has no such part. The stage itself where that is the record")]
    public Fin<string> Place => _path.Map(path => MaterialMembers.Joined(Step, path));

    [Description("""
        The part as one value of a design. Writing it changes the numbers that differ, as one edit,
        and leaves its name, its preset and what its other controls follow
        """)]
    public Property<MaterialDesign, TPart> Property
        => new(MaterialControls.KeyOf(Step, _path.IfFail("")), (_entry || _listing.Record(typeof(TPart).Name).Map(static record => record.Title)).IfNone(typeof(TPart).Name), In) {
            Section = [Step],
            Write = Some<Func<MaterialDesign, TPart, Fin<MaterialDesign>>>((design, value) => design.Edit(In(design).Match(Some: held => Between(held, value), None: () => Set(value)))),
        };

    internal MaterialPart(MaterialListing listing, string step, Fin<string> path, Option<string> entry = default) => (_listing, Step, _path, _entry) = (listing, step, path, entry);

    // --- [READING]

    public Option<TPart> In(MaterialDesign design) => from path in _path.ToOption() from step in design.Step(Step) from held in step.Record<TPart>(path) select held;

    [Description("Name of the preset it stands on")]
    public Option<string> Base(MaterialDesign design) => from path in _path.ToOption() from step in design.Step(Step) from entry in step.Entry(path) from preset in entry.Base select preset;

    // --- [MEMBERS]

    public MaterialControl<TControl> Control<TControl>(MaterialMember<TPart, TControl> member) where TControl : unmanaged => MaterialMembers.Control(_listing, Step, _path, member);

    public MaterialPart<TInner> Part<TInner>(MaterialMember<TPart, TInner> member) where TInner : unmanaged
        => new(_listing, Step, from path in _path from place in MaterialMembers.Place(_listing, member) select MaterialMembers.Joined(path, place.Path));

    public MaterialRows Rows<TList>(MaterialMember<TPart, TList> member) where TList : unmanaged => MaterialMembers.Rows(_listing, Step, _path, member);

    // --- [EDITS]

    [Description("Starts the part from a preset, which the design keeps")]
    public MaterialEdit Set(MaterialPreset<TPart> preset) => Place.Match(Succ: place => MaterialEdit.Preset(place, preset.Name), Fail: MaterialEdit.Failed);

    [Description("Puts a record in place of the part. Its preset goes, and so does what its controls followed")]
    public MaterialEdit Set(TPart value)
        => Place.Match(Succ: place => MaterialEdit.Of(new Change.Node(place, typeof(TPart).Name, _entry, [.. Bytes(value)])), Fail: MaterialEdit.Failed);

    private MaterialEdit Between(TPart start, TPart end)
        => _listing.Record(typeof(TPart).Name).ToSeq().Bind(record => MaterialMembers.Numbers(_listing, record))
            .Choose(place => from before in place.Read(Bytes(start)) from after in place.Read(Bytes(end)) where before != after select (place.Path, Lanes: toSeq(after)))
            .Fold(MaterialEdit.Empty, (held, change) => held + Place.Match(Succ: place => MaterialEdit.Set($"{place}.{change.Path}", change.Lanes), Fail: MaterialEdit.Failed));

    private static byte[] Bytes(TPart value) => MemoryMarshal.AsBytes(new ReadOnlySpan<TPart>(in value)).ToArray();
}

[Description("List of a stage. An entry is called by its name, or by its number as [2]")]
public sealed class MaterialRows {
    private readonly MaterialListing _listing;
    private readonly Fin<string> _path;
    private readonly Fin<MaterialRecord> _record;

    public string Step { get; }

    public Fin<string> Place => _path.Map(path => $"{Step}.{path}");

    internal MaterialRows(MaterialListing listing, string step, Fin<string> path, Fin<MaterialRecord> record) => (_listing, Step, _path, _record) = (listing, step, path, record);

    // --- [READING]

    public Seq<(Option<string> Name, TRow Row)> In<TRow>(MaterialDesign design) where TRow : unmanaged
        => (from path in _path.ToOption() from step in design.Step(Step) select (Step: step, Path: path)).ToSeq()
            .Bind(static held => toSeq(Enumerable.Range(0, held.Step.Count(held.Path))).Map(index => (held.Step, Path: $"{held.Path}[{index}]")))
            .Choose(static entry => entry.Step.Record<TRow>(entry.Path).Map(row => (entry.Step.Entry(entry.Path).Bind(static held => held.Name), row))).Strict();

    [Description("The entry as one record")]
    public MaterialPart<TRow> Row<TRow>(string row) where TRow : unmanaged
        => new(_listing, Step, _path.Map(path => Entry(path, row)), Some(row).Filter(static name => !name.StartsWith('[')));

    [Description("One control of an entry")]
    public MaterialControl<TControl> Control<TRow, TControl>(string row, MaterialMember<TRow, TControl> member) where TRow : unmanaged where TControl : unmanaged
        => MaterialMembers.Control(_listing, Step, _path.Map(path => Entry(path, row)), member);

    private static string Entry(string path, string row) => row.StartsWith('[') ? path + row : $"{path}.{row}";

    // --- [EDITS]

    [Description("Puts these entries in place of all there are")]
    public MaterialEdit Set<TRow>(params ReadOnlySpan<TRow> rows) where TRow : unmanaged => Filled(toSeq(rows.ToArray()).Map(static row => (Option<string>.None, row)).Strict());

    public MaterialEdit Set<TRow>(params ReadOnlySpan<(string Name, TRow Row)> rows) where TRow : unmanaged
        => Filled(toSeq(rows.ToArray()).Map(static row => (Some(row.Name), row.Row)).Strict());

    public MaterialEdit Add<TRow>(string name, TRow row) where TRow : unmanaged => At(place => StageStart.Of(row).Entered($"{place}[]", name));

    public MaterialEdit Add<TRow>(string name, MaterialPreset<TRow> preset) where TRow : unmanaged => At(place => StageStart.Of(preset).Entered($"{place}[]", name));

    private MaterialEdit Filled<TRow>(Seq<(Option<string> Name, TRow Row)> rows) where TRow : unmanaged
        => At(place => rows.Fold(MaterialEdit.Json(place, static () => new JsonArray()), (held, row) => held + StageStart.Of(row.Row).Entered($"{place}[]", row.Name)));

    private MaterialEdit At(Func<string, MaterialEdit> edit) => Place.Match(Succ: edit, Fail: MaterialEdit.Failed);

    // --- [WEIGHTS]

    [Description("Weight each entry has among the others, none for a list without weights")]
    public Option<Shares> Weights(MaterialDesign design)
        => from weight in Weight.ToOption()
           from path in _path.ToOption()
           from step in design.Step(Step)
           from shares in Shares.Of(toSeq(Enumerable.Range(0, step.Count(path))).Choose(index => step.Lanes($"{path}[{index}].{weight}")).Choose(static lanes => lanes.Head).Strict()).ToOption()
           select shares;

    [Description("Sets the weight of every entry as one edit")]
    public MaterialEdit Weigh(Shares shares)
        => (from weight in Weight from place in Place select (Weight: weight, Place: place)).Match(
            Succ: held => shares.Weights.Map((weight, index) => MaterialEdit.Set($"{held.Place}[{index}].{held.Weight}", weight)).Fold(MaterialEdit.Empty, static (edits, edit) => edits + edit),
            Fail: MaterialEdit.Failed);

    private Fin<string> Weight
        => _record.Bind(static record => record.Parameters.Find(static parameter => parameter is MaterialParameter.Number { Share: true }).Map(static parameter => parameter.Name)
            .ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(record.Name))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Key an editor knows a field by, with the lane of it a control reads and where it reads")]
internal static class FieldDriver {
    internal static Key Of(string field, field_lane lane, field_reach reach) => new Key.Path([new Key.Named(field), new Key.Ordinal((uint)lane), new Key.Ordinal((uint)reach)]);

    internal static Option<(string Field, Option<field_lane> Lane, field_reach Reach)> Read(Key driver)
        => driver switch {
            Key.Path { Segments: [Key.Named { Name: var field }, Key.Ordinal { Index: var lane }, Key.Ordinal { Index: var reach }] } => Some((field, Some((field_lane)lane), (field_reach)reach)),
            Key.Named { Name: var field } => Some((field, Option<field_lane>.None, field_reach.texel)),
            _ => None,
        };
}

internal static class MaterialMembers {
    [Description("Whether a place is another, or lies inside it")]
    internal static bool Within(string place, string outer)
        => outer.Length is 0 || (place.StartsWith(outer, StringComparison.Ordinal) && (place.Length == outer.Length || place[outer.Length] is '.' or '['));

    internal static string Joined(string outer, string inner) => outer.Length is 0 ? inner : inner is "" or ['[', ..] ? outer + inner : $"{outer}.{inner}";

    [Description("Where a member stands in its record")]
    internal static Fin<MaterialPlace> Place<TStage, TControl>(MaterialListing listing, MaterialMember<TStage, TControl> member) where TStage : unmanaged where TControl : unmanaged {
        TStage stage = default;
        int offset = (int)Unsafe.ByteOffset(ref Unsafe.As<TStage, byte>(ref stage), ref Unsafe.As<TControl, byte>(ref member(ref stage)));
        return listing.Record(typeof(TStage).Name).Bind(record => listing.Place(record, offset, Unsafe.SizeOf<TControl>()))
            .ToFin(Fault.Of(MaterialReason.Unknown, new MaterialRefusal(typeof(TStage).Name)));
    }

    internal static MaterialControl<TControl> Control<TStage, TControl>(MaterialListing listing, string step, Fin<string> within, MaterialMember<TStage, TControl> member)
        where TStage : unmanaged where TControl : unmanaged {
        Fin<MaterialPlace> found = Place(listing, member)
            .Bind(place => Fault.Unless(place.Parameter is MaterialParameter.Valued, MaterialReason.Unfit, new MaterialRefusal($"{step}.{place.Path}")).Map(_ => place));
        return new(step, from outer in within from place in found select Joined(outer, place.Path),
            value => found.ToOption().Bind(place => Lanes(place, value)).IfNone([]), lanes => found.ToOption().Map(place => Value(place, lanes)),
            counts: found.Exists(static place => place.Parameter is MaterialParameter.Entry or MaterialParameter.Surface or MaterialParameter.Field or MaterialParameter.Word));

        Option<Seq<double>> Lanes(MaterialPlace place, TControl value) {
            TStage stage = default;
            member(ref stage) = value;
            return place.Read(MemoryMarshal.AsBytes(new ReadOnlySpan<TStage>(in stage))).Map(static lanes => toSeq(lanes));
        }

        TControl Value(MaterialPlace place, Seq<double> lanes) {
            TStage stage = default;
            _ = place.Write(lanes.AsSpan(), MemoryMarshal.AsBytes(new Span<TStage>(ref stage)));
            return member(ref stage);
        }
    }

    internal static MaterialRows Rows<TStage, TList>(MaterialListing listing, string step, Fin<string> within, MaterialMember<TStage, TList> member) where TStage : unmanaged where TList : unmanaged {
        Fin<MaterialPlace> found = Place(listing, member);
        return new(listing, step, from outer in within from place in found select Joined(outer, place.Path), found.Bind(place => (place.Parameter switch {
            MaterialParameter.Rows rows => listing.Record(rows.Record),
            MaterialParameter.Part { Count.IsSome: true } part => listing.Record(part.Record),
            _ => None,
        }).ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal($"{step}.{place.Path}")))));
    }

    [Description("Every number of a record and of the parts it is made of, each entry of an array by itself. Lists lie outside the record")]
    internal static Seq<MaterialPlace> Numbers(MaterialListing listing, MaterialRecord record) {
        return Inside("", record);

        Seq<MaterialPlace> Inside(string path, MaterialRecord inner)
            => inner.Parameters.Bind(parameter => Entries(Joined(path, parameter.Name), parameter.Count).Bind(place => parameter switch {
                MaterialParameter.Part part => listing.Record(part.Record).ToSeq().Bind(held => Inside(place, held)),
                MaterialParameter.Valued => listing.Place(record, place).ToSeq(),
                MaterialParameter.Rows or MaterialParameter.Picture or MaterialParameter.Guide or MaterialParameter.Response => [],
            }));

        static Seq<string> Entries(string path, Option<int> count)
            => count.Match(Some: entries => toSeq(Enumerable.Range(0, entries)).Map(entry => $"{path}[{entry}]"), None: () => Seq(path));
    }
}
