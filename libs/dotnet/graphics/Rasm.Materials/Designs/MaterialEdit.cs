using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Storage.Digests;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LISTS]

[Description("List of a design that stages are laid in, one after another")]
public sealed record StageList {
    [Description("Stages that form the surface")]
    public static StageList Formed { get; } = new("formed");

    [Description("Stages that change the formed surface as use and weather do")]
    public static StageList Weathered { get; } = new("weathered");

    public string Place { get; }

    private StageList(string place) => Place = place;

    [Description("Stages that make the surface a stage starts from, in place of the one before it")]
    public static StageList On(string stage) => new($"{stage}.on");

    [Description("Stages that make the surface a join adds")]
    public static StageList With(string stage) => new($"{stage}.with");
}

// --- [CHANGES]

internal closed record Change(string Place) {
    internal sealed record Text(string Place, string Json) : Change(Place);

    internal sealed record Lanes(string Place, Seq<double> Numbers) : Change(Place);

    internal sealed record Node(string Place, string Stage, Option<string> Name, ImmutableArray<byte> Record) : Change(Place);

    internal sealed record Laid(string Place, MaterialDesign Part) : Change(Place);

    internal sealed record Named(string Place, material_edit_kind Kind, string Name) : Change(Place);

    internal sealed record Bare(string Place, material_edit_kind Kind) : Change(Place);

    internal unsafe material_edit Parameters(PinnedMemory pins) {
        return this switch {
            Text { Json: var json } => Stated(material_edit_kind.text, pins.Text(json), Encoding.UTF8.GetByteCount(json)),
            Lanes { Numbers: var numbers } => Stated(material_edit_kind.lanes, pins.Of<double>(numbers.ToArray()), numbers.Count),
            Node node => Stated(material_edit_kind.node, pins.Of<material_node>(new[] { Record(node) }), 1),
            Laid { Part: var part } => Stated(material_edit_kind.design, (void*)part.Bound.Map(static held => (nint)held.Native).IfFail(0), 1),
            Named { Kind: var kind, Name: var name } => Stated(kind, pins.Text(name), 1),
            Bare { Kind: var kind } => Stated(kind, null, 0),
        };

        material_edit Stated(material_edit_kind kind, void* value, int count) => new() { place = pins.Text(Place), value = value, count = (nuint)count, kind = kind };

        material_node Record(Node node) {
            material_entry[] entries = [.. node.Name.Map(name => new material_entry { place = pins.Text(""), name = pins.Text(name) }).ToSeq()];
            return new() {
                stage = pins.Text(node.Stage), record = pins.Of(node.Record.AsMemory()), size = (nuint)node.Record.Length,
                entries = pins.Of<material_entry>(entries), entry_count = (nuint)entries.Length,
            };
        }
    }
}

[Description("Changes in the order they apply, or everything that keeps them from it, and the pictures they name")]
internal sealed record Changes(Fin<Seq<Change>> Rows) {
    internal HashMap<string, PixelFrame> Pictures { get; init; }

    internal Changes In(string place) => this with { Rows = Rows.Map(held => held.Map(change => change with { Place = place + change.Place }).Strict()) };

    [Description("Removals last and from the end, so that none moves the place of another")]
    internal Changes Settled() => this with {
        Rows = Rows.Map(static held => held.Partition(static change => change is Change.Bare { Kind: material_edit_kind.restore }) switch {
            var (removed, kept) => (kept + removed.Rev()).Strict(),
        }),
    };

    public static Changes operator +(Changes first, Changes then)
        => new((first.Rows, then.Rows).Apply(static (earlier, later) => (earlier + later).Strict()).As()) { Pictures = first.Pictures + then.Pictures };
}

