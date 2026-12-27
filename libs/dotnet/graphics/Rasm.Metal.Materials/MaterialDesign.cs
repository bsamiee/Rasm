using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.IO.Hashing;
using System.Text;
using System.Text.Json.Nodes;
using LanguageExt.Traits.Domain;
using Rasm.Imaging.Materials;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialStep {
    public string Place { get; }
    public MaterialStage Stage { get; }
    public Option<string> Name { get; }
    public Option<string> Base { get; }
    public Option<MaterialStep> Before { get; }
    public Option<MaterialStep> Second { get; }
    public ImmutableArray<byte> Controls { get; }
    public ImmutableArray<material_varying> Varying { get; }
    public FrozenDictionary<string, string> Names { get; }

    internal Option<MaterialPreset> Standing => Base.Bind(Stage.Preset);

    internal unsafe MaterialStep(MaterialStage stage, string place, material_node node, Seq<MaterialStep> earlier) {
        Stage = stage;
        Place = place;
        Name = Named(node.name);
        Base = Named(node.@base);
        Before = Surface(node.before);
        Second = Surface(node.second);
        Controls = [.. new ReadOnlySpan<byte>(node.record, (int)node.size)];
        Varying = [.. new ReadOnlySpan<material_varying>(node.varying, (int)node.varying_count)];
        Names = node.entry_count switch {
            0 => Standing.Map(static preset => preset.Names.ToFrozenDictionary(StringComparer.Ordinal)).IfNone(FrozenDictionary<string, string>.Empty),
            _ => new ReadOnlySpan<material_entry>(node.entries, (int)node.entry_count).ToArray()
                .ToFrozenDictionary(static entry => MaterialLibrary.Text(entry.place), static entry => MaterialLibrary.Text(entry.name), StringComparer.Ordinal),
        };

        Option<MaterialStep> Surface(uint number) => number switch { 0 => None, _ => earlier[(int)number - 1] };

        static Option<string> Named(sbyte* text) => MaterialLibrary.Text(text) switch { "" => None, var name => name };
    }

    public Option<Arr<double>> Lanes(MaterialParameter parameter) => IsVaried(parameter) switch {
        true => None,
        false => Some(toArray(parameter.Read(Controls.AsSpan()))),
    };

    public bool IsVaried(MaterialParameter parameter, Option<int> lane = default)
        => Varying.Any(varying => varying.offset < parameter.Offset + lane.Map(static at => at + 1).IfNone(parameter.Lanes) * parameter.Scalar.Size
            && parameter.Offset + lane.IfNone(0) * parameter.Scalar.Size < varying.offset + varying.lanes * varying.scalar.Size);
}

public sealed record MaterialDesign : DomainType<MaterialDesign, string> {
    private delegate material_status Making(material_library* library, material_design** made, material_error** error);

    internal sealed unsafe class Held : MaterialHandle {
        internal material_design* Native => (material_design*)handle;
        internal Seq<MaterialStep> Steps { get; }
        internal FrozenDictionary<string, MaterialStep> Places { get; }
        internal ILookup<string, MaterialStep> Chains { get; }
        internal Option<MaterialStep> Formed { get; }
        internal Seq<MaterialImage> Images { get; }
        internal UnitsNet.Length Width { get; }

        internal Held(MaterialLibrary library, nint design) : base(library, design) {
            material_graph* graph = MaterialLibrary.Table->design_graph_read(Native);
            Steps = toSeq(Range(0, (int)graph->count)).Fold(Seq<MaterialStep>(), (earlier, index) => {
                material_node node = graph->nodes[index];
                string place = MaterialLibrary.Text(MaterialLibrary.Table->design_place_read(Native, (nuint)index));
                return earlier.Add(new MaterialStep(library.Stage(node), place, node, earlier));
            });
            Formed = graph->formed switch { 0 => Steps.Last, var at => Steps[(int)at - 1] };
            Places = Steps.Filter(static step => step.Place.Length > 0).ToFrozenDictionary(static step => step.Place, StringComparer.Ordinal);
            Chains = Steps.Choose(static step => step.Place.LastIndexOf('[') switch {
                >= 0 and var index => Some((Place: step.Place[..index], Step: step)),
                _ => None,
            }).ToLookup(static row => row.Place, static row => row.Step, StringComparer.Ordinal);
            Width = MaterialLibrary.Width(Steps.Map(static step => step.Stage));
            material_image* first = null;
            nuint count = MaterialLibrary.Table->design_images_read(Native, &first);
            Images = toSeq(new ReadOnlySpan<material_image>(first, (int)count).ToArray()).Map(image => {
                MaterialStep step = Steps[(int)image.node];
                return new MaterialImage(MaterialLibrary.Text(image.path), step.Stage.IsColor(step.Varying[(int)image.varying]));
            }).Strict();
        }

