using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Wacton.Unicolour;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate ref TControl MaterialMember<TStage, TControl>(ref TStage stage) where TStage : unmanaged where TControl : unmanaged;

[SmartEnum]
public sealed partial class MaterialOrigin {
    public static readonly MaterialOrigin Author = new();

    public static readonly MaterialOrigin Preset = new();

    public static readonly MaterialOrigin Earlier = new();
}

// --- [VALUES]

internal sealed record MaterialValue<T>(Func<T, Seq<double>> Lanes, Func<Seq<double>, Option<T>> Of) where T : notnull {
    internal bool Counts { get; init; }

    internal Option<Driven<T>> In(MaterialStep step, string path)
        => from numbers in step.Numbers(path)
           from value in Of(numbers.Lanes)
           select new Driven<T>(value) {
               Followed = (numbers.Curves.Filter(static curve => curve.InUse) + numbers.Curves.Filter(static curve => !curve.InUse))
                   .Map(curve => new Following<T>(curve.Driver, Response(curve))).Strict(),
               Follows = numbers.Curves.Exists(static curve => curve.InUse),
           };

    internal Response<T> Response(StepCurve curve)
        => new(curve.Knots.Choose(knot => Of(knot.Value).Map(value => new Knot<T>(knot.At, value))).Strict()) { Blend = curve.Blend, Measure = curve.Measure };

    // --- [EDITS]

    internal Option<MaterialDesign> Unset(MaterialDesign design, string step, string path, T wanted)
        => from now in design.Step(step)
           where now.Standard(path).Bind(lanes => Of(lanes)) == Some(wanted)
           from back in design.Edit(MaterialEdit.Remove(MaterialPath.Joined(step, path))).ToOption()
           where back.Step(step).Bind(held => In(held, path)) == Some(new Driven<T>(wanted))
           select back;

    internal MaterialEdit Set(string place, T value) => Counts ? MaterialEdit.Json(place, () => Json(value)) : MaterialEdit.Set(place, Lanes(value));

    internal MaterialEdit Set(string place, Driven<T> value)
        => value.Followed.Head.Match(
            Some: followed => MaterialEdit.Stated(place, [
                .. Followed(FieldDriver.Read(followed.Driver), followed.Response), ("value", Json(value.Value)), ("follows", JsonValue.Create(value.Follows)),
            ]),
            None: () => MaterialEdit.Json(place, () => Json(value.Value)));

    internal Seq<(string Key, Option<JsonNode> Value)> Followed(Option<(string Field, Option<FieldLane> Lane, FieldReach Reach)> driver, Response<T> response)
        => [
            ("field", MaterialEdit.Text(driver.Map(static held => held.Field).Filter(static field => field.Length > 0 && !field.Contains('.', StringComparison.Ordinal)))),
            ("lane", driver.Bind(static held => held.Lane).Map<JsonNode>(static lane => JsonValue.Create((uint)lane))),
            ("reach", driver.Map<JsonNode>(static held => JsonValue.Create((uint)held.Reach))),
            .. Curved(response),
        ];

    internal Seq<(string Key, Option<JsonNode> Value)> Curved(Response<T> response)
        => [
            ("knots", new JsonArray([.. response.Knots.Map(knot => (JsonNode)new JsonArray(JsonValue.Create(knot.At), Json(knot.Value)))])),
            ("blend", MaterialEdit.Text(response.Blend.Key)),
            ("measure", MaterialEdit.Text(response.Measure.Key)),
        ];

    private JsonNode Json(T value) => Lanes(value) switch {
        [var only] => JsonValue.Create(only),
        var lanes => new JsonArray([.. lanes.Map(static lane => (JsonNode)JsonValue.Create(lane))]),
    };
}

// --- [CONTROLS]

public sealed class MaterialControl<T> where T : unmanaged {
    private readonly MaterialListing _listing;
    private readonly Fin<string> _path;
    private readonly Option<MaterialValue<T>> _value;

    private readonly Option<string> _name;

    public string Step { get; }

    public Fin<string> Place => _path.Map(path => MaterialPath.Joined(Step, path));

