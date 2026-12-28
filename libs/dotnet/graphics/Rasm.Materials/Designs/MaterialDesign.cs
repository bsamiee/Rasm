using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json.Nodes;
using LanguageExt.Traits.Domain;
using Rasm.ClangSharp;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Picture a design shows, and the slot that shows it")]
public sealed record MaterialImage(string Place, string Path, bool Color) {
    internal static readonly OutputDepth SavedDepth = OutputDepth.Float32;
    private static readonly ConditionalWeakTable<PixelFrame, StrongBox<UInt128>> s_written = [];

    [Description("Held in memory, under a path made from its content. No file stands there until the design is saved")]
    public Option<PixelFrame> Picture { get; init; }

    [Description("Page of the linked file, from zero")] public int Page { get; init; }
    [Description("Name of the layer, absent for the composite")] public Option<string> Layer { get; init; }

    public IO<PixelFrame> Open() => Picture.Map(static held => IO.pure(held)).IfNone(() => PictureFile.Read(new ImageLocation(Path) { Page = Page }, Layer, values: !Color));

    [Description("One number for its content, the same in memory as in the file a design saves it to")]
    internal IO<UInt128> Digest => Picture.Match(
        Some: held => IO.lift(() => s_written.TryGetValue(held, out StrongBox<UInt128>? known) ? Some(known.Value) : None).Bind(known => known.Match(Some: IO.pure, None: () => Written(held))),
        None: () => MaterialReason.Found(Path, use(IO.lift(() =>
            new FileStream(Path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 1 << 16, FileOptions.Asynchronous))).Bind(static stream => Read(stream)).Bracket()));

    private IO<UInt128> Written(PixelFrame picture)
        => (from stream in use(static () => new MemoryStream())
            from file in IO.lift(PictureFile.Of(picture, Path, SavedDepth))
            from written in file.Write(FileMetadata.Empty, stream)
            from started in IO.lift(() => stream.Position = 0L)
            from number in Read(stream)
            from kept in IO.lift(() => s_written.AddOrUpdate(picture, new StrongBox<UInt128>(number)))
            select number).Bracket();

    private static IO<UInt128> Read(Stream stream) => IO.liftAsync(async environment => {
        XxHash128 digest = new XxHash128().Integer(stream.Length);
        await digest.AppendAsync(stream, environment.Token).ConfigureAwait(false);
        return digest.GetCurrentHashAsUInt128();
    });
}

[Description("""
    Material a person edits, saves and forms: stages, the fields their controls follow, and named states of the whole.
    It never changes. An edit gives another design. Without the native library it keeps its text and answers no more
    """)]
public sealed record MaterialDesign : DomainType<MaterialDesign, string> {
    private delegate material_status Making(material_library* library, material_design** made, material_error** error);

    internal sealed unsafe class Held : IDisposable {
        private readonly NativeResource _resource;
        private readonly Lazy<(string Text, int Hash)> _text;
        private readonly Lazy<Option<JsonNode>> _document;

        internal MaterialLibrary Library { get; }
        internal material_design* Native { get; }
        internal material_graph* Graph { get; }
        internal Seq<MaterialStep> Fields { get; }
        internal Seq<MaterialStep> Steps { get; }
        internal Seq<MaterialImage> Images { get; }
        internal Seq<(string Name, Option<DateTimeOffset> Approved)> States { get; }
        internal string Text => _text.Value.Text;
        internal int Hash => _text.Value.Hash;

        internal Held(MaterialLibrary library, nint design) {
            Library = library;
            Native = (material_design*)design;
            _resource = new NativeResource(design, address => library.Table->design_destroy((material_design*)address), library.Native);
            _text = new(() => {
                string text = Retained(() => MaterialLibrary.Text(Library.Table->design_text_read(Native)));
                return (text, text.GetHashCode(StringComparison.Ordinal));
            });
            _document = new(() => Optional(JsonNode.Parse(Text)));
            Graph = library.Table->design_graph_read(Native);
            Fields = Laid(Graph->fields, (int)Graph->field_count);
            Steps = Laid(Graph->nodes, (int)Graph->count);
            Images = toSeq(new ReadOnlySpan<material_image>(Graph->images, (int)Graph->image_count).ToArray())
                .Map(static image => new MaterialImage(MaterialLibrary.Text(image.place), MaterialLibrary.Text(image.path), image.color is not 0u) {
                    Page = (int)image.page, Layer = MaterialLibrary.Text(image.layer) is { Length: > 0 } layer ? Some(layer) : None,
                }).Strict();
            States = toSeq(new ReadOnlySpan<material_variant>(Graph->variants, (int)Graph->variant_count).ToArray())
                .Map(static state => (MaterialLibrary.Text(state.name), state.approved is 0d ? Option<DateTimeOffset>.None : Some(DateTimeOffset.UnixEpoch.AddSeconds(state.approved)))).Strict();
        }

