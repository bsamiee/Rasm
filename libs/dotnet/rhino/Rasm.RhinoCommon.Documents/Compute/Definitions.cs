using Rasm.RhinoCommon.Documents.Grasshopper;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.FileIO;
using System.Text.Json;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [MODELS] ----------------------------------------------------------------------------

public closed record DefinitionSource {
    public sealed record Inline(ReadOnlyMemory<byte> Bytes, Option<string> FileName = default) : DefinitionSource;

    public sealed record Pointer(string Target, Option<string> FileName = default) : DefinitionSource;

    public sealed record Cached(string CacheKey, ReadOnlyMemory<byte> FallbackBytes, Option<string> FileName = default) : DefinitionSource;

    public Option<string> DeclaredFileName
        => this switch {
            Inline { FileName: var fileName } => fileName,
            Pointer { FileName: var fileName } => fileName,
            Cached { FileName: var fileName } => fileName,
        };

    public Fin<DefinitionSource> Validated()
        => this switch {
            Inline { Bytes.IsEmpty: false } inline => inline,
            Pointer { Target: var target } pointer when !string.IsNullOrWhiteSpace(target) => pointer,
            Cached { CacheKey: var key, FallbackBytes.IsEmpty: false } cached when !string.IsNullOrWhiteSpace(key) => cached,
            Inline or Pointer or Cached => Fault.Of(RhinoReason.Invalid, this),
        };
}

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
    Option<JsonElement> Maximum);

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

    public Fin<Unit> ValidateInputs(Map<string, GrasshopperTree<GrasshopperItem>> inputs) {
        HashSet<string> known = toHashSet(Inputs.Map(static port => port.Name));
        return (Calls.Each(toSeq(inputs.Keys), (name, _) => Fault.Unless(known.Contains(name), RhinoReason.Unknown, name)),
                Calls.Each(Inputs, Port)).Apply(static (_, _) => unit).As();

        Fin<Unit> Port(DefinitionInputPort port, int index)
            => inputs.Find(port.Name).Match(
                Some: tree => port.Minimum.IsNone && port.Maximum.IsNone ? unit : Bounded(port, tree),
                None: () => Fault.Unless(port.AtLeast <= 0 || port.Default.IsSome, RhinoReason.Missing, port.Name, index));

        static Fin<Unit> Bounded(DefinitionInputPort port, GrasshopperTree<GrasshopperItem> tree) {
            return (port.Minimum.Traverse(Bound).As(), port.Maximum.Traverse(Bound).As()).Apply(static (min, max) => (Min: min, Max: max)).As().Bind(Applied);

            Fin<Unit> Applied((Option<double> Min, Option<double> Max) bounds)
                => tree.Traverse((path, index, item) => Checked(bounds, path, index, item)).Map(static _ => unit);

            Fin<Unit> Checked((Option<double> Min, Option<double> Max) bounds, GrasshopperPath path, int index, GrasshopperItem item)
                => GrasshopperCodecs.Number.Decode(item.Data).Bind(value => Fault.Unless(
                    bounds.Min.ForAll(min => value >= min) && bounds.Max.ForAll(max => value <= max),
                    RhinoReason.OutOfRange, (port.Name, Path: path, Value: value, bounds.Min, bounds.Max), index));
        }

        static Fin<double> Bound(JsonElement node)
            => node.ValueKind is JsonValueKind.Number && node.TryGetDouble(out double number) && double.IsFinite(number)
                ? number
                : Fault.Of(RhinoReason.Invalid, node);
    }
}

public sealed record SolveContext {
    private SolveContext(UnitSystem units, Tolerances tolerances) => (Units, Tolerances) = (units, tolerances);

    public UnitSystem Units { get; }

    public Tolerances Tolerances { get; }

    public Option<int> DataVersion { get; private init; }

    public Option<GrasshopperDataFormat> DataFormat { get; private init; }

    public Option<bool> CacheSolve { get; private init; }

    public Option<int> RecursionLevel { get; private init; }

