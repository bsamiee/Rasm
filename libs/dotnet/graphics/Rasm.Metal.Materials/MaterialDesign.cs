using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json.Nodes;
using LanguageExt.Traits.Domain;
using Rasm.Imaging.Materials;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialStep(string Place, MaterialStage Stage, Option<string> Base, ImmutableArray<byte> Controls, Seq<material_varying> Varying) {
    public Seq<MaterialStep> With { get; init; }
    public FrozenDictionary<string, string> Names { get; init; } = FrozenDictionary<string, string>.Empty;

    public Option<Arr<double>> Lanes(MaterialParameter parameter)
        => Varying.Exists(varying => varying.offset == (uint)parameter.Offset) ? None : Some(toArray(parameter.Read(Controls.AsSpan())));

    internal Option<MaterialPreset> Standing => Base.Bind(Stage.Preset);
}

public sealed unsafe class MaterialDesign : DomainType<MaterialDesign, string>, IEquatable<MaterialDesign> {
    private delegate material_status Making(material_library* library, material_design** made, material_error** error);

    internal sealed class Held(MaterialLibrary library, nint design) : MaterialHandle(library, design) {
        internal material_design* Native => (material_design*)handle;

        private protected override void Destroy() => NativeMethods.material_design_destroy(Native);
    }

    private readonly string _text;

    internal Option<Held> Read { get; }

    public Seq<MaterialStep> Steps { get; }

    public Seq<string> Images { get; }

    private MaterialDesign(string text) => _text = text;

    private MaterialDesign(Held read)
        => (_text, Read, Steps, Images) = (MaterialLibrary.Text(NativeMethods.material_design_text_read(read.Native)), Some(read), Stepped(read.Native), Pictures(read.Native));

    // --- [READING]

    public static Fin<MaterialDesign> From(string value)
        => OperatingSystem.IsMacOS() ? MaterialLibrary.Default.RunSafe().Bind(library => library.Design(value)) : new MaterialDesign(value);

    public string To() => _text;

    internal static Fin<MaterialDesign> Of(MaterialLibrary library, string text) {
        using Pins pins = new();
        nint bytes = (nint)pins.Text(text);
        nuint size = (nuint)Encoding.UTF8.GetByteCount(text);
        return Made(library, (native, made, error) => NativeMethods.material_design_read(native, (sbyte*)bytes, size, made, error), text);
    }

    private static Fin<MaterialDesign> Made(MaterialLibrary library, Making call, object subject)
        => library.Called((native, error) => {
            material_design* made = null;
            return (call(native, &made, error), (nint)made);
        }, subject).Map(made => new MaterialDesign(new Held(library, made)));

    private static Seq<MaterialStep> Stepped(material_design* design) {
        ReadOnlySpan<material_node> nodes = MaterialLibrary.Nodes(NativeMethods.material_design_graph_read(design));
        List<MaterialStep> rows = new(nodes.Length);
        for (int index = 0; index < nodes.Length; index++)
            rows.AddRange(Step(nodes[index], MaterialLibrary.Text(NativeMethods.material_design_place_read(design, (nuint)index))).ToSeq());
        ILookup<string, MaterialStep> outer = rows.Where(static row => row.Place.Length > 0).ToLookup(static row => Outer(row.Place), StringComparer.Ordinal);
        return Under("");

        Seq<MaterialStep> Under(string place) => toSeq(outer[place]).Map(row => row with { With = Under(row.Place) }).Strict();

        static string Outer(string place) => place[..int.Max(place.LastIndexOf(".with[", StringComparison.Ordinal), 0)];
    }