    public Property<MaterialDesign, T> Property
        => new(MaterialPath.KeyOf(Step, _path.IfFail("")), (_name || _listing.Record(typeof(T).Name).Map(static record => record.Title)).IfNone(typeof(T).Name), Read) {
            Section = [Step],
            Default = Some(Standard),
            Write = Some<Func<MaterialDesign, T, Fin<MaterialDesign>>>((design, value) =>
                (from held in Held(design)
                 from own in _value
                 where own.In(held.Step, held.Path).Exists(static driven => driven.Followed.IsEmpty)
                 from back in own.Unset(design, Step, held.Path, value)
                 select back).Match(
                    Some: static back => back,
                    None: () => design.Edit(Read(design).Filter(_ => _value.IsNone).Match(Some: held => Between(held, value), None: () => Set(value))))),
        };

    public Seq<MaterialPreset> Presets => _listing.Presets<T>();

    public Field<MaterialDesign, MaterialPreset> Preset
        => Row.Of<MaterialDesign, MaterialPreset>("Preset", Base, (design, preset) => design.Edit(Set(preset)), _ => new Domain<MaterialPreset>.Offered(Presets),
            MaterialPath.KeyOf(Step, MaterialPath.Joined(_path.IfFail(""), "base"))) with {
            Face = static (_, preset) => new Item<MaterialPreset>(preset.Title) { Section = preset.Family, Note = preset.Source, Terms = preset.Synonyms },
        };

    internal MaterialControl(MaterialListing listing, string step, Fin<string> path, Option<string> name = default, Option<MaterialValue<T>> value = default)
        => (_listing, Step, _path, _name, _value) = (listing, step, path, name, value);

    // --- [READING]

    public Option<T> Read(MaterialDesign design) => In(design).Map(static held => held.Value);

    public Option<Driven<T>> In(MaterialDesign design)
        => Held(design).Bind(held => _value.Match(Some: value => value.In(held.Step, held.Path), None: () => held.Step.Record<T>(held.Path).Map(static record => new Driven<T>(record))));

    public Option<T> Standard(MaterialDesign design)
        => Held(design).Bind(held => _value.Match(Some: value => held.Step.Standard(held.Path).Bind(value.Of), None: () => held.Step.Usual<T>(held.Path)));

    public Option<MaterialOrigin> Origin(MaterialDesign design) => Held(design).Bind(static held => held.Step.Origin(held.Path));

    public Option<MaterialPreset> Base(MaterialDesign design)
        => Held(design).Bind(static held => held.Step.Entry(held.Path)).Bind(static entry => entry.Base).Map(name => _listing.Preset(typeof(T).Name, name));

    public Option<string> Source(MaterialDesign design) => Held(design).Bind(static held => held.Step.Entry(held.Path)).Bind(static entry => entry.Source);

    public Option<Field<MaterialDesign>> Field(MaterialDesign design) => Held(design).Bind(static held => MaterialEditor.Field(held.Step, held.Path));

    public Seq<Row<MaterialDesign>> Fields(MaterialDesign design, params Seq<MeasuredProperty> measures)
        => (from held in Held(design) from record in _listing.Record(typeof(T).Name) select MaterialEditor.Fields(design, held.Step, record, held.Path, measures)).IfNone([]);

    private Option<(MaterialStep Step, string Path)> Held(MaterialDesign design) => from path in _path.ToOption() from step in design.Step(Step) select (step, path);

    // --- [MEMBERS]

    public MaterialControl<TInner> Control<TInner>(MaterialMember<T, TInner> member) where TInner : unmanaged {
        Fin<MaterialPlace> found = MaterialPath.Of(_listing, member);
        return new(_listing, Step, Inside(found), found.ToOption().Filter(static place => place.Parameter is MaterialParameter.Valued).Map(static place => place.Title), found.ToOption().Bind(MaterialValue.Of<TInner>));
    }