        internal T Retained<T>(Func<T> use) => _resource.Retained(_ => use());

        public void Dispose() => _resource.Dispose();

        [Description("What the text of the design states at a place")]
        internal Option<JsonNode> Stated(string place)
            => toSeq(place.Split(['.', '[', ']'], StringSplitOptions.RemoveEmptyEntries)).Fold(_document.Value, static (found, key) => found.Bind(node => node switch {
                JsonObject members => Optional(members[key]),
                JsonArray rows => parseInt(key).Filter(index => index >= 0 && index < rows.Count).Bind(index => Optional(rows[index])),
                _ => Option<JsonNode>.None,
            }));

        private Seq<MaterialStep> Laid(material_node* nodes, int count)
            => toSeq(Enumerable.Range(0, count)).Fold(Seq<MaterialStep>(), (earlier, index) => earlier.Add(new MaterialStep(this, nodes + index, Record(nodes[index]), earlier)));

        private MaterialRecord Record(material_node node) {
            string name = MaterialLibrary.Text(node.stage);
            return Library.Listing.Record(name).IfNone(() => new MaterialRecord(name, name, (int)node.size));
        }
    }

    private readonly string _text;

    internal Fin<Held> Bound { get; }
    private HashMap<string, PixelFrame> Pictures { get; init; }
    private Option<(MaterialDesign Whole, string State)> Shown { get; init; }
    private Option<MaterialEdit> Collected { get; init; }

    public Fin<MaterialLibrary> Library => Bound.Map(static held => held.Library);

    [Description("Folder its relative paths start from")]
    public Option<string> Origin { get; private init; }

    [Description("Stages in the order they form, with those of a branch before the stage that takes it")]
    public Seq<MaterialStep> Steps => Bound.Map(static held => held.Steps).IfFail([]);

    [Description("Fields in an order where each follows the ones it reads")]
    public Seq<MaterialStep> Fields => Bound.Map(static held => held.Fields).IfFail([]);

    [Description("Width one repeat spans to show the material, as its last substance asks")]
    public UnitsNet.Length Width
        => (Steps.Filter(static step => step.Stage.Role == Some(MaterialRole.Substance)).Last || Steps.Last).Map(static step => step.Stage.Width).Filter(static width => width > 0f)
            .Map(static width => UnitsNet.Length.FromMeters(width)).IfNone(UnitsNet.Length.FromMeters(1d));

    private MaterialDesign(string text, Fin<Held> bound) => (_text, Bound) = (text, bound);

    // --- [OPENING]

    [Description("Reads the text a design is saved as, with the library every design uses. A Weaving Information File makes a cotton cloth")]
    public static Fin<MaterialDesign> From(string value)
        => MaterialLibrary.Default.RunSafe().Match(Succ: library => library.Design(value), Fail: error => new MaterialDesign(value, error));

    public string To() {
        MaterialDesign whole = Whole();
        return whole.Bound.Map(static held => held.Text).IfFail(whole._text);
    }

    [Description("Starts from one stage and one of its presets, which the design keeps")]
    public static Fin<MaterialDesign> Of(string name, MaterialPreset preset, MaterialLibrary? library = null) => Of(MaterialEdit.Add(name, preset), library);

    public static Fin<MaterialDesign> Of<TStage>(string name, TStage record, MaterialLibrary? library = null) where TStage : unmanaged => Of(MaterialEdit.Add(name, record), library);

    [Description("A material composed in code: its fields and stages are added to a design that has none")]
    public static Fin<MaterialDesign> Of(MaterialEdit stages, MaterialLibrary? library = null) => Read(/*lang=json,strict*/ """{ "formed": [] }""", library).Bind(design => design.Edit(stages));

    internal static Fin<MaterialDesign> Read(string text, MaterialLibrary? library) => Optional(library).Match(Some: held => held.Design(text), None: () => From(text));