    public double AngleToleranceDegrees => double.RadiansToDegrees(Tolerances.Angle);

    public static Fin<SolveContext> From(
        DocumentUnits units,
        Option<int> dataVersion = default,
        Option<GrasshopperDataFormat> dataFormat = default,
        Option<bool> cacheSolve = default,
        Option<int> recursionLevel = default)
        => From(units.Length, units.Tolerances, dataVersion, dataFormat, cacheSolve, recursionLevel);

    public static Fin<SolveContext> From(
        LengthUnit unit,
        Tolerances tolerances,
        Option<int> dataVersion = default,
        Option<GrasshopperDataFormat> dataFormat = default,
        Option<bool> cacheSolve = default,
        Option<int> recursionLevel = default)
        => unit.IsKnownUnitSystem(out UnitSystem system)
            ? From(system, tolerances, dataVersion, dataFormat, cacheSolve, recursionLevel)
            : Fault.Of(RhinoReason.Unsupported, unit);

    public static Fin<SolveContext> From(
        UnitSystem units,
        Tolerances tolerances,
        Option<int> dataVersion = default,
        Option<GrasshopperDataFormat> dataFormat = default,
        Option<bool> cacheSolve = default,
        Option<int> recursionLevel = default)
        => (Fault.Unless(units is not UnitSystem.Unset and not UnitSystem.CustomUnits && Enum.IsDefined(units), RhinoReason.Unsupported, units),
                dataVersion.Traverse(static version => Fault.Unless(version >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, version)).As(),
                dataFormat.Traverse(static format => Conversions.Known(format)).As(),
                recursionLevel.Traverse(static level => Fault.Unless(level >= 0, RhinoReason.OutOfRange, level)).As())
            .Apply((_, _, _, _) => new SolveContext(units, tolerances) {
                DataVersion = dataVersion,
                DataFormat = dataFormat,
                CacheSolve = cacheSolve,
                RecursionLevel = recursionLevel,
            })
            .As();
}

public sealed record DefinitionSolveRequest(DefinitionSource Source, SolveContext Context, Map<string, GrasshopperTree<GrasshopperItem>> Inputs) {
    public Option<GrasshopperArchive> NativeInputs { get; init; }

    public Option<DefinitionContract> Contract { get; init; }

    internal Option<GrasshopperDataFormat> Format => Context.DataFormat || NativeInputs.Map(static _ => GrasshopperDataFormat.Grasshopper);

    internal Fin<Unit> ValidateInputs()
        => Format.ToNullable() switch {
            { } format when Contract.Exists(contract => !contract.SupportedDataFormats.Exists(supported => supported == format)) => Fault.Of(RhinoReason.Unsupported, format),
            GrasshopperDataFormat.Grasshopper when !Inputs.IsEmpty => Fault.Of(RhinoReason.Mismatched, nameof(Inputs)),
            GrasshopperDataFormat.Resthopper when NativeInputs.IsSome => Fault.Of(RhinoReason.Mismatched, nameof(NativeInputs)),
            _ when NativeInputs.IsSome => unit,
            _ => Contract.Traverse(contract => contract.ValidateInputs(Inputs)).As().Map(static _ => unit),
        };
}

public sealed record DefinitionSolveResult(
    Map<string, GrasshopperTree<GrasshopperItem>> Outputs,
    Option<GrasshopperArchive> NativeArchive,
    Option<string> CacheKey,
    Option<UnitSystem> ReportedUnits,
    SolveContext RequestedContext,
    Option<GrasshopperDataFormat> ReportedFormat,
    Seq<string> Warnings,
    Seq<string> Errors,
    Option<ComputeTimings> Timings) {
    public Fin<DefinitionSolveResult> Succeeded => Errors.IsEmpty ? this : Fault.Of(RhinoReason.Raised, Errors);

    public Fin<GrasshopperTree<T>> Output<T>(string name, GrasshopperCodec<T> codec) where T : notnull
        => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(tree => GrasshopperCodecs.DecodeTree(tree, codec));
}