        protected override void Destroy(nint value) => MaterialLibrary.Table->design_destroy((material_design*)value);
    }

    private readonly string _text;
    private readonly Lazy<JsonNode?> _document;

    private Option<Held> Read { get; }
    internal Fin<Held> Bound => Read.ToFin(Fault.Of(MetalReason.Missing, nameof(MaterialLibrary)));
    public Fin<MaterialLibrary> Library { get; }
    public Option<string> Origin { get; }
    public Seq<MaterialStep> Steps => Read.Map(static held => held.Steps).IfNone([]);
    public Option<MaterialStep> Formed => Read.Bind(static held => held.Formed);
    public Seq<string> Images => Read.Map(static held => held.Images.Map(static image => image.Path)).IfNone([]);
    public Seq<MaterialImage> ImageBindings => Read.Map(held => held.Images.Map(image => image with { Path = ResolvedPath(image.Path) }).Strict()).IfNone([]);
    public UnitsNet.Length Width => Read.Map(static held => held.Width).IfNone(MaterialLibrary.DefaultWidth);

    private MaterialDesign(string text, Option<string> origin = default, Option<Held> read = default) {
        (_text, Origin, Read) = (text, origin, read);
        Library = Bound.Map(static held => held.Library);
        _document = new(() => JsonNode.Parse(text));
    }

    // --- [READING]

    public static Fin<MaterialDesign> From(string value)
        => OperatingSystem.IsMacOS() switch {
            true => MaterialLibrary.Default.RunSafe().Bind(library => library.Design(value)),
            false => new MaterialDesign(value),
        };

    public static Fin<MaterialDesign> From(MaterialStage stage, MaterialPreset preset)
        => From(new JsonObject { ["formed"] = new JsonArray(Declared(stage, preset: Some(preset))) }.ToJsonString());

    internal static JsonObject Declared(MaterialStage stage, Option<MaterialStage> second = default, Option<MaterialPreset> preset = default)
        => new([
            new("stage", stage.Name),
            .. (preset || toSeq(stage.Presets).Head).Map(static held => new KeyValuePair<string, JsonNode?>("base", held.Name)).ToSeq(),
            .. second.Map(static other => new KeyValuePair<string, JsonNode?>("with", new JsonArray(Declared(other)))).ToSeq(),
        ]);

    public string To() => _text;

    public MaterialDesign At(string directory) => new(_text, Some(Path.GetFullPath(directory)), Read);

    public string ResolvedPath(string path) => Origin.Match(Some: directory => Path.GetFullPath(path, directory), None: () => Path.GetFullPath(path));

    public IO<UInt128> AssetDigest
        => from digest in IO.lift(static () => new XxHash128())
           from appended in ImageBindings.Map(static image => image.Path).Distinct().IterM(path => IO.liftAsync(async environment => {
               FileStream stream = new(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 1 << 16, FileOptions.Asynchronous);
               await using (stream.ConfigureAwait(false)) {
                   _ = digest.Text(path).Integer(stream.Length);
                   await digest.AppendAsync(stream, environment.Token).ConfigureAwait(false);
               }

               return unit;
           }))
           select digest.GetCurrentHashAsUInt128();

    internal static unsafe Fin<MaterialDesign> Of(MaterialLibrary library, string text, Option<string> origin) {
        using PinnedMemory pins = new();
        nint bytes = (nint)pins.Text(text);
        nuint size = (nuint)Encoding.UTF8.GetByteCount(text);
        return Made(library, (native, made, error) => MaterialLibrary.Table->design_read(native, (sbyte*)bytes, size, made, error), text, origin.Map(Path.GetFullPath));
    }

    private static unsafe Fin<MaterialDesign> Made(MaterialLibrary library, Making call, object subject, Option<string> origin)
        => library.Created((native, error) => {
            material_design* made = null;
            return (call(native, &made, error), (nint)made);
        }, subject, made => {
            Held read = new(library, made);
            return new MaterialDesign(MaterialLibrary.Text(MaterialLibrary.Table->design_text_read(read.Native)), origin, Some(read));
        });

    // --- [CONTROLS]

    public Option<MaterialStep> Step(string place) => Read.Bind(held => Optional(held.Places.GetValueOrDefault(place)));

    internal Seq<MaterialStep> Chain(string place) => Read.Map(held => toSeq(held.Chains[place])).IfNone([]);

