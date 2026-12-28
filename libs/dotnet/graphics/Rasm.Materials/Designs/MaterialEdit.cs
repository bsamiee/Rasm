using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Shading;
using Rasm.Storage.Digests;
using Rasm.Traversals;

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

    internal sealed record Pattern(string Place, Field Root, HashMap<Field, string> Names, HashMap<Picture, string> Files) : Change(Place) {
        internal static Pattern Joined(string name, Func<Func<string, Field>, Field> joined, HashMap<Picture, string> files) {
            Dictionary<Field, string> names = [];
            Field field = joined(Named);
            Field root = names.ContainsKey(field.Source) ? Field.Of(new field_value()).Following(static (ref field_value value) => ref value.value, field)
                : ReferenceEquals(field, field.Source) ? field : field.Shown;
            return new Pattern($"fields.{name}", root.Source, toHashMap(names.Select(static pair => (pair.Key, pair.Value))), files);

            Field Named(string key) {
                Field source = Field.Of(new field_time());
                names.Add(source, key);
                return source;
            }
        }

        internal MaterialEdit Placed(MaterialDesign design, Func<string, bool> taken) {
            string prefix = Place[..(Place.LastIndexOf('.') + 1)];
            string name = Place[prefix.Length..];
            Seq<Field> steps = Field.Ordered(Root).Filter(step => !Names.ContainsKey(step));
            HashMap<Field, string> keys = steps.Fold(Names.Add(Root, name), Added);
            return steps.Fold(MaterialEdit.Empty, (edit, step) => edit + Written(step, prefix + keys[step]));

            HashMap<Field, string> Added(HashMap<Field, string> held, Field step) {
                string title = design.Listing.Record(step.Record.Name).Map(static record => record.Title).IfNone(step.Record.Name);
                return held.ContainsKey(step) ? held : held.Add(step, MaterialDesign.Unused($"{name} {title}", key => taken(key)
                    || held.Exists(value => string.Equals(value, key, StringComparison.Ordinal)) || design.Stated(prefix + key).IsSome));
            }

            MaterialEdit Written(Field step, string place)
                => step.Parts.Fold(MaterialEdit.Of(this with { Place = place, Root = step }), (edit, part) => edit + (part is FieldPart.Listing ? MaterialEdit.Empty
                    : design.Listing.Record(step.Record.Name).Bind(record => design.Listing.Place(record, part.Offset, part is FieldPart.Following follow ? follow.Lanes * sizeof(float) : sizeof(uint)))
                        .Map(member => Connected(part, member, $"{place}.{member.Path}")).IfNone(() => Unsupported(place))));

            MaterialEdit Connected(FieldPart part, MaterialPlace member, string place)
                => part switch {
                    FieldPart.Reading read => MaterialEdit.Set(place, keys[read.Field.Source]),
                    FieldPart.Showing shown => shown.Picture.Map(picture => Files.Find(picture).Match(Some: path => MaterialEdit.Set(place, path),
                        None: () => picture is Picture.Image { Source: PixelSource.Frame frame } ? MaterialEdit.Set(place, frame.Data) : Unsupported(place))).IfNone(() => Unsupported(place)),
                    FieldPart.Following follow when member.Parameter is MaterialParameter.Valued valued => MaterialEdit.Stated(place, MaterialValue.Lanes(valued).Followed(
                        Some((keys[follow.Field.Source], Some(follow.Field.Lane), follow.Once ? FieldReach.Surface : FieldReach.Texel)), Curve(follow))),
                    _ => Unsupported(place),
                };

            static MaterialEdit Unsupported(string place) => MaterialEdit.Failed(Fault.Of(MaterialReason.Unsupported, new MaterialRefusal(place)));

            static Response<Seq<double>> Curve(FieldPart.Following follow)
                => follow.Field.Response.Map(curve => new Response<Seq<double>>(curve.Knots.Map(knot => new Knot<Seq<double>>(knot.At,
                    Seq<double>(knot.Value.X, knot.Value.Y, knot.Value.Z, knot.Value.W).Take(follow.Lanes)))) { Blend = curve.Blend, Measure = curve.Measure }).IfNone(new Response<Seq<double>>());
        }
    }

    internal sealed record Laid(string Place, MaterialDesign Part) : Change(Place);

    internal sealed record Named(string Place, material_edit_kind Kind, string Name) : Change(Place);

    internal sealed record Bare(string Place, material_edit_kind Kind) : Change(Place);

    internal unsafe material_edit Parameters(PinnedMemory pins) {
        return this switch {
            Text { Json: var json } => Stated(material_edit_kind.text, pins.Text(json), Encoding.UTF8.GetByteCount(json)),
            Lanes { Numbers: var numbers } => Stated(material_edit_kind.lanes, pins.Of<double>(numbers.ToArray()), numbers.Count),
            Node node => Record(node.Stage, node.Name, node.Record.AsMemory()),
            Pattern pattern => Record(pattern.Root.Record.Name, None, pattern.Root.Written(static _ => 0u, static _ => 0, rows => (nint)pins.Of(rows))),
            Laid { Part: var part } => Stated(material_edit_kind.design, (void*)part.Bound.Map(static held => (nint)held.Native).IfFail(0), 1),
            Named { Kind: var kind, Name: var name } => Stated(kind, pins.Text(name), 1),
            Bare { Kind: var kind } => Stated(kind, value: null, count: 0),
        };

        material_edit Stated(material_edit_kind kind, void* value, int count) => new() { place = pins.Text(Place), value = value, count = (nuint)count, kind = kind };

        material_edit Record(string stage, Option<string> named, ReadOnlyMemory<byte> record) {
            material_entry[] entries = [.. named.Map(name => new material_entry { place = pins.Text(""), name = pins.Text(name) }).ToSeq()];
            material_node node = new() {
                stage = pins.Text(stage), record = pins.Of(record), size = (nuint)record.Length,
                entries = pins.Of<material_entry>(entries), entry_count = (nuint)entries.Length,
            };
            return Stated(material_edit_kind.node, pins.Of<material_node>(new[] { node }), 1);
        }
    }
}