    public MaterialRows Rows<TList>(MaterialMember<T, TList> member) where TList : unmanaged {
        Fin<MaterialPlace> found = MaterialPath.Of(_listing, member);
        return new(_listing, Step, Inside(found), found.Bind(place => Some(place).Filter(static held => held.IsList).Bind(held => _listing.Inside(held.Parameter))
            .ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal($"{Step}.{place.Path}")))));
    }

    private Fin<string> Inside(Fin<MaterialPlace> found) => from path in _path from place in found select MaterialPath.Joined(path, place.Path);

    // --- [EDITS]

    public MaterialEdit Set(T value)
        => At(place => _value.Match(Some: held => held.Set(place, value), None: () => MaterialEdit.Of(new Change.Node(place, typeof(T), _name, [.. MaterialPath.Bytes(value)]))));

    public MaterialEdit Set(Driven<T> value) => Driving((place, held) => held.Set(place, value));

    public MaterialEdit Set(MaterialPreset preset) => MaterialEdit.At(Place.Bind(place => preset.Fits(typeof(T).Name, place)), place => MaterialEdit.Preset(place, preset.Name));

    public MaterialEdit Set(string name) => At(place => MaterialEdit.Set(place, name));

    public MaterialEdit Set(PixelFrame picture) => At(place => MaterialEdit.Set(place, picture));

    public MaterialEdit Follow(string field, params ReadOnlySpan<(double At, T Value)> knots)
        => Follow(field, new Response<T>(toSeq(knots.ToArray()).Map(static knot => new Knot<T>(knot.At, knot.Value)).Strict()));

    public MaterialEdit Follow(string field, Response<T> response, Option<FieldLane> lane = default, FieldReach reach = default)
        => Driving((place, held) => MaterialEdit.Stated(place, held.Followed(Some((field, lane, reach)), response)));

    public MaterialEdit Hold() => At(static place => MaterialEdit.Stated(place, ("follows", JsonValue.Create(value: false))));

    public MaterialEdit Release() => At(static place => MaterialEdit.Remove($"{place}.field"));

    public MaterialEdit Reset() => At(MaterialEdit.Remove);

    private MaterialEdit At(Func<string, MaterialEdit> edit) => MaterialEdit.At(Place, edit);

    private MaterialEdit Driving(Func<string, MaterialValue<T>, MaterialEdit> edit)
        => At(place => _value.Match(Some: held => edit(place, held), None: () => MaterialEdit.Failed(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(place)))));

    private MaterialEdit Between(T start, T end)
        => _listing.Record(typeof(T).Name).ToSeq().Bind(_listing.Places).Filter(static place => !place.IsList)
            .Choose(place => from before in place.Read(MaterialPath.Bytes(start)) from after in place.Read(MaterialPath.Bytes(end)) where before != after select (place.Path, Lanes: toSeq(after)))
            .Fold(MaterialEdit.Empty, (held, change) => held + At(place => MaterialEdit.Set($"{place}.{change.Path}", change.Lanes)));
}

public sealed class MaterialRows {
    private const string Columns = nameof(material_bond_drawing.columns);

    private readonly MaterialListing _listing;
    private readonly Fin<string> _path;
    private readonly Fin<MaterialRecord> _record;

    public string Step { get; }

    public Fin<string> Place => _path.Map(path => MaterialPath.Joined(Step, path));

    internal MaterialRows(MaterialListing listing, string step, Fin<string> path, Fin<MaterialRecord> record) => (_listing, Step, _path, _record) = (listing, step, path, record);

    private Key Key => MaterialPath.KeyOf(Step, _path.IfFail(""));

    // --- [ENTRIES]

    public Seq<MaterialPreset> Presets => _record.Map(static record => record.Presets).IfFail([]);

    public Seq<(Option<string> Name, TRow Row)> In<TRow>(MaterialDesign design) where TRow : unmanaged
        => (from path in _path.ToOption() from step in design.Step(Step) select step.Names(path).Map((name, index) => (Name: name, Row: step.Record<TRow>(string.Create(CultureInfo.InvariantCulture, $"{path}[{index}]")))))
            .ToSeq().Flatten().Choose(static entry => entry.Row.Map(row => (entry.Name, Row: row))).Strict();

    public MaterialControl<TRow> Row<TRow>(string row) where TRow : unmanaged
        => new(_listing, Step, _path.Map(path => row.StartsWith('[') ? path + row : $"{path}.{row}"), Some(row).Filter(static name => !name.StartsWith('[')));

    public MaterialEdit Set<TRow>(params ReadOnlySpan<TRow> rows) where TRow : unmanaged => Filled(toSeq(rows.ToArray()).Map(static row => (Option<string>.None, row)).Strict());

    public MaterialEdit Set<TRow>(params ReadOnlySpan<(string Name, TRow Row)> rows) where TRow : unmanaged
        => Filled(toSeq(rows.ToArray()).Map(static row => (Some(row.Name), row.Row)).Strict());

    public MaterialEdit Add<TRow>(string name, TRow row) where TRow : unmanaged => MaterialEdit.At(Place, place => StageStart.Of(row).Entered($"{place}[]", name));