    private static Option<MaterialStep> Step(material_node node, string place) {
        ImmutableArray<byte> controls = [.. new ReadOnlySpan<byte>(node.record, (int)node.size)];
        Seq<material_varying> varying = toSeq(new ReadOnlySpan<material_varying>(node.varying, (int)node.varying_count).ToArray());
        Option<string> standing = Optional(MaterialLibrary.Text(node.@base)).Filter(static name => name.Length > 0);
        Seq<(string Place, string Name)> stated = toSeq(new ReadOnlySpan<material_entry>(node.entries, (int)node.entry_count).ToArray())
            .Map(static entry => (MaterialLibrary.Text(entry.place), MaterialLibrary.Text(entry.name))).Strict();
        return MaterialListing.Current.Stage(MaterialLibrary.Text(node.stage)).Map(stage => new MaterialStep(place, stage, standing, controls, varying) is var step && stated.IsEmpty
            ? step with { Names = step.Standing.Map(static preset => preset.Names.ToFrozenDictionary(StringComparer.Ordinal)).IfNone(FrozenDictionary<string, string>.Empty) }
            : step with { Names = stated.ToFrozenDictionary(static row => row.Place, static row => row.Name, StringComparer.Ordinal) });
    }

    private static Seq<string> Pictures(material_design* design) {
        material_image* first = null;
        nuint count = NativeMethods.material_design_images_read(design, &first);
        return toSeq(new ReadOnlySpan<material_image>(first, (int)count).ToArray()).Map(static image => MaterialLibrary.Text(image.path)).Strict();
    }

    // --- [CONTROLS]

    public Option<string> Base(string place)
        => toSeq(place.Split(['.', '[', ']'], StringSplitOptions.RemoveEmptyEntries)).Fold(Optional(JsonNode.Parse(_text)), static (found, key) => found.Bind(node => (node, parseInt(key)) switch {
            (JsonObject held, _) => Optional(held[key]),
            (JsonArray rows, { IsSome: true } at) => toSeq(rows).At(at.IfNone(0)).Bind(Optional),
            _ => Option<JsonNode>.None,
        })).Bind(static node => Optional(node as JsonValue ?? (node as JsonObject)?["base"])).Bind(static name => name is JsonValue held && held.TryGetValue(out string? text) ? Some(text) : None);

    public Option<(MaterialStep Step, MaterialParameter Parameter)> Control(string place)
        => Steps.TraverseDepth().Choose(step => toSeq(step.Stage.Parameters).Find(parameter => string.Equals($"{step.Place}.{parameter.Path}", place, StringComparison.Ordinal))
            .Map(parameter => (step, parameter))).Head;

    public Arr<double> Standard(MaterialStep step, MaterialParameter parameter)
        => (toSeq(step.Stage.Parts).Filter(part => parameter.Path.StartsWith($"{part.Path}.", StringComparison.Ordinal)).OrderByDescending(static part => part.Path.Length).AsIterable().ToSeq()
                .Choose(part => from name in Base($"{step.Place}.{part.Path}")
                                from stage in MaterialListing.Current.Stage(part.Part)
                                from preset in stage.Preset(name)
                                from lanes in preset.Lanes(parameter.Path[(part.Path.Length + 1)..])
                                select lanes).Head
            || step.Standing.Bind(preset => preset.Lanes(parameter.Path))).IfNone(() => toArray(Enumerable.Repeat(0d, parameter.Lanes)));

    // --- [EDITING]

    public Fin<MaterialDesign> Edit(string place, JsonNode? value)
        => Read.ToFin(Fault.Of(MetalReason.Missing, nameof(MaterialLibrary))).Bind(held => {
            using Pins pins = new();
            nint at = (nint)pins.Text(place);
            nint next = Optional(value).Map(node => (nint)pins.Text(node.ToJsonString())).IfNone(0);
            return MaterialLibrary.Held(held, () => Made(held.Library, (_, made, error) => NativeMethods.material_design_edit(held.Native, (sbyte*)at, (sbyte*)next, made, error), place));
        });

    // --- [EQUALITY]

    public bool Equals([NotNullWhen(true)] MaterialDesign? other) => string.Equals(_text, other?._text, StringComparison.Ordinal);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is MaterialDesign other && Equals(other);

    public override int GetHashCode() => _text.GetHashCode(StringComparison.Ordinal);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialSteps {
    extension(Seq<MaterialStep> steps) {
        internal Seq<MaterialStep> TraverseDepth() => steps.Bind(static step => step.Cons(step.With.TraverseDepth()));
    }
}