[Description("What a stage starts from: a preset by its name, which the design keeps, or a record of its own")]
internal closed record StageStart(string Stage) {
    internal sealed record Listed(string Stage, Option<string> Preset) : StageStart(Stage);

    internal sealed record Given(string Stage, ImmutableArray<byte> Record) : StageStart(Stage);

    internal static StageStart Of<TRecord>(MaterialPreset<TRecord> preset) where TRecord : unmanaged => new Listed(typeof(TRecord).Name, preset.Name);

    internal static StageStart Of<TRecord>(TRecord record) where TRecord : unmanaged
        => new Given(typeof(TRecord).Name, [.. MemoryMarshal.AsBytes(new ReadOnlySpan<TRecord>(in record))]);

    internal static StageStart Of(MaterialRecord record, Option<MaterialPreset> preset)
        => new Listed(record.Name, (preset || record.Presets.Head).Map(static held => held.Name));

    [Description("As an entry of a list, whose record the list states")]
    internal MaterialEdit Entered(string place, Option<string> name)
        => this switch {
            Listed { Preset: var preset } => MaterialEdit.Stated(place, ("base", MaterialEdit.Text(preset)), ("name", MaterialEdit.Text(name))),
            Given { Record: var record } => MaterialEdit.Of(new Change.Node(place, Stage, name, record)),
        };

    internal MaterialEdit At(string place, Option<string> name, Option<string> on, Option<string> with)
        => this switch {
            Listed { Preset: var preset } => MaterialEdit.Stated(place, ("stage", MaterialEdit.Text(Stage)), ("base", MaterialEdit.Text(preset)), ("name", MaterialEdit.Text(name)),
                ("on", MaterialEdit.Text(on)), ("with", MaterialEdit.Text(with))),
            Given { Record: var record } => MaterialEdit.Of(new Change.Node(place, Stage, name, record))
                + (on || with).Map(_ => MaterialEdit.Stated(name.IfNone(place), ("on", MaterialEdit.Text(on)), ("with", MaterialEdit.Text(with)))).IfNone(MaterialEdit.Empty),
        };
}

// --- [EDITS]

[Description("""
    Change to a design, a value of its own. Several join with + and apply in order as one, or not at all.
    A place is written as formed[1].kiln.heat, or from the name of a stage or field, as wall.kiln.heat. [] writes past the end of a list
    """)]
public sealed class MaterialEdit {
    public static MaterialEdit Empty { get; } = Of();

    [Description("Lowered against the listing of the design it changes, which names the members of every record")]
    internal Func<MaterialListing, Changes> Lowered { get; }

    private MaterialEdit(Func<MaterialListing, Changes> lowered) => Lowered = lowered;

    public static MaterialEdit operator +(MaterialEdit first, MaterialEdit then) => new(listing => first.Lowered(listing) + then.Lowered(listing));

    // --- [STAGES]

    [Description("Adds a stage at the end of a list. It takes the surface before it unless on names another")]
    public static MaterialEdit Add<TRecord>(string name, MaterialPreset<TRecord> preset, StageList? list = null, Option<string> on = default, Option<string> with = default) where TRecord : unmanaged
        => Added(name, StageStart.Of(preset), list, on, with);

    public static MaterialEdit Add<TRecord>(string name, TRecord record, StageList? list = null, Option<string> on = default, Option<string> with = default) where TRecord : unmanaged
        => Added(name, StageStart.Of(record), list, on, with);

    public static MaterialEdit Add(string name, MaterialRecord record, Option<MaterialPreset> preset = default, StageList? list = null, Option<string> on = default, Option<string> with = default)
        => Added(name, StageStart.Of(record, preset), list, on, with);

    [Description("Adds every stage and field of a surface composed in code")]
    public static MaterialEdit Add(MaterialSurface surface, StageList? list = null) => new(listing => surface.Laid(listing, list ?? StageList.Formed).Lowered(listing));

    private static MaterialEdit Added(string name, StageStart start, StageList? list, Option<string> on, Option<string> with)
        => start.At($"{(list ?? StageList.Formed).Place}[]", name, on, with);

    [Description("Adds or replaces a field that any control can follow by its name")]
    public static MaterialEdit Field<TRecord>(string name, MaterialPreset<TRecord> preset) where TRecord : unmanaged => StageStart.Of(preset).At($"fields.{name}", None, None, None);

