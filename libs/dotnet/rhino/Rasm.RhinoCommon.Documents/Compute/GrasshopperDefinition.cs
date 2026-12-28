using System.Text.Json;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GrasshopperDataFormat {
    Resthopper = 0,
    Grasshopper = 1,
}

public readonly union DefinitionSource(ReadOnlyMemory<byte>, string);

public sealed record GrasshopperDefinition(DefinitionSource Source, Option<string> FileName = default) {
    public Option<string> CacheKey { get; init; }

    internal Fin<Unit> Validated
        => Fault.Unless(Source switch {
            ReadOnlyMemory<byte> bytes => !bytes.IsEmpty,
            string pointer => !string.IsNullOrWhiteSpace(pointer),
            null => false,
        }, RhinoReason.Invalid, this);
}

public readonly union DefinitionInputs(Map<string, GrasshopperTree<object>>, GrasshopperArchive);

public sealed record DefinitionInputPort(
    string Name,
    string Nickname,
    string ParamType,
    Option<string> Description,
    int AtLeast,
    int AtMost,
    bool TreeAccess,
    Option<JsonElement> Default,
    Option<JsonElement> Minimum,
    Option<JsonElement> Maximum) {
    internal Fin<GrasshopperTree<GrasshopperItem>> Encoded(GrasshopperTree<object> tree, Option<int> rhinoVersion) {
        return (Minimum.Traverse(Bound).As(), Maximum.Traverse(Bound).As()).Apply(static (min, max) => (Min: min, Max: max)).As()
            .Bind(bounds => tree.Traverse((path, index, value) => Item(value, bounds.Min, bounds.Max).MapFail(error => Fault.Of(
                error.Faults<RhinoReason>().Head.Bind(static fault => fault.Reason).IfNone(RhinoReason.Unwritable), (Input: Name, path), index, error))));

        Fin<GrasshopperItem> Item(object value, Option<double> min, Option<double> max)
            => from item in GrasshopperItem.Of(value, rhinoVersion)
               from within in (min || max).IsNone ? unit : item.Read<double>().Bind(number =>
                   Fault.Unless(min.ForAll(bound => number >= bound) && max.ForAll(bound => number <= bound), RhinoReason.OutOfRange, (number, min, max)))
               select item;

        Fin<double> Bound(JsonElement node)
            => node.ValueKind is JsonValueKind.Number && node.TryGetDouble(out double number) && double.IsFinite(number)
                ? number
                : Fault.Of(RhinoReason.Invalid, (Name, node));
    }
}

public sealed record DefinitionOutputPort(string Name, string Nickname, string ParamType);

public sealed record DefinitionContract(
    Option<string> Description,
    Option<string> FileName,
    Option<string> CacheKey,
    Option<string> Icon,
    Seq<DefinitionInputPort> Inputs,
    Seq<DefinitionOutputPort> Outputs,
    Seq<GrasshopperDataFormat> SupportedDataFormats,
    Seq<string> Warnings,
    Seq<string> Errors) {
    public GrasshopperDataFormat PreferredFormat
        => SupportedDataFormats.Exists(static format => format is GrasshopperDataFormat.Grasshopper) ? GrasshopperDataFormat.Grasshopper : GrasshopperDataFormat.Resthopper;

    public Fin<Map<string, GrasshopperTree<GrasshopperItem>>> Encode(Map<string, GrasshopperTree<object>> inputs, Option<int> rhinoVersion = default)
        => (Calls.Each(Inputs.Filter(static port => port is { AtLeast: > 0, Default.IsNone: true }),
                    (port, _) => Fault.Unless(inputs.ContainsKey(port.Name), RhinoReason.Missing, port.Name)),
                Calls.Each(toSeq(inputs.Pairs), (input, _) => Inputs.Find(port => string.Equals(port.Name, input.Key, StringComparison.Ordinal))
                    .ToFin(Fault.Of(RhinoReason.Unknown, input.Key))
                    .Bind(port => port.Encoded(input.Value, rhinoVersion).Map(tree => (input.Key, tree)))))
            .Apply(static (_, encoded) => toMap(encoded))
            .As();
}

public sealed record SolveContext(UnitSystem Units, Tolerances Tolerances) {
    public Option<int> DataVersion { get; init; }

    public Option<GrasshopperDataFormat> DataFormat { get; init; }

    public Option<bool> CacheSolve { get; init; }

    public Option<int> RecursionLevel { get; init; }

    internal Fin<Unit> Validated
        => (Fault.Unless(Units is not UnitSystem.Unset and not UnitSystem.CustomUnits && Enum.IsDefined(Units), RhinoReason.Unsupported, Units),
                DataVersion.Traverse(static version => Fault.Unless(version >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, version)).As(),
                DataFormat.Traverse(static format => Conversions.Known(format)).As(),
                RecursionLevel.Traverse(static level => Fault.Unless(level >= 0, RhinoReason.OutOfRange, level)).As())
            .Apply(static (_, _, _, _) => unit)
            .As();
}

public sealed record DefinitionResult(
    Map<string, GrasshopperTree<GrasshopperItem>> Outputs,
    Option<GrasshopperArchive> NativeArchive,
    Option<string> CacheKey,
    Option<UnitSystem> ReportedUnits,
    Option<GrasshopperDataFormat> ReportedFormat,
    Seq<string> Warnings,
    Seq<string> Errors,
    Option<ComputeTimings> Timings) {
    public Fin<DefinitionResult> Succeeded => Errors.IsEmpty ? this : Fault.Of(RhinoReason.Raised, Errors);

    public Fin<GrasshopperTree<T>> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(static tree => tree.Read<T>());
}