    internal static unsafe Fin<MaterialDesign> Of(MaterialLibrary library, string text, Option<string> origin) {
        using PinnedMemory pins = new();
        sbyte* bytes = pins.Text(text);
        nuint size = (nuint)Encoding.UTF8.GetByteCount(text);
        return Made(library, (native, made, error) => library.Table->design_read(native, bytes, size, made, error), nameof(MaterialDesign), origin.Map(Path.GetFullPath), HashMap<string, PixelFrame>());
    }

    private static unsafe Fin<MaterialDesign> Made(MaterialLibrary library, Making call, object subject, Option<string> origin, HashMap<string, PixelFrame> pictures)
        => library.Called((native, error) => {
            material_design* made = null;
            return (call(native, &made, error), (nint)made);
        }, subject).Bind(made => Try.lift(() => new MaterialDesign("", new Held(library, made)) { Origin = origin, Pictures = pictures }).Run());

    // --- [FILES]

    [Description("Reads a saved design. Its pictures are found from the folder it lies in")]
    public static IO<MaterialDesign> Open(string path, MaterialLibrary? library = null)
        => from file in IO.lift(() => Path.GetFullPath(path))
           from text in IO.liftAsync(environment => File.ReadAllTextAsync(file, environment.Token))
           from design in IO.lift(() => Read(text, library))
           select design.At(Path.GetDirectoryName(file) ?? file);

    [Description("Writes the design, and beside it the pictures it holds in memory. Paths of other pictures start from the new folder. Answers the design as it lies there")]
    public IO<MaterialDesign> Save(string path)
        => from file in IO.lift(FilePath.From(Path.GetFullPath(path)))
           let folder = file.Folder.To()
           let whole = Whole()
           from drawn in toSeq(whole.Pictures.AsIterable()).Filter(row => whole.Images.Exists(image => string.Equals(image.Path, row.Key, StringComparison.Ordinal)))
               .IterM(row => ((PixelReader)row.Value).Save(Path.Combine(folder, row.Key), MaterialImage.SavedDepth))
           from moved in IO.lift(() => whole.Relocated(folder))
           from saved in FilePublication.Write(file, stream => IO.liftVAsync(environment => stream.WriteAsync(Encoding.UTF8.GetBytes(moved.To()), environment.Token).ToUnit()), durability: Durability.Atomic)
           select moved with { Pictures = HashMap<string, PixelFrame>() };

    [Description("Lets relative paths start from a folder, as they stand")]
    public MaterialDesign At(string directory) => this with { Origin = Some(Path.GetFullPath(directory)), Shown = Shown.Map(shown => (shown.Whole.At(directory), shown.State)) };

    [Description("Shows the same pictures from another folder, each at the path a caller gives for it")]
    public Fin<MaterialDesign> Relocated(string directory, Func<string, string>? resolve = null) => Placed(Some(Path.GetFullPath(directory)), resolve ?? identity);

    private Fin<MaterialDesign> Placed(Option<string> origin, Func<string, string> resolve)
        => Shown.Match(
            Some: shown => shown.Whole.Placed(origin, resolve).Bind(whole => whole.In(shown.State)),
            None: () => (this with { Origin = origin }).Edit([.. Images.Filter(static image => image.Picture.IsNone && image.Path.Length > 0).DistinctBy(static image => image.Place, StringComparer.Ordinal)
                .Select(image => MaterialEdit.Set(image.Place, origin.Match(Some: folder => Path.GetRelativePath(folder, resolve(image.Path)), None: () => resolve(image.Path))))]));

    [Description("Every picture it shows, by its full path")]
    public Seq<MaterialImage> Images
        => Bound.Map(held => held.Images.Map(image => Pictures.Find(image.Path).Match(
            Some: picture => image with { Picture = picture },
            None: () => image with { Path = image.Path.Length is 0 ? "" : Origin.Match(Some: folder => Path.GetFullPath(image.Path, folder), None: () => Path.GetFullPath(image.Path)) })).Strict()).IfFail([]);

    [Description("""
        One number for all it states: its stages, the state it shows and the content of its pictures. Where the pictures lie does not count, and one held in memory counts as the file it is saved to.
        Fails with MaterialReason.Missing and the path where a picture is not there
        """)]
    public IO<UInt128> Identity {
        get {
            MaterialDesign whole = Whole();
            Seq<MaterialImage> shown = (whole.Images + Images).Filter(static image => image.Path.Length > 0).Strict();
            return from numbers in toSeq(shown.DistinctBy(static image => image.Path, StringComparer.Ordinal)).MapM(static image => image.Digest.Map(number => (image.Path, Number: number)))
                   let known = toHashMap(numbers)
                   from placeless in IO.lift(shown.IsEmpty ? whole : whole.Edit([.. whole.Images.Filter(static image => image.Path.Length > 0).DistinctBy(static image => image.Place, StringComparer.Ordinal)
                       .Select(image => MaterialEdit.Set(image.Place, known[image.Path].ToString("x32", CultureInfo.InvariantCulture)))]))
                   select ContentKeys.Of(nameof(Identity), hash => hash.Text(placeless.To()).Optional(State, static (held, state) => held.Text(state))
                       .Rows(shown, (held, image) => held.Integer(known[image.Path])));
        }
    }

