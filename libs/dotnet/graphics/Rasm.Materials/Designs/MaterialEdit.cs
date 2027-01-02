using System.Collections.Generic;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Traversals;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StageList {
    public static StageList Formed { get; } = new("formed");
    public static StageList Weathered { get; } = new("weathered");

    public string Place { get; }

    private StageList(string place) => Place = place;

    public static StageList On(string stage) => new($"{stage}.{MaterialLinks.Lies}");

    public static StageList With(string stage) => new($"{stage}.{MaterialLinks.Joins}");

    internal static string Append(StageList? list) => $"{(list ?? Formed).Place}[]";
}

internal closed record Change(string Place) {
    internal sealed record Text(string Place, string Json) : Change(Place);
    internal sealed record Lanes(string Place, Seq<double> Numbers) : Change(Place);
    internal sealed record Node(string Place, Type Stage, Option<string> Name, ImmutableArray<byte> Record) : Change(Place);

    internal sealed record Pattern(string Place, Field Root, HashMap<Field, string> Names, HashMap<Picture, string> Files) : Change(Place) {
        internal static Pattern Joined(string name, Func<Func<string, Field>, Field> joined, HashMap<Picture, string> files) {
            Dictionary<Field, string> names = [];
            Field field = joined(Named);
            Field root = names.ContainsKey(field.Source) ? Field.Of(new field_value()).Following(static (ref value) => ref value.value, field)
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
            Seq<Field> steps = Field.Ordered(Root).Filter(step => !Names.ContainsKey(step)).Strict();
            HashMap<Field, string> keys = steps.Fold(Names.Add(Root, name), Added);
            return steps.Fold(MaterialEdit.Empty, (edit, step) => edit + Written(step, prefix + keys[step]));

            HashMap<Field, string> Added(HashMap<Field, string> held, Field step) {
                string title = design.Listing.Record(step.Record.Name).Map(static record => record.Title).IfNone(step.Record.Name);
                return held.ContainsKey(step) ? held : held.Add(step, MaterialDesign.Unused($"{name} {title}", key => taken(key)
                    || held.Exists(value => string.Equals(value, key, StringComparison.Ordinal)) || design.Stated(prefix + key).IsSome));
            }

            MaterialEdit Written(Field step, string place) {
                Option<MaterialRecord> record = design.Listing.Record(step.Record.Name);
                return step.Parts.Fold(MaterialEdit.Of(this with { Place = place, Root = step }), (edit, part) => part switch {
                    FieldPart.Listing => edit,
                    FieldPart.Reading read => edit + At(read, (path, _) => MaterialEdit.Set(path, keys[read.Field.Source])),
                    FieldPart.Showing shown => edit + At(shown, (path, _) => shown.Picture.Map(picture => Files.Find(picture).Match(
                        Some: file => MaterialEdit.Set(path, file),
                        None: () => picture is Picture.Image { Source: PixelSource.Frame frame } ? MaterialEdit.Set(path, frame.Data) : Unsupported(path))).IfNone(() => Unsupported(path))),
                    FieldPart.Following follow => edit + At(follow, (path, parameter) => parameter is MaterialParameter.Valued valued ? MaterialEdit.Stated(path, MaterialValue.Lanes(valued)
                        .Followed(Some((keys[follow.Field.Source], Some(follow.Field.Lane), follow.Reach)), Curve(follow))) : Unsupported(path), follow.Lanes * follow.Scalar.Size),
                });

                MaterialEdit At(FieldPart part, Func<string, MaterialParameter, MaterialEdit> write, int size = sizeof(uint))
                    => record.Bind(held => design.Listing.Place(held, part.Offset, size)).Map(member => write($"{place}.{member.Path}", member.Parameter)).IfNone(() => Unsupported(place));
            }

            static MaterialEdit Unsupported(string place) => MaterialEdit.Failed(Fault.Of(MaterialReason.Unsupported, new MaterialRefusal(place)));

            static Response<Seq<double>> Curve(FieldPart.Following follow)
                => follow.Field.Response.Map(curve => curve.Map(value => Seq<double>(value.X, value.Y, value.Z, value.W).Take(follow.Lanes)))
                    .IfNone(static () => new Response<Seq<double>>());
        }
    }

    internal sealed record Laid(string Place, MaterialDesign Part) : Change(Place);
    internal sealed record Named(string Place, material_edit_kind Kind, string Name) : Change(Place);
    internal sealed record Bare(string Place, material_edit_kind Kind) : Change(Place);

    internal unsafe material_edit Parameters(PinnedMemory pins) {
        return this switch {
            Text { Json: var json } => Stated(material_edit_kind.text, pins.Text(json), Encoding.UTF8.GetByteCount(json)),
            Lanes { Numbers: var numbers } => Stated(material_edit_kind.lanes, pins.Of<double>(numbers.ToArray()), numbers.Count),
            Node node => Record(node.Stage.Name, node.Name, node.Record.AsMemory()),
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
            return Stated(material_edit_kind.node, pins.Of<material_node>(node), 1);
        }
    }
}