    public static MaterialEdit Field<TRecord>(string name, TRecord record) where TRecord : unmanaged => StageStart.Of(record).At($"fields.{name}", None, None, None);

    public static MaterialEdit Field(string name, MaterialRecord record, Option<MaterialPreset> preset = default) => StageStart.Of(record, preset).At($"fields.{name}", None, None, None);

    [Description("Lays the stages of another design here, with the fields and chains they use")]
    public static MaterialEdit Lay(MaterialDesign part, StageList? list = null) => Of(new Change.Laid((list ?? StageList.Formed).Place, part));

    [Description("Lays a listed chain, or one of the design, a number of times. Fields of the design can take the place of its own, and one can count the passes")]
    public static MaterialEdit Chain(string chain, Option<string> name = default, StageList? list = null, Option<string> on = default,
        HashMap<string, string> fields = default, uint times = 1u, Option<string> counted = default)
        => Stated($"{(list ?? StageList.Formed).Place}[]", ("chain", Text(chain)), ("name", Text(name)), ("on", Text(on)),
            ("fields", Some(fields).Filter(static held => !held.IsEmpty)
                .Map<JsonNode>(static held => new JsonObject(held.AsIterable().Map(static row => new KeyValuePair<string, JsonNode?>(row.Key, row.Value))))),
            ("repeat", new JsonObject([new("times", times), .. counted.Map(static field => new KeyValuePair<string, JsonNode?>("field", field)).ToSeq()])));

    // --- [PLACES]

    [Description("Gives a stage, field, chain, entry or named state another name, everywhere it is used")]
    public static MaterialEdit Rename(string place, string name)
        => place.StartsWith("variants.", StringComparison.Ordinal) ? Copy(place, $"variants.{name}") + Remove(place) : Said($"{place}.name", name);

    [Description("Starts a stage, field, part or entry from a preset")]
    public static MaterialEdit Preset(string place, string preset) => Said($"{place}.base", preset);

    [Description("Moves a stage, field or entry in front of the one at the place")]
    public static MaterialEdit Move(string from, string to) => Of(new Change.Named(to, material_edit_kind.move, from));

    [Description("Copies a stage, field or entry in front of the one at the place, without its name")]
    public static MaterialEdit Copy(string from, string to) => Of(new Change.Named(to, material_edit_kind.copy, from));

    [Description("Removes a stage, field, chain or entry. A control, part or list goes back to its preset")]
    public static MaterialEdit Remove(string place) => Of(new Change.Bare(place, material_edit_kind.restore));

    // --- [VALUES]

    [Description("Sets the numbers of a control in the unit of its record. A field it followed is kept for later")]
    public static MaterialEdit Set(string place, params Seq<double> lanes) => Of(new Change.Lanes(place, lanes.Strict()));

    [Description("Sets what a control names: a case, an entry of a list, a surface, a field or a word")]
    public static MaterialEdit Choose(string place, string name) => Said(place, name);

    [Description("Shows a picture from a file, by a path that may be relative to the design")]
    public static MaterialEdit Picture(string place, string path) => Said(place, path);

    [Description("Shows a picture held in memory. Saving the design writes it beside")]
    public static MaterialEdit Picture(string place, PixelFrame picture) {
        UInt128 content = new XxHash128().Integer(picture.Extent.Width).Integer(picture.Extent.Height)
            .Text(string.Create(CultureInfo.InvariantCulture, $"{picture.Content}")).Bytes(MemoryMarshal.AsBytes(picture.Block)).GetCurrentHashAsUInt128();
        string name = string.Create(CultureInfo.InvariantCulture, $"{content:x32}.exr");
        return Of(new Changes(Seq<Change>(new Change.Text(place, JsonValue.Create(name).ToJsonString()))) { Pictures = HashMap((name, picture)) });
    }