    private static Option<JsonNode> Found(JsonNode? root, string place)
        => toSeq(place.Split(['.', '[', ']'], StringSplitOptions.RemoveEmptyEntries)).Fold(Optional(root), static (found, key) => found.Bind(node => node switch {
            JsonObject fields => Optional(fields[key]),
            JsonArray rows => parseInt(key).Filter(index => index >= 0 && index < rows.Count).Bind(index => Optional(rows[index])),
            _ => Option<JsonNode>.None,
        }));

    internal Option<string> Expression(string place) => Found(_document.Value, place).Map(static value => value.ToJsonString());

    public Option<string> Base(string place)
        => Found(_document.Value, place).Bind(static node => node switch {
            JsonObject fields => Optional(fields["base"]?.GetValue<string>()),
            JsonValue value when value.TryGetValue(out string? name) => Some(name),
            _ => Option<string>.None,
        });

    public Option<(MaterialStep Step, MaterialParameter Parameter)> Control(string place)
        => Steps.Choose(step => toSeq(step.Stage.Parameters).Find(parameter => string.Equals($"{step.Place}.{parameter.Path}", place, StringComparison.Ordinal))
            .Map(parameter => (step, parameter))).Head;

    public Arr<double> Standard(MaterialStep step, MaterialParameter parameter)
        => (toSeq(step.Stage.Parts).Filter(part => parameter.Path.StartsWith($"{part.Path}.", StringComparison.Ordinal)).OrderByDescending(static part => part.Path.Length).AsIterable().ToSeq()
                .Choose(part => from name in Base($"{step.Place}.{part.Path}")
                                from held in Read
                                from preset in held.Library.Parts[part.Part].Preset(name)
                                from lanes in preset.Lanes(parameter.Path[(part.Path.Length + 1)..])
                                select lanes).Head
            || step.Standing.Bind(preset => preset.Lanes(parameter.Path))).IfNone(() => toArray(Enumerable.Repeat(0d, parameter.Lanes)));

    // --- [EDITING]

    public unsafe Fin<MaterialDesign> Edit(string place, JsonNode? value)
        => Bound.Bind(held => {
            using PinnedMemory pins = new();
            nint at = (nint)pins.Text(place);
            nint next = Optional(value).Map(node => (nint)pins.Text(node.ToJsonString())).IfNone(0);
            return held.Retained(() => Made(held.Library, (_, made, error) => MaterialLibrary.Table->design_edit(held.Native, (sbyte*)at, (sbyte*)next, made, error), place, Origin));
        });

    internal Fin<MaterialDesign> Named(string place, string name)
        => Step(place).Bind(static step => step.Name).Match(
            Some: before => Rewrite(Origin, root => {
                _ = Found(root, place).Iter(node => node["name"] = name);
                _ = Steps.Iter(step => Found(root, step.Place).Iter(node => {
                    _ = step.Before.Bind(static source => source.Name).Filter(previous => string.Equals(previous, before, StringComparison.Ordinal) && node["on"] is JsonValue).Iter(_ => node["on"] = name);
                    _ = step.Second.Bind(static source => source.Name).Filter(previous => string.Equals(previous, before, StringComparison.Ordinal) && node["with"] is JsonValue).Iter(_ => node["with"] = name);
                }));
            }),
            None: () => Edit($"{place}.name", JsonValue.Create(name)));

    public Fin<MaterialDesign> Relocated(string directory, Func<string, string>? resolve = null)
        => Rewrite(Some(Path.GetFullPath(directory)), root => Pictures(root).Iter(node =>
            node["image"] = Path.GetRelativePath(directory, (resolve ?? identity)(ResolvedPath(node["image"]!.GetValue<string>())))));

    private static Seq<JsonObject> Pictures(JsonNode? node) => node switch {
        JsonObject fields when fields["kind"] is JsonValue kind && kind.TryGetValue(out string? name) && name is "image" && fields["image"] is JsonValue => [fields],
        JsonObject fields => toSeq(fields).Bind(static entry => Pictures(entry.Value)),
        JsonArray entries => toSeq(entries).Bind(Pictures),
        _ => [],
    };

    private Fin<MaterialDesign> Rewrite(Option<string> origin, Action<JsonNode> change)
        => Bound.Bind(held => {
            JsonNode root = _document.Value!.DeepClone();
            change(root);
            return held.Library.Design(root.ToJsonString(), origin);
        });

    // --- [EQUALITY]

    public bool Equals([NotNullWhen(true)] MaterialDesign? other)
        => other is not null && Library.Equals(other.Library) && Origin == other.Origin && string.Equals(_text, other._text, StringComparison.Ordinal);

    public override int GetHashCode() => HashCode.Combine(_text, Origin, Library);
}