    // --- [READING]

    [Description("Stage of a name, else field of a name, else either at a place")]
    public Option<MaterialStep> Step(string key)
        => (Steps + Fields).Find(step => step.Name == Some(key)) || (Steps + Fields).Find(step => string.Equals(step.Place, key, StringComparison.Ordinal));

    [Description("A whole stage or field as the record it is, through which its controls, parts and lists are named. It may be one an edit is about to add")]
    public MaterialControl<TStage> Control<TStage>(string step) where TStage : unmanaged => new(Listing, step, "", Step(step).Match(Some: static held => held.Entry("").Bind(static entry => entry.Name), None: () => Some(step)));

    [Description("One control or part of a stage, named by its member")]
    public MaterialControl<TControl> Control<TStage, TControl>(string step, MaterialMember<TStage, TControl> member) where TStage : unmanaged where TControl : unmanaged => Control<TStage>(step).Control(member);

    [Description("Every part of one record, in any stage or field. A stage that is that record counts as one")]
    public Seq<MaterialControl<TPart>> Controls<TPart>() where TPart : unmanaged
        => toSeq((Steps + Fields).DistinctBy(static step => step.Place, StringComparer.Ordinal)).Bind(step => step.Records.Filter(static held => MaterialPath.Names<TPart>(held.Record))
            .Map(held => new MaterialControl<TPart>(Listing, step.Key, held.Path, step.Entry(held.Path).Bind(static entry => entry.Name)))).Strict();

    [Description("What an editor shows for the control at a place, as a refused edit or a comparison names it")]
    public Option<Field<MaterialDesign>> Field(string place) => Located(place).Bind(static held => MaterialEditor.Field(held.Step, held.Path));

    [Description("Every control that follows a field, as an editor shows it")]
    public Seq<Field<MaterialDesign>> Followers(string field)
        => toSeq((Steps + Fields).Bind(step => step.Following(field).Choose(path => MaterialEditor.Field(step, path))).DistinctBy(static row => row.Property.Key)).Strict();

    [Description("What a saved design would state at a place")]
    internal Option<JsonNode> Stated(string place)
        => Bound.ToOption().Bind(held => held.Stated(Located(place).Map(static at => MaterialPath.Joined(at.Step.Place, at.Step.Numbered(at.Path))).IfNone(place)));

    internal Option<string> Json(string place) => Stated(place).Map(static node => node.ToJsonString());

    [Description("Name the design states at a place, as a word of a stage")]
    internal Option<string> Word(string place) => Stated(place).Bind(static node => node is JsonValue value && value.TryGetValue(out string? word) ? Optional(word) : None);

    [Description("A name like the one wanted that no stage or field has yet")]
    public string Unused(string wanted) => Unused(wanted, name => Step(name).IsSome);

    [Description("A name like the one wanted that is free, with a number after it where the name itself is taken, and one an edit can state as a place")]
    public static string Unused(string wanted, Func<string, bool> taken) => wanted.Replace('.', ' ').Replace('[', ' ').Replace(']', ' ').Trim().Unused(taken);

    [Description("What each stage and field takes from another: the surface it lies on, joins or reads, and the field behind each control")]
    public Seq<MaterialLink> Links => MaterialLinks.Of(this);

    [Description("Everything a stage or field can take from another, its surfaces first")]
    public Seq<MaterialInput> Inputs(string step) => Step(step).ToSeq().Bind(MaterialLinks.Inputs);

    [Description("Names it gives its stages, parts, lots and kinds of unit, and those its fields look for, for a drawing that names its pieces after them")]
    public Seq<string> Names
        => toSeq((Steps + Fields).DistinctBy(static step => step.Place, StringComparer.Ordinal)).Bind(step => step.Entries.Choose(static entry => entry.Name) + step.Words.Choose(path => Word($"{step.Place}.{path}"))).Distinct().Strict();