    [Description("Lets the tool of a lay follow a drawing at the size it states: along its strokes, each as wide as it is drawn, or clearing what its fills cover")]
    public static MaterialEdit Follow(string lay, VectorDrawing drawing, UnitsNet.Length tolerance, bool fills = false) {
        string path = $"{lay}.{nameof(material_lay.path)}";
        return drawing.Waypoints(tolerance, fills).Match(
            Succ: places => Json($"{path}.{nameof(field_stroke.waypoints)}", () => new JsonArray([.. places.Map(static JsonNode (place) => new JsonObject {
                [nameof(field_waypoint.position)] = new JsonArray(place.position.X, place.position.Y, place.position.Z), [nameof(field_waypoint.width)] = place.width,
                [nameof(field_waypoint.facing)] = new JsonArray(place.facing.X, place.facing.Y, place.facing.Z), [nameof(field_waypoint.pressure)] = place.pressure,
                [nameof(field_waypoint.from)] = place.from, [nameof(field_waypoint.smoothness)] = place.smoothness,
            })])) + Set($"{path}.{nameof(field_stroke.width)}", 1d) + Set($"{path}.{nameof(field_stroke.period)}", 0d, 0d) + Set($"{lay}.{nameof(material_lay.enclosed)}", fills ? 1d : 0d),
            Fail: Failed);
    }

    [Description("Weaves a cloth as the text of a Weaving Information File states it, and keeps the yarns it has")]
    public static MaterialEdit Weave(string place, string file) => Of(new Change.Text(place, file));

    // --- [STATES]

    [Description("Makes these edits part of a named state of the design, as after 30 years, and leaves the design as it is")]
    public MaterialEdit In(string state) => new(listing => Lowered(listing).In($"variants.{state}."));

    [Description("Refuses or admits later edits of a named state. Admitting them makes the state where there is none")]
    public static MaterialEdit Approve(string state, bool approved = true) => Stated($"variants.{state}", ("approved", JsonValue.Create(approved)));

    [Description("Makes the design what a named state is")]
    public static MaterialEdit Apply(string state) => Of(new Change.Named("", material_edit_kind.variant, state));

    [Description("Lets a field carry the surface from the design, where it gives 0, to a named state, where it gives 1")]
    public static MaterialEdit Carry(string field, string state) => Of(new Change.Named($"fields.{field}", material_edit_kind.variant, state));

    // --- [PRESETS]

    [Description("Takes what the presets give today at a stage or field, or everywhere, and keeps what the author set")]
    public static MaterialEdit Update(string place = "") => Of(new Change.Bare(place, material_edit_kind.update));

    [Description("Keeps the material as it is, by making every value the presets have moved the author's own")]
    public static MaterialEdit Keep(string place = "") => Of(new Change.Bare(place, material_edit_kind.keep));

    // --- [LOWERING]

    internal static MaterialEdit Of(params Seq<Change> changes) => Of(new Changes(changes.Strict()));

    [Description("Hands over pictures held in memory, by the paths the design names them with")]
    internal static MaterialEdit Holding(HashMap<string, PixelFrame> pictures) => Of(new Changes(Seq<Change>()) { Pictures = pictures });

    internal static MaterialEdit Failed(Error error) => Of(new Changes(error));

    private static MaterialEdit Of(Changes changes) => new(_ => changes);

    internal MaterialEdit Settled() => new(listing => Lowered(listing).Settled());

    internal static MaterialEdit Stated(string place, params Seq<(string Key, Option<JsonNode> Value)> members) => Json(place, () => Members(members));

    internal static JsonObject Members(params Seq<(string Key, Option<JsonNode> Value)> members)
        => new(members.Choose(static member => member.Value.Map(value => new KeyValuePair<string, JsonNode?>(member.Key, value))));

    internal static MaterialEdit Json(string place, Func<JsonNode> value)
        => Of(new Changes(Try.lift(() => value().ToJsonString()).Run().MapFail(error => Fault.Of(MaterialReason.Malformed, new MaterialRefusal(place), inner: error))
            .Map(json => Seq<Change>(new Change.Text(place, json)))));

    internal static Option<JsonNode> Text(Option<string> text) => text.Map<JsonNode>(static held => JsonValue.Create(held));

    private static MaterialEdit Said(string place, string text) => Json(place, () => JsonValue.Create(text));
}