    public MaterialEdit Add(string name, MaterialPreset preset)
        => MaterialEdit.At(from place in Place from record in _record from held in preset.Fits(record.Name, place) select held, place => StageStart.Of(preset).Entered($"{place}[]", name));

    private MaterialEdit Filled<TRow>(Seq<(Option<string> Name, TRow Row)> rows) where TRow : unmanaged
        => MaterialEdit.At(Place, place => rows.Fold(MaterialEdit.Json(place, static () => new JsonArray()), (held, row) => held + StageStart.Of(row.Row).Entered($"{place}[]", row.Name)));

    // --- [WEIGHTS]

    public Property<MaterialDesign, Shares> Weights {
        get {
            return new(Key, Titled, design => Weighed(design, static (step, place) => step.Lanes(place))) {
                Section = [Step],
                Default = Some(Standard),
                Write = Some<Func<MaterialDesign, Shares, Fin<MaterialDesign>>>((design, shares) => design.Edit(Standard(design).Map(static usual => usual.Weights) == Some(shares.Weights) ? Unweigh(shares.Rows.Count) : Weigh(shares))),
            };

            Option<Shares> Standard(MaterialDesign design) => Weighed(design, static (step, place) => step.Standard(place));

            MaterialEdit Unweigh(int count)
                => Weighing(static (place, _) => MaterialEdit.Remove(place), toSeq(Enumerable.Repeat(0d, count)));

            Option<Shares> Weighed(MaterialDesign design, Func<MaterialStep, string, Option<Seq<double>>> read)
                => from weight in Weight.ToOption()
                   from path in _path.ToOption()
                   from step in design.Step(Step)
                   from weights in toSeq(Range(0, step.Count(path))).Traverse(index => read(step, string.Create(CultureInfo.InvariantCulture, $"{path}[{index}].{weight}")).Bind(static lanes => lanes.Head)).As()
                   from shares in Shares.Of(weights).ToOption()
                   select shares;
        }
    }

    public MaterialEdit Weigh(Shares shares) => Weighing(static (place, weight) => MaterialEdit.Set(place, weight), shares.Weights);

    private MaterialEdit Weighing(Func<string, double, MaterialEdit> edit, Seq<double> weights)
        => (from weight in Weight from place in Place select (Weight: weight, Place: place)).Match(
            Succ: held => weights.Map((weight, index) => edit(string.Create(CultureInfo.InvariantCulture, $"{held.Place}[{index}].{held.Weight}"), weight)).Fold(MaterialEdit.Empty, static (edits, next) => edits + next),
            Fail: MaterialEdit.Failed);