    [Description("Texts of the entries of a list")]
    internal Seq<string> Entries(string list) => Stated(list).ToSeq().Bind(static node => node is JsonArray rows ? toSeq(rows) : []).Map(static row => MaterialLibrary.Text(Optional(row?.ToJsonString()))).Strict();

    internal MaterialListing Listing => Library.Map(static library => library.Listing).IfFail(MaterialListing.Current);

    [Description("Stage or field that holds a place, and the rest of the place inside it, as wall and kiln.heat")]
    public Option<(MaterialStep Step, string Path)> Located(string place)
        => toSeq((Steps + Fields).Bind(static step => Seq((Step: step, At: step.Place), (Step: step, At: step.Key))).Filter(held => MaterialPath.Within(place, held.At))
            .OrderByDescending(static held => held.At.Length)).Head.Map(held => (held.Step, MaterialPath.Inside(place, held.At)));

    // --- [EDITING]

    [Description("Applies edits in order as one change, or none of them. A refusal is a MaterialReason that names the place")]
    public Fin<MaterialDesign> Edit(params ReadOnlySpan<MaterialEdit> edits) {
        MaterialEdit edit = toSeq(edits.ToArray()).Fold(MaterialEdit.Empty, static (held, next) => held + next);
        return Collected.Match(
            Some: held => this with { Collected = Some(held + edit) },
            None: () => Shown.Match(
                Some: shown => shown.Whole.Edit(edit.In(shown.State)).Bind(whole => whole.In(shown.State)),
                None: () => Bound.Bind(held => Applied(held, edit.Placed(this)))));
    }

    private Fin<MaterialDesign> Applied(Held held, MaterialEdit edit)
        => from rows in edit.Changes
           from ready in rows.Traverse(change => change is Change.Laid laid
               ? laid.Part.Under(held.Library, Origin).Map(part => (Change: (Change)(laid with { Part = part }), part.Pictures))
               : (Change: change, Pictures: HashMap<string, PixelFrame>())).As()
           from made in ready.IsEmpty ? this : Changed(held, ready.Map(static row => row.Change).Strict(), ready.Fold(Pictures + edit.Pictures, static (pictures, row) => pictures + row.Pictures))
           select made;

    private unsafe Fin<MaterialDesign> Changed(Held held, Seq<Change> changes, HashMap<string, PixelFrame> pictures) {
        using PinnedMemory pins = new();
        material_edit* first = pins.Of<material_edit>(changes.Map(change => change.Parameters(pins)).ToArray());
        nuint count = (nuint)changes.Count;
        Fin<MaterialDesign> made = held.Retained(() => Made(held.Library,
            (_, changed, error) => held.Library.Table->design_edit(held.Native, first, count, changed, error), changes.Map(static change => change.Place), Origin, pictures));
        GC.KeepAlive(changes);
        return made.MapFail(error => Error.Many(error.FoldM(leaf => Seq(leaf is Fault<MaterialReason> { Subject: MaterialRefusal refusal } fault && fault.HasReason(MaterialReason.Approved)
            ? fault with {
                Subject = refusal with {
                    Approved = held.States.Find(state => string.Equals($"variants.{state.Name}", refusal.Place, StringComparison.Ordinal)).Bind(static state => state.Approved),
                },
            }
            : leaf)).As()));
    }

    [Description("The stage, field or list at a place as a design of its own, with the fields and chains it uses")]
    public unsafe Fin<MaterialDesign> Lifted(string place)
        => Bound.Bind(held => {
            using PinnedMemory pins = new();
            sbyte* at = pins.Text(place);
            return held.Retained(() => Made(held.Library, (_, part, error) => held.Library.Table->design_lift(held.Native, at, part, error), place, Origin, Pictures));
        });

    [Description("The stages and fields of these names or places as a design of their own, with the fields and chains they use. A stage between two of them is left out")]
    public Fin<MaterialDesign> Lifted(Seq<string> steps) => MaterialLinks.Lifted(this with { Shown = None }, steps);

    [Description("Lays the stages and fields of another design under a stage, on what it lay on until then, or on top of all. One whose name is taken gets a name like it")]
    public Fin<MaterialDesign> With(MaterialDesign part, Option<string> before = default) => MaterialLinks.With(this, part, before);

    [Description("""
        The design once these are all its links, each by the input it goes to, as on, with or joints.width. Whole designs are added under names that links can use, and what is removed leaves.
        A stage moves behind what it takes, one above a stage that leaves lies on what that lay on, and a control follows as it does when a person picks the field in its row
        """)]
    public Fin<MaterialDesign> Linked(Seq<(string From, string To, string Input)> links, Seq<(string Name, MaterialDesign Part)> added = default, Seq<string> removed = default)
        => MaterialLinks.Linked(this, links, added, removed);

