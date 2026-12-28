using Rasm.Materials.Maps;

namespace Rasm.Materials.Metal;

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