public sealed class MaterialEdit {
    public static MaterialEdit Empty { get; } = Of();

    internal Fin<Seq<Change>> Changes { get; }
    internal HashMap<string, PixelFrame> Pictures { get; private init; }

    private MaterialEdit(Fin<Seq<Change>> changes) => Changes = changes;

    public static MaterialEdit operator +(MaterialEdit first, MaterialEdit then)
        => new((first.Changes, then.Changes).Apply(static (earlier, later) => (earlier + later).Strict()).As()) { Pictures = first.Pictures + then.Pictures };

    // --- [STAGES]

    public static MaterialEdit Add(string name, MaterialPreset preset, StageList? list = null, Option<string> on = default, Option<string> with = default)
        => Listed(StageList.Append(list), preset.Record, preset.Name, name, on, with);

    public static MaterialEdit Add<TRecord>(string name, TRecord record, StageList? list = null, Option<string> on = default, Option<string> with = default) where TRecord : unmanaged
        => (on || with).Fold(Node(StageList.Append(list), record, name), (edit, _) => edit + Stated(name, (MaterialLinks.Lies, Text(on)), (MaterialLinks.Joins, Text(with))));

    public static IO<MaterialEdit> Add(string name, PrintedSheet print, IRenderer renderer, StageList? list = null, Option<string> on = default, Option<string> with = default) {
        PrintProof proof = print.Print;
        return from view in IO.lift(print.Window.Match(Some: Fin.Succ, None: () => print.Whole))
               let free = print with { Window = view, Ground = None, Print = proof with { Sheet = proof.Sheet with { Paper = proof.Sheet.Paper with { Contact = 0f } } } }
               let surface = free.Surface
               let fields = SheetFields(view)
               from planes in Seq<(SheetField Field, Option<Picture> Shown)>(
                   (fields.Color, surface.Reflectance), (fields.Paper, free.Blank().Surface.Reflectance), (fields.Passed, surface.Transmission),
                   (fields.Mirrored, surface.Specular), (fields.Emission, surface.Emission), (fields.Height, surface.Relief))
                   .Choose(static plane => plane.Shown.Map(shown => (plane.Field, Shown: shown)))
                   .MapM(plane => renderer.Rendered(plane.Shown, view.Extent).Map(frame => (plane.Field, frame)))
               select Printed(name, proof, planes, list, @on, with);
    }

    public static unsafe IO<MaterialEdit> Add(string name, PixelFrame picture, Preset<PrintProof> press, Vector2 size, Vector2 paper, SheetView view,
        Vector2 place = default, uint impression = 0, StageList? list = null, Option<string> on = default, Option<string> with = default)
        => use(MaterialLibrary.Default).Bind(library => MaterialLibrary.Apart(_ => picture.Read(AlphaConvention.Associated, pixels => {
            fixed (Vector4* first = pixels)
                return Pressed(library, picture.Extent, (float*)first, press.Key, size, paper, place, view, impression);
        }, ColorEncoding.LinearSrgb).Bind(static result => result)
               .Map(planes => Printed(name, press.Value, planes, list, on, with)))).Bracket();

    private sealed record SheetField(string Control, field_picture Read);

    private static (SheetField Color, SheetField Paper, SheetField Passed, SheetField Mirrored, SheetField Emission, SheetField Height) SheetFields(SheetView view) {
        field_picture numbers = new() { sampling = field_sampling.linear, extent = new Vector3(view.Size, 0f) };
        field_picture pigment = numbers with { lanes = 3u, weight = 4u };
        return (new(nameof(material_printed_sheet.color), pigment), new(nameof(material_printed_sheet.paper), pigment),
            new(nameof(material_printed_sheet.passed), numbers), new(nameof(material_printed_sheet.mirrored), numbers),
            new(nameof(material_printed_sheet.emission), numbers), new(nameof(material_printed_sheet.height), numbers with { sampling = field_sampling.smooth }));
    }