[Description("What a stage starts from: a preset by its name, which the design keeps, or a record of its own")]
internal closed record StageStart(string Stage) {
    internal sealed record Listed(string Stage, Option<string> Preset) : StageStart(Stage);

    internal sealed record Given(string Stage, ImmutableArray<byte> Record) : StageStart(Stage);

    internal static StageStart Of(MaterialPreset preset) => new Listed(preset.Record, preset.Name);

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

    [Description("Changes in the order they apply, or everything that keeps them from it")]
    internal Fin<Seq<Change>> Changes { get; }

    [Description("Held in memory, by the paths the changes name them with")]
    internal HashMap<string, PixelFrame> Pictures { get; private init; }

    private MaterialEdit(Fin<Seq<Change>> changes) => Changes = changes;

    public static MaterialEdit operator +(MaterialEdit first, MaterialEdit then)
        => new((first.Changes, then.Changes).Apply(static (earlier, later) => (earlier + later).Strict()).As()) { Pictures = first.Pictures + then.Pictures };

    // --- [STAGES]

    [Description("Adds a stage at the end of a list. It takes the surface before it unless on names another")]
    public static MaterialEdit Add(string name, MaterialPreset preset, StageList? list = null, Option<string> on = default, Option<string> with = default)
        => Added(name, StageStart.Of(preset), list, on, with);

    public static MaterialEdit Add<TRecord>(string name, TRecord record, StageList? list = null, Option<string> on = default, Option<string> with = default) where TRecord : unmanaged
        => Added(name, StageStart.Of(record), list, on, with);

    internal static MaterialEdit Add(Option<string> name, MaterialRecord record, Option<MaterialPreset> preset = default, StageList? list = null, Option<string> on = default, Option<string> with = default)
        => Added(name, StageStart.Of(record, preset), list, on, with);

    [Description("""
        Adds a finished print as the thin sheet it is, at its own size and free of what it lay on: all of it, or the part its window shows. Folds, tears, stains, fading and mounting
        added after it act on paper and ink, and wear goes through the ink to the bare sheet
        """)]
    public static IO<MaterialEdit> Add(string name, PrintedSheet print, IRenderer renderer, StageList? list = null, Option<string> on = default, Option<string> with = default) {
        PrintProof proof = print.Print;
        return from view in IO.lift(print.Window.Match(Some: Fin.Succ, None: () => print.Whole))
               let free = print with { Window = view, Ground = None, Print = proof with { Sheet = proof.Sheet with { Paper = proof.Sheet.Paper with { Contact = 0f } } } }
               let surface = free.Surface
               from planes in Seq<(string Control, Option<Picture> Shown)>(
                   (nameof(material_printed_sheet.color), surface.Reflectance), (nameof(material_printed_sheet.paper), free.Blank().Surface.Reflectance),
                   (nameof(material_printed_sheet.passed), surface.Transmission), (nameof(material_printed_sheet.mirrored), surface.Specular),
                   (nameof(material_printed_sheet.emission), surface.Emission), (nameof(material_printed_sheet.height), surface.Relief))
                   .Choose(static plane => plane.Shown.Map(shown => (plane.Control, Shown: shown)))
                   .MapM(plane => renderer.Rendered(plane.Shown, view.Extent).Map(frame => (plane.Control, frame)))
               select Printed(name, proof, view, planes, list, on, with);
    }

    [Description("Prints a picture on the processor with a named press, at the stated picture and paper sizes in meters")]
    public static IO<MaterialEdit> Add(string name, PixelFrame picture, Preset<PrintProof> press, Vector2 size, Vector2 paper, SheetView view,
        Vector2 place = default, uint impression = 0, StageList? list = null, Option<string> on = default, Option<string> with = default)
        => from library in MaterialLibrary.Default
           from edit in MaterialLibrary.Apart(_ => picture.Read(AlphaConvention.Associated, static pixels => pixels.ToArray(), ColorEncoding.LinearSrgb)
               .Bind(pixels => Pressed(library, picture.Extent, pixels, press.Key, size, paper, place, view, impression))
               .Map(planes => Printed(name, press.Value, view, planes, list, on, with)))
           select edit;

    private static unsafe Fin<Seq<(string Control, PixelFrame Frame)>> Pressed(MaterialLibrary library, PixelExtent extent, Vector4[] pixels, string press, Vector2 size,
        Vector2 paper, Vector2 place, SheetView view, uint impression) {
        using PinnedMemory pins = new();
        return library.Called<Seq<(string Control, PixelFrame Frame)>>((_, error) => {
            List<(string Control, Vector4[] Values)> planes = [];
            float* Plane(string control) {
                Vector4[] data = GC.AllocateUninitializedArray<Vector4>(view.Extent.Width * view.Extent.Height);
                planes.Add((control, data));
                return (float*)pins.Of<Vector4>(data);
            }
            material_print_job job = new() {
                press = pins.Text(press), size = size, paper = paper, place = place, center = view.Center, texel = view.TexelSize, impression = impression,
                columns = (uint)extent.Width, rows = (uint)extent.Height, width = (uint)view.Extent.Width, height = (uint)view.Extent.Height, picture = (float*)pins.Of<Vector4>(pixels),
                reflectance = Plane(nameof(material_printed_sheet.color)), stock = Plane(nameof(material_printed_sheet.paper)), relief = Plane(nameof(material_printed_sheet.height)),
                specular = Plane(nameof(material_printed_sheet.mirrored)), transmission = Plane(nameof(material_printed_sheet.passed)), emission = Plane(nameof(material_printed_sheet.emission)),
            };
            var status = NativeMethods.material_print_sheet(&job, error);
            return (status, toSeq(planes).Map(plane => (plane.Control, new PixelFrame(default, view.Extent, view.Extent, new PixelContent.Values(),
                block => MemoryMarshal.Cast<Vector4, float>(plane.Values.AsSpan()).CopyTo(block)))));
        }, press);
    }

    private static MaterialEdit Printed(string name, PrintProof proof, SheetView view, Seq<(string Control, PixelFrame Frame)> planes, StageList? list, Option<string> on, Option<string> with) {
        PaperGrade grade = proof.Process.Stock.Grade;
        MaterialEdit stage = Add(name, MaterialPresets.material_printed_sheet_poster, list, on, with)
            + Set($"{name}.{nameof(material_printed_sheet.caliper)}", (grade.Weight / grade.Density).Meters.ToDouble())
            + Set($"{name}.{nameof(material_printed_sheet.ink)}", proof.Plates.Map(static plate => plate.Press.Film.Meters.ToDouble()).Max(0d));
        return planes.Fold(stage, (held, plane) => {
            string field = $"{name}_{plane.Control}";
            field_picture numbers = new() { sampling = field_sampling.linear, extent = new Vector3(view.Size, 0f) };
            field_picture read = plane.Control switch {
                nameof(material_printed_sheet.color) or nameof(material_printed_sheet.paper) => numbers with { lanes = 3u, weight = 4u },
                nameof(material_printed_sheet.height) => numbers with { sampling = field_sampling.smooth },
                _ => numbers,
            };
            return held + Field(field, read) + Set($"{field}.{nameof(field_picture.picture)}", plane.Frame) + Set($"{name}.{plane.Control}", field);
        });
    }
    private static MaterialEdit Added(Option<string> name, StageStart start, StageList? list, Option<string> on, Option<string> with)
        => start.At($"{(list ?? StageList.Formed).Place}[]", name, on, with);

    [Description("Adds or replaces a field that any control can follow by its name")]
    public static MaterialEdit Field(string name, MaterialPreset preset) => StageStart.Of(preset).At($"fields.{name}", None, None, None);

    [Description("Adds a field with all the fields it reads. Give files for pictures without pixels of their own. The design saves pixels it holds beside it")]
    public static MaterialEdit Field(string name, Field field, HashMap<Picture, string> files = default) => Field(name, _ => field, files);

    [Description("Joins fields by name with one another and with fields of pictures. The field a name stands for reads its first number unless a lane is chosen")]
    public static MaterialEdit Field(string name, Func<Func<string, Field>, Field> joined, HashMap<Picture, string> files = default) => Of(Change.Pattern.Joined(name, joined, files));

    public static MaterialEdit Field<TRecord>(string name, TRecord record) where TRecord : unmanaged => StageStart.Of(record).At($"fields.{name}", None, None, None);

    internal static MaterialEdit Field(string name, MaterialRecord record, Option<MaterialPreset> preset = default) => StageStart.Of(record, preset).At($"fields.{name}", None, None, None);

    [Description("Lays the stages of another design at the end of a list, or in front of the stage at a place, with the fields and chains they use")]
    public static MaterialEdit Lay(MaterialDesign part, StageList? list = null, Option<string> place = default) => Of(new Change.Laid(place.IfNone(() => (list ?? StageList.Formed).Place), part));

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
        => place.StartsWith("variants.", StringComparison.Ordinal) ? Copy(place, $"variants.{name}") + Remove(place) : Set($"{place}.name", name);

    [Description("Starts a stage, field, part or entry from a preset")]
    public static MaterialEdit Preset(string place, string preset) => Set($"{place}.base", preset);

    [Description("Moves a stage, field or entry in front of the one at the place")]
    public static MaterialEdit Move(string from, string to) => Of(new Change.Named(to, material_edit_kind.move, from));

    [Description("Copies a stage, field or entry in front of the one at the place, without its name")]
    public static MaterialEdit Copy(string from, string to) => Of(new Change.Named(to, material_edit_kind.copy, from));

    [Description("Removes a stage, field, chain or entry. A control, part or list goes back to its preset")]
    public static MaterialEdit Remove(string place) => Of(new Change.Bare(place, material_edit_kind.restore));

    // --- [VALUES]

    [Description("Sets the numbers of a control in the unit of its record. A field it followed is kept for later")]
    public static MaterialEdit Set(string place, params Seq<double> lanes) => Of(new Change.Lanes(place, lanes.Strict()));

    [Description("Sets what a control names: a case, an entry of a list, a surface, a field, a word, or the file of a picture, whose path may be relative to the design")]
    public static MaterialEdit Set(string place, string name) => Json(place, () => JsonValue.Create(name));

    [Description("Shows a picture held in memory. Saving the design writes it beside")]
    public static MaterialEdit Set(string place, PixelFrame picture) {
        UInt128 content = new XxHash128().Integer(picture.Extent.Width).Integer(picture.Extent.Height)
            .Text(string.Create(CultureInfo.InvariantCulture, $"{picture.Content}")).Bytes(MemoryMarshal.AsBytes(picture.Block)).GetCurrentHashAsUInt128();
        string name = string.Create(CultureInfo.InvariantCulture, $"{content:x32}.exr");
        return Set(place, name) + Holding(HashMap((name, picture)));
    }

    [Description("""
        Lays a path as a drawing has it, at the size it states: along its strokes, each as wide as it is drawn, or around what its fills cover, which is then cleared.
        A tool, a cut or a coat follows the path of its lay, as engraving.lay.path. The path keeps the source, for an editor to name the file and read it again
        """)]
    public static MaterialEdit Follow(string path, VectorDrawing drawing, UnitsNet.Length tolerance, bool fills = false, Option<string> source = default)
        => drawing.Waypoints(tolerance, fills).Match(
            Succ: places => Json($"{path}.{nameof(field_stroke.waypoints)}", () => new JsonArray([.. places.Map(static JsonNode (place) => new JsonObject {
                [nameof(field_waypoint.position)] = new JsonArray(place.position.X, place.position.Y, place.position.Z), [nameof(field_waypoint.width)] = place.width,
                [nameof(field_waypoint.facing)] = new JsonArray(place.facing.X, place.facing.Y, place.facing.Z), [nameof(field_waypoint.pressure)] = place.pressure,
                [nameof(field_waypoint.from)] = place.from, [nameof(field_waypoint.smoothness)] = place.smoothness,
            })])) + Set($"{path}.{nameof(field_stroke.width)}", 1d) + Set($"{path}.{nameof(field_stroke.period)}", 0d, 0d) + Set($"{path}.{nameof(field_stroke.enclosed)}", fills ? 1d : 0d)
                + Set($"{path}.source", MaterialLibrary.Text(source)),
            Fail: Failed);

    [Description("Weaves a cloth as the text of a Weaving Information File states it, and keeps the yarns it has")]
    public static MaterialEdit Weave(string place, string file) => Of(new Change.Text(place, file));

    // --- [STATES]

    [Description("Makes these edits part of a named state of the design, as after 30 years, and leaves the design as it is")]
    public MaterialEdit In(string state) => Arranged(held => held.Map(change => change with { Place = $"variants.{state}.{change.Place}" }));

    [Description("Protects a named state as of a moment after the Unix epoch. None lets it take edits and creates it where absent")]
    public static MaterialEdit Approve(string state, Option<DateTimeOffset> approved)
        => approved.Exists(static moment => moment <= DateTimeOffset.UnixEpoch)
            ? Failed(Fault.Of(MaterialReason.Unfit, new MaterialRefusal($"variants.{state}.approved")))
            : Stated($"variants.{state}", ("approved", JsonValue.Create(approved.Map(static moment => (moment - DateTimeOffset.UnixEpoch).TotalSeconds).IfNone(0d))));

    [Description("Makes the design what a named state is")]
    public static MaterialEdit Apply(string state) => Of(new Change.Named("", material_edit_kind.variant, state));

    [Description("Lets a field carry the surface from the design, where it gives 0, to a named state, where it gives 1")]
    public static MaterialEdit Carry(string field, string state) => Of(new Change.Named($"fields.{field}", material_edit_kind.variant, state));

    // --- [PRESETS]

    [Description("Takes what the presets give today at a stage or field, or everywhere, and keeps what the author set")]
    public static MaterialEdit Update(string place = "") => Of(new Change.Bare(place, material_edit_kind.update));

    [Description("Keeps the material as it is, by making every value the presets have moved the author's own")]
    public static MaterialEdit Keep(string place = "") => Of(new Change.Bare(place, material_edit_kind.keep));

    // --- [CHANGES]

    internal static MaterialEdit Of(params Seq<Change> changes) => new(changes.Strict());

    internal static MaterialEdit Holding(HashMap<string, PixelFrame> pictures) => new(Seq<Change>()) { Pictures = pictures };

    internal static MaterialEdit Failed(Error error) => new(error);

    internal MaterialEdit Placed(MaterialDesign design)
        => Changes.Match(Succ: rows => rows.Exists(static row => row is Change.Pattern)
            ? rows.Fold(Holding(Pictures), (edit, row) => edit + (row is Change.Pattern pattern
                ? pattern.Placed(design, key => design.Step(key).IsSome || rows.Exists(change => Takes(change, key)) || edit.Changes.IfFail([]).Exists(change => Takes(change, key)))
                : Of(row))) : this, Fail: Failed);

    private static bool Takes(Change change, string key) => change.Place.EndsWith($".{key}", StringComparison.Ordinal);

    [Description("An edit at a place that may not be there")]
    internal static MaterialEdit At(Fin<string> place, Func<string, MaterialEdit> edit) => place.Match(Succ: edit, Fail: Failed);

    [Description("Removals last and from the end, so that none moves the place of another")]
    internal MaterialEdit Settled()
        => Arranged(static held => held.Partition(static change => change is Change.Bare { Kind: material_edit_kind.restore }) switch { var (removed, kept) => kept + removed.Rev() });

    private MaterialEdit Arranged(Func<Seq<Change>, Seq<Change>> order) => new(Changes.Map(held => order(held).Strict())) { Pictures = Pictures };

    internal static MaterialEdit Stated(string place, params Seq<(string Key, Option<JsonNode> Value)> members)
        => Json(place, () => new JsonObject(members.Choose(static member => member.Value.Map(value => new KeyValuePair<string, JsonNode?>(member.Key, value)))));

    internal static MaterialEdit Json(string place, Func<JsonNode> value)
        => new(Try.lift(() => value().ToJsonString()).Run().MapFail(error => Fault.Of(MaterialReason.Malformed, new MaterialRefusal(place), inner: error))
            .Map(json => Seq<Change>(new Change.Text(place, json))));

    internal static Option<JsonNode> Text(Option<string> text) => text.Map<JsonNode>(static held => JsonValue.Create(held));
}