    [Description("""
        The weave at a place as a Weaving Information File, which looms and weaving programs open: threading, tie-up, treadling, and the color, spacing and thickness
        of each end and pick over one repeat. Fades, a figure and dyes along a yarn stay out of it
        """)]
    public unsafe Fin<string> WeavingFile(string place)
        => Bound.Bind(held => {
            using PinnedMemory pins = new();
            sbyte* at = pins.Text(place);
            return held.Retained(() => held.Library.Called((_, error) => {
                sbyte* text = null;
                material_status status = held.Library.Table->design_weave_read(held.Native, at, &text, error);
                return (status, text is null ? "" : MaterialLibrary.Text(text));
            }, place));
        });

    [Description("The design as another library holds it, with the pictures it has in memory")]
    internal Fin<MaterialDesign> Under(MaterialLibrary library) => Under(library, Origin);

    private Fin<MaterialDesign> Under(MaterialLibrary library, Option<string> origin)
        => (Library.Exists(own => ReferenceEquals(own, library)) ? this : library.Design(To(), Origin).Map(read => read with { Pictures = Pictures })
                .Bind(read => State.Match(Some: read.In, None: () => read)))
            .Bind(design => design.Origin == origin ? design : design.Placed(origin, identity));

    [Description("The design with one control a part of its usual range away, to see where it acts, and the times such a move goes into that range")]
    internal Fin<(MaterialDesign Design, double Times)> Moved(string place, double part)
        => from held in Located(place).ToFin(Fault.Of(MaterialReason.Absent, new MaterialRefusal(place)))
           from moved in held.Step.Moved(held.Path, part).ToFin(Fault.Of(MaterialReason.Unfit, new MaterialRefusal(place)))
           from varied in Edit(moved.Edit)
           select (varied, moved.Times);

    // --- [STATES]

    [Description("Named states of the design and when each was approved in UTC. A state without a date accepts edits")]
    public Seq<(string Name, Option<DateTimeOffset> Approved)> States => Bound.Map(static held => held.States).IfFail([]);

    [Description("State an edit goes to, none for the design itself")]
    public Option<string> State => Shown.Map(static shown => shown.State);

    [Description("The design as a named state has it. Its edits go to that state alone, and its text holds the whole design")]
    public Fin<MaterialDesign> In(string state)
        => Whole().Edit(MaterialEdit.Apply(state)).Map(shown => shown with { Shown = Some((Whole(), state)) });

    [Description("The design itself, from any of its states")]
    public MaterialDesign Whole() => Shown.Map(static shown => shown.Whole).IfNone(this);

    // --- [COMPARISON]

    [Description("""
        What another design has otherwise, by the controls it differs in, each carried over by itself, together or by a share.
        Stages match by name, then by their kind in order, then by parts of one kind in different stages, so a brick can take the joint of a rubble wall.
        Every row is a MaterialDifference. Stages, choices and the field a control follows go over whole at a share of 1
        """)]
    public Fin<Differences<MaterialDesign>> Differences(MaterialDesign other)
        => from held in Bound
           from same in other.Under(held.Library, Origin)
           let states = (State || other.State).IsSome ? [] : (States + same.States).Map(static state => state.Name).Distinct().Strict()
           from rows in MaterialComparison.Between(this, same with { Shown = None }, states)
           select new Differences<MaterialDesign>(rows) {
               Together = Some<Func<MaterialDesign, Func<MaterialDesign, Fin<MaterialDesign>>, Fin<MaterialDesign>>>(static (design, write)
                   => write(design with { Collected = Some(MaterialEdit.Empty) }).Bind(collected => design.Edit(collected.Collected.IfNone(MaterialEdit.Empty).Settled()))),
           };

    public bool Equals([NotNullWhen(true)] MaterialDesign? other)
        => ReferenceEquals(this, other) || (other is not null && Origin == other.Origin && State == other.State && ReferenceEquals(Listing, other.Listing) && Collected.IsNone && other.Collected.IsNone
            && string.Equals(To(), other.To(), StringComparison.Ordinal));

    public override int GetHashCode() {
        MaterialDesign whole = Whole();
        return HashCode.Combine(Origin, State, whole.Bound.Map(static held => held.Hash).IfFail(whole._text.GetHashCode(StringComparison.Ordinal)));
    }
}