    private static unsafe Fin<Seq<(SheetField Field, PixelFrame Frame)>> Pressed(MaterialLibrary library, PixelExtent extent, float* pixels, string press, Vector2 size,
        Vector2 paper, Vector2 place, SheetView view, uint impression) {
        using PinnedMemory pins = new();
        return from length in view.Extent.FrameLength
               let fields = SheetFields(view)
               from planes in library.Called<Seq<(SheetField Field, Vector4[] Data)>>((_, error) => {
                   float* Plane(out Vector4[] data) => (float*)pins.Of<Vector4>(data = GC.AllocateUninitializedArray<Vector4>(length));
                   material_print_job job = new() {
                       press = pins.Text(press), size = size, paper = paper, place = place, center = view.Center, texel = view.TexelSize, impression = impression,
                       columns = (uint)extent.Width, rows = (uint)extent.Height, width = (uint)view.Extent.Width, height = (uint)view.Extent.Height, picture = pixels,
                       reflectance = Plane(out Vector4[] color), stock = Plane(out Vector4[] stock), relief = Plane(out Vector4[] relief),
                       specular = Plane(out Vector4[] specular), transmission = Plane(out Vector4[] transmission), emission = Plane(out Vector4[] emission),
                   };
                   return (NativeMethods.material_print_sheet(&job, error), [(fields.Color, color), (fields.Paper, stock), (fields.Height, relief),
                       (fields.Mirrored, specular), (fields.Passed, transmission), (fields.Emission, emission)]);
               }, press)
               from frames in planes.Traverse(plane => PixelFrame.From(ImmutableCollectionsMarshal.AsImmutableArray(plane.Data), new PixelContent.Values(), view.Extent.Width)
                   .Map(frame => (plane.Field, frame))).As()
               select frames;
    }

    private static MaterialEdit Printed(string name, PrintProof proof, Seq<(SheetField Field, PixelFrame Frame)> planes, StageList? list, Option<string> on, Option<string> with) {
        PaperGrade grade = proof.Process.Stock.Grade;
        MaterialEdit stage = Add(name, MaterialPresets.material_printed_sheet_poster, list, on, with)
            + Set($"{name}.{nameof(material_printed_sheet.caliper)}", (grade.Weight / grade.Density).Meters.ToDouble())
            + Set($"{name}.{nameof(material_printed_sheet.ink)}", proof.Plates.Map(static plate => plate.Press.Film.Meters.ToDouble()).Max(0d));
        return planes.Fold(stage, (held, plane) => {
            string field = $"{name}_{plane.Field.Control}";
            return held + Field(field, plane.Field.Read) + Set($"{field}.{nameof(field_picture.picture)}", plane.Frame) + Set($"{name}.{plane.Field.Control}", field);
        });
    }

    internal static MaterialEdit Listed(string place, Option<string> stage, Option<string> preset, Option<string> name = default, Option<string> on = default, Option<string> with = default)
        => Stated(place, ("stage", Text(stage)), ("base", Text(preset)), ("name", Text(name)), (MaterialLinks.Lies, Text(on)), (MaterialLinks.Joins, Text(with)));

    internal static MaterialEdit Node<T>(string place, T record, Option<string> name = default) where T : unmanaged
        => Of(new Change.Node(place, typeof(T), name, [.. MaterialPath.Bytes(in record)]));

    public static MaterialEdit Field(string name, MaterialPreset preset) => Listed($"fields.{name}", preset.Record, preset.Name);
    public static MaterialEdit Field(string name, Field field, HashMap<Picture, string> files = default) => Field(name, _ => field, files);
    public static MaterialEdit Field(string name, Func<Func<string, Field>, Field> joined, HashMap<Picture, string> files = default) => Of(Change.Pattern.Joined(name, joined, files));
    public static MaterialEdit Field<TRecord>(string name, TRecord record) where TRecord : unmanaged => Node($"fields.{name}", record);

    public static MaterialEdit Lay(MaterialDesign part, StageList? list = null, Option<string> place = default) => Of(new Change.Laid(place.IfNone(() => (list ?? StageList.Formed).Place), part));

    public static MaterialEdit Chain(string chain, Option<string> name = default, StageList? list = null, Option<string> on = default,
        HashMap<string, string> fields = default, uint times = 1u, Option<string> counted = default)
        => Stated(StageList.Append(list), ("chain", Text(chain)), ("name", Text(name)), (MaterialLinks.Lies, Text(on)),
            ("fields", Some(fields).Filter(static held => !held.IsEmpty)
                .Map<JsonNode>(static held => new JsonObject(held.AsIterable().Map(static row => new KeyValuePair<string, JsonNode?>(row.Key, row.Value))))),
            ("repeat", new JsonObject([new("times", times), .. counted.Map(static field => new KeyValuePair<string, JsonNode?>("field", field)).ToSeq()])));

    // --- [PLACES]

    public static MaterialEdit Rename(string place, string name)
        => place.StartsWith("variants.", StringComparison.Ordinal) ? Copy(place, $"variants.{name}") + Remove(place) : Set($"{place}.name", name);