    internal Fin<string> Weight
        => _record.Bind(static record => record.Parameters.Find(static parameter => parameter is MaterialParameter.Number { Share: true }).Map(static parameter => parameter.Name)
            .ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(record.Name))));

    // --- [DRAWINGS]

    public Property<MaterialDesign, CellGrid<string>> Squares
        => new(Key, Titled, design =>
            from path in _path.ToOption()
            from step in design.Step(Step)
            from letter in Letter.ToOption()
            from columns in step.Lanes(MaterialPath.Beside(path, Columns)).Bind(static lanes => lanes.Head)
            let names = step.Names(MaterialPath.Beside(path, letter.List)).Map(MaterialPath.Called).Strict()
            select new CellGrid<string>((int)columns, [.. step.Each(path, letter.Name).Map(number => MaterialLibrary.Text(names.At(int.Max(0, (int)number - 1)).Filter(_ => number > 0d)))])) {
            Section = [Step],
            Write = Some<Func<MaterialDesign, CellGrid<string>, Fin<MaterialDesign>>>((design, drawing) =>
                from place in Place
                from letter in Letter
                from drawn in design.Edit(MaterialEdit.Set(MaterialPath.Beside(place, Columns), drawing.Columns) + Listed(place, letter, toSeq(drawing.Cells), static name =>
                    MaterialPath.Numbered(name).Match<JsonNode>(Some: static number => JsonValue.Create(number), None: () => JsonValue.Create(name))))
                select drawn),
        };

    public Property<MaterialDesign, Seq<int>> Numbers
        => new(Key, Titled, design =>
            from path in _path.ToOption()
            from step in design.Step(Step)
            from member in Member.ToOption()
            select step.Each(path, member.Name).Map(static number => (int)number - 1).Strict()) {
            Section = [Step],
            Write = Some<Func<MaterialDesign, Seq<int>, Fin<MaterialDesign>>>((design, numbers) =>
                from place in Place
                from member in Member
                from drawn in design.Edit(Listed(place, member, numbers, static number => JsonValue.Create(number + 1)))
                select drawn),
        };

    internal static Option<Field<MaterialDesign, CellGrid<string>>> Drawn(MaterialStep step, MaterialPlace place)
        => from record in place is { IsList: true, Parameter: MaterialParameter.Rows } ? step.Listing.Inside(place.Parameter) : None
           from around in place.Within.Match(Some: outer => step.Listing.Inside(outer.Parameter), None: () => Some(step.Stage))
           where record.Parameters is [MaterialParameter.Entry] && around.Parameters.Exists(static member => string.Equals(member.Name, Columns, StringComparison.Ordinal))
           select new Field<MaterialDesign, CellGrid<string>>(new MaterialRows(step.Listing, step.Key, place.Path, record).Squares with {
               Name = place.Parameter.Title,
               Help = place.Parameter.Meaning,
               Section = step.Section(place),
           });

    private string Titled => _path.Map(static path => path[(path.LastIndexOf('.') + 1)..]).IfFail(Step);

    private Fin<MaterialParameter> Member
        => _record.Bind(static record => (record.Parameters is [var only] ? Some(only) : None).ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(record.Name))));

    private Fin<MaterialParameter.Entry> Letter
        => Member.Bind(static member => (member is MaterialParameter.Entry letter ? Some(letter) : None).ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(member.Name))));

    private static MaterialEdit Listed<T>(string place, MaterialParameter member, Seq<T> values, Func<T, JsonNode> written)
        => MaterialEdit.Json(place, () => new JsonArray([.. values.Map(value => (JsonNode)new JsonObject { [member.Name] = written(value) })]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialDrawings {
    extension(MaterialControl<material_bond_drawing> drawing) {
        public Property<MaterialDesign, int> Shift {
            get {
                MaterialControl<uint> step = drawing.Control(static (ref held) => ref held.step);
                MaterialControl<uint> columns = drawing.Control(static (ref held) => ref held.columns);
                return new(step.Property.Key, "Shift", design => step.Read(design).Map(static held => -(int)held)) {
                    Section = [drawing.Step],
                    Write = Some<Func<MaterialDesign, int, Fin<MaterialDesign>>>((design, right) => {
                        int wide = int.Max(1, columns.Read(design).Map(static held => (int)held).IfNone(1));
                        return design.Edit(step.Set((uint)((wide - right % wide) % wide)));
                    }),
                };
            }
        }
    }

    extension(MaterialControl<material_draft> draft) {
        public Option<CellGrid<bool>> Cloth(MaterialDesign design)
            => draft.Read(design).Map(held => {
                int wide = int.Max(1, (int)held.columns);
                Seq<int> squares = draft.Rows(static (ref drawn) => ref drawn.squares).In<material_draft_square>(design).Map(static square => (int)square.Row.letter).Strict();
                Seq<bool> raised = draft.Rows(static (ref drawn) => ref drawn.letters).In<material_draft_letter>(design).Map(static letter => letter.Row.raised > 0u).Strict();
                ImmutableArray<int> ends = Lines(draft.Rows(static (ref drawn) => ref drawn.threading), wide);
                ImmutableArray<int> picks = Lines(draft.Rows(static (ref drawn) => ref drawn.treadling), int.Max(1, squares.Count / wide));
                return new CellGrid<bool>(ends.Length, [
                    .. picks.SelectMany(pick => ends.Select(shaft => pick >= 0 && shaft >= 0 && shaft < wide && squares.At(pick * wide + shaft).Exists(letter => letter > 0 && raised.At(letter - 1).Exists(identity)))),
                ]);

                ImmutableArray<int> Lines(MaterialRows list, int count)
                    => list.Numbers.Read(design).Filter(static lines => !lines.IsEmpty).Map(static lines => lines.ToImmutableArray()).IfNone(() => [.. Enumerable.Range(0, count)]);
            });
    }
}

internal static class MaterialValue {
    internal static MaterialValue<double> Number { get; } = new(static value => [value], static lanes => lanes.Head);

    internal static MaterialValue<Seq<double>> Lanes(MaterialParameter.Valued parameter) => new(identity, static lanes => Some(lanes)) { Counts = Named(parameter) };

    internal static MaterialValue<Unicolour> Color(MaterialParameter.Color color)
        => new(value => toSeq(color.To(value)), static lanes => lanes.Count >= 3 ? Some(MaterialParameter.Color.From(toArray(lanes))) : None);

    internal static MaterialValue<MaterialCase> Case(MaterialParameter.Choice choice) => new(static held => [held.Value], lanes => choice.Cases.Find(held => Seq((double)held.Value) == lanes));

    internal static Option<MaterialValue<T>> Of<T>(MaterialPlace place) where T : unmanaged
        => from valued in place.Parameter is MaterialParameter.Valued held ? Some(held) : None
           let count = place.Lane.IsSome ? 1 : int.Min(valued.Lanes, Unsafe.SizeOf<T>() / valued.Scalar.Size)
           select new MaterialValue<T>(value => toSeq(valued.Read(MaterialPath.Bytes(value), count)), lanes => {
               T value = default;
               _ = valued.Write(lanes.Take(count).AsSpan(), MemoryMarshal.AsBytes(new Span<T>(ref value)));
               return value;
           }) { Counts = Named(valued) };

    private static bool Named(MaterialParameter.Valued parameter) => parameter is MaterialParameter.Entry or MaterialParameter.Surface or MaterialParameter.Field or MaterialParameter.Word;
}

internal static class FieldDriver {
    internal static Key Of(string field, FieldLane lane, FieldReach reach) => new Key.Path([new Key.Named(field), new Key.Ordinal((uint)lane), new Key.Ordinal((uint)reach)]);

    internal static Option<(string Field, Option<FieldLane> Lane, FieldReach Reach)> Read(Key driver)
        => driver switch {
            Key.Path { Segments: [Key.Named { Name: var field }, Key.Ordinal { Index: var lane }, Key.Ordinal { Index: var reach }] } => Some((field, Some((FieldLane)lane), (FieldReach)reach)),
            Key.Named { Name: var field } => Some((field, Option<FieldLane>.None, FieldReach.Texel)),
            Key.Ordinal or Key.Position or Key.Slot or Key.Path => None,
        };
}

internal static class MaterialPath {
    internal static bool Within(string place, string outer)
        => outer.Length is 0 || (place.StartsWith(outer, StringComparison.Ordinal) && (place.Length == outer.Length || place[outer.Length] is '.' or '['));

    internal static string Joined(string outer, string inner) => outer.Length is 0 ? inner : inner is "" or ['[', ..] ? outer + inner : $"{outer}.{inner}";

    internal static string Beside(string path, string member) => string.Concat(path.AsSpan(0, path.LastIndexOf('.') + 1), member);

    internal static string Inside(string place, string outer) => place[outer.Length..].TrimStart('.');

    internal static string Moved(string place, string from, string to) => Within(place, from) ? string.Concat(to, place.AsSpan(from.Length)) : place;

    internal static Key KeyOf(string step, string path) => new Key.Path([new Key.Named(step), new Key.Named(path)]);

    internal static string PathOf(Key key) => key is Key.Path { Segments: [_, Key.Named { Name: var path }] } ? path : "";

    // --- [ENTRIES]

    internal static string Called(Option<string> name, int index) => name.IfNone(() => string.Create(CultureInfo.InvariantCulture, $"[{index}]"));

    internal static Option<int> Numbered(string name) => name switch {
        "" => Some(0),
        ['[', .. var index, ']'] => parseInt(index).Map(static at => at + 1),
        _ => None,
    };

    // --- [MEMBERS]

    internal static bool Names<TRecord>(MaterialRecord record) where TRecord : unmanaged => string.Equals(record.Name, typeof(TRecord).Name, StringComparison.Ordinal);

    internal static byte[] Bytes<T>(T value) where T : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in value)).ToArray();

    internal static Fin<MaterialPlace> Of<TStage, TControl>(MaterialListing listing, MaterialMember<TStage, TControl> member) where TStage : unmanaged where TControl : unmanaged {
        TStage stage = default;
        int offset = (int)Unsafe.ByteOffset(ref Unsafe.As<TStage, byte>(ref stage), ref Unsafe.As<TControl, byte>(ref member(ref stage)));
        return listing.Record(typeof(TStage).Name).Bind(record => listing.Place(record, offset, Unsafe.SizeOf<TControl>()))
            .ToFin(Fault.Of(MaterialReason.Unknown, new MaterialRefusal(typeof(TStage).Name)));
    }
}