    public static MaterialEdit Preset(string place, string preset) => Set($"{place}.base", preset);
    public static MaterialEdit Move(string from, string to) => Of(new Change.Named(to, material_edit_kind.move, from));
    public static MaterialEdit Copy(string from, string to) => Of(new Change.Named(to, material_edit_kind.copy, from));
    public static MaterialEdit Remove(string place) => Of(new Change.Bare(place, material_edit_kind.restore));

    // --- [VALUES]

    public static MaterialEdit Seed(uint value) => Json("seed", () => JsonValue.Create(value));
    public static MaterialEdit Set(string place, params Seq<double> lanes) => Of(new Change.Lanes(place, lanes.Strict()));
    public static MaterialEdit Set(string place, string name) => Json(place, () => JsonValue.Create(name));

    public static MaterialEdit Set(string place, PixelFrame picture) {
        string name = $"{picture.Digest:x32}{ImageFormat.Exr.Extension}";
        return Set(place, name) + Holding(HashMap((name, picture)));
    }

    public static MaterialEdit Follow(string path, VectorDrawing drawing, UnitsNet.Length tolerance, bool fills = false, Option<string> source = default)
        => drawing.Waypoints(tolerance, fills).Match(
            Succ: places => Json($"{path}.{nameof(field_stroke.waypoints)}", () => new JsonArray([.. places.Map(static JsonNode (place) => new JsonObject {
                [nameof(field_waypoint.position)] = new JsonArray(place.position.X, place.position.Y, place.position.Z), [nameof(field_waypoint.width)] = place.width,
                [nameof(field_waypoint.facing)] = new JsonArray(place.facing.X, place.facing.Y, place.facing.Z), [nameof(field_waypoint.pressure)] = place.pressure,
                [nameof(field_waypoint.from)] = place.from, [nameof(field_waypoint.smoothness)] = place.smoothness,
            })])) + Set($"{path}.{nameof(field_stroke.width)}", 1d) + Set($"{path}.{nameof(field_stroke.period)}", 0d, 0d) + Set($"{path}.{nameof(field_stroke.enclosed)}", fills ? 1d : 0d)
                + Set($"{path}.source", MaterialLibrary.Text(source)),
            Fail: Failed);

    public static MaterialEdit Weave(string place, string file) => Of(new Change.Text(place, file));

    // --- [STATES]

    public MaterialEdit In(string state) => Arranged(held => held.Map(change => change with { Place = $"variants.{state}.{change.Place}" }));

    public static MaterialEdit Approve(string state, Option<DateTimeOffset> approved)
        => approved.Exists(static moment => moment <= DateTimeOffset.UnixEpoch)
            ? Failed(Fault.Of(MaterialReason.Unfit, new MaterialRefusal($"variants.{state}.approved")))
            : Stated($"variants.{state}", ("approved", JsonValue.Create(approved.Map(static moment => (moment - DateTimeOffset.UnixEpoch).TotalSeconds).IfNone(0d))));

    public static MaterialEdit Apply(string state) => Of(new Change.Named("", material_edit_kind.variant, state));
    public static MaterialEdit Carry(string field, string state) => Of(new Change.Named($"fields.{field}", material_edit_kind.variant, state));

    // --- [PRESETS]

    public static MaterialEdit Update(string place = "") => Of(new Change.Bare(place, material_edit_kind.update));
    public static MaterialEdit Keep(string place = "") => Of(new Change.Bare(place, material_edit_kind.keep));

    // --- [CHANGES]

    internal static MaterialEdit Of(params Seq<Change> changes) => new(changes.Strict());
    internal static MaterialEdit Holding(HashMap<string, PixelFrame> pictures, Seq<Change> changes = default) => new(changes.Strict()) { Pictures = pictures };
    internal static MaterialEdit Failed(Error error) => new(error);

    internal MaterialEdit Placed(MaterialDesign design)
        => Changes.Match(Succ: rows => rows.Exists(static row => row is Change.Pattern)
            ? rows.Fold(Holding(Pictures), (edit, row) => edit + (row is Change.Pattern pattern
                ? pattern.Placed(design, key => design.Step(key).IsSome || rows.Exists(change => Takes(change, key)) || edit.Changes.IfFail([]).Exists(change => Takes(change, key)))
                : Of(row))) : this, Fail: Failed);

    private static bool Takes(Change change, string key) => change.Place.EndsWith($".{key}", StringComparison.Ordinal);

    internal static MaterialEdit At(Fin<string> place, Func<string, MaterialEdit> edit) => place.Match(Succ: edit, Fail: Failed);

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
