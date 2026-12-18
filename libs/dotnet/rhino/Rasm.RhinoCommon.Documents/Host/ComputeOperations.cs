using System.Text.Json;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ReturnProjection {
    private ReturnProjection(string typeName, Seq<string> properties) => (TypeName, Properties) = (typeName, properties);

    public string TypeName { get; }

    public Seq<string> Properties { get; }

    public (string Key, string Value) Query => ($"return.{TypeName}", string.Join(',', Properties));

    public static Fin<ReturnProjection> From(string typeName, params Seq<string> properties)
        => from named in Fault.Unless(!string.IsNullOrWhiteSpace(typeName), RhinoReason.Unqualified, typeName)
           from present in Fault.Unless(!properties.IsEmpty, RhinoReason.Invalid, typeName)
           from valid in Calls.Each(properties, static (property, index) => Fault.Unless(!string.IsNullOrWhiteSpace(property) && !property.Contains(',', StringComparison.Ordinal), RhinoReason.Unqualified, property, index))
           from unique in Conversions.Unique(properties.Strict(), static property => property, StringComparer.Ordinal)
           select new ReturnProjection(typeName, unique);
}

public sealed record GeometryCall {
    private GeometryCall(string route, Seq<Seq<JsonElement>> rows, Option<ReturnProjection> projection) => (Route, Rows, Projection) = (route, rows, projection);

    public string Route { get; }

    public Seq<Seq<JsonElement>> Rows { get; }

    public Option<ReturnProjection> Projection { get; }

    public static Fin<GeometryCall> Of(string route, Seq<JsonElement> arguments, Option<ReturnProjection> projection = default) => From(route, [arguments], projection);

    public static Fin<GeometryCall> From(string route, Seq<Seq<JsonElement>> rows, Option<ReturnProjection> projection = default)
        => from routed in Routed(route)
           from present in Fault.Unless(!rows.IsEmpty, RhinoReason.Invalid, routed)
           select new GeometryCall(routed, rows.Map(static row => row.Strict()).Strict(), projection);

    internal static Fin<string> Routed(string route)
        => route.Trim().Trim('/') switch {
            { Length: > 0 } trimmed when !trimmed.AsSpan().ContainsAny('?', '#') && Uri.TryCreate(trimmed, UriKind.Relative, out _) => trimmed,
            _ => Fault.Of(RhinoReason.Unqualified, route),
        };
}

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

    public Fin<Unit> ValidateInputs(Map<string, GrasshopperTree<GrasshopperItem>> inputs)
        => (Calls.Each(toSeq(inputs.Keys), (name, _) => Fault.Unless(Inputs.Exists(port => string.Equals(port.Name, name, StringComparison.Ordinal)), RhinoReason.Unknown, name)),
                Calls.Each(Inputs, (port, _) => Fault.Unless(port.AtLeast is 0 || port.Default.IsSome || inputs.ContainsKey(port.Name), RhinoReason.Missing, port.Name)))
            .Apply(static (_, _) => unit)
            .As();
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

public sealed record ScriptEvaluationRequest {
    private ScriptEvaluationRequest(ScriptLanguage language, string script, Map<string, JsonElement> inputs, Seq<string> outputs, Option<int> dataVersion)
        => (Language, Script, Inputs, Outputs, DataVersion) = (language, script, inputs, outputs, dataVersion);

    public ScriptLanguage Language { get; }

    public string Script { get; }

    public Map<string, JsonElement> Inputs { get; }

    public Seq<string> Outputs { get; }

    public Option<int> DataVersion { get; }

    public static Fin<ScriptEvaluationRequest> From(
        ScriptLanguage language, string script, Map<string, JsonElement> inputs = default, Seq<string> outputs = default, Option<int> dataVersion = default)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(script), RhinoReason.Invalid, language),
                dataVersion.Traverse(static version => Fault.Unless(version >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, version)).As())
            .Apply((_, _) => new ScriptEvaluationRequest(language, script, inputs, outputs.Strict(), dataVersion))
            .As();
}

public sealed record ScriptEvaluationResult(ScriptLanguage Language, Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(ComputeJson.Deserialize<T>);
}

public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);

public closed record ChildPoolAction {
    public sealed record Fill : ChildPoolAction;

    public sealed record Launch(Option<int> Port = default) : ChildPoolAction;

    public sealed record Shutdown(Option<int> Port = default) : ChildPoolAction;

    public sealed record Recycle(Option<int> Port = default) : ChildPoolAction;

    internal (string Path, Option<int> Port) Route
        => this switch {
            Fill => ("launch-children", None),
            Launch { Port: var port } => ("launch-child", port),
            Shutdown { Port: var port } => ("shutdown-children", port),
            Recycle { Port: var port } => ("recycle-children", port),
        };
}

public sealed record ChildPoolResult(Seq<int> Shutdown, Seq<int> Spawned, Option<int> Active);

public sealed record LocalHostInfo(Version Version, int ExeVersion, int SdkVersion, bool IsHeadless, bool IsBatchMode, bool IsUnattended);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeadlessHost {
    public static IO<Option<LocalHostInfo>> Current
        => IO.lift(static () => HostUtils.RunningInRhino
            ? Some(new LocalHostInfo(RhinoApp.Version, RhinoApp.ExeVersion, RhinoApp.SdkVersion, RhinoApp.IsRunningHeadless, RhinoApp.IsRunningBatchMode, RhinoApp.IsRunningUnattended))
            : None);

    public static IO<Unit> RegisterEndpoint(string prefix, Type operations)
        => IO.lift(() => (GeometryCall.Routed(prefix),
                    Fault.Unless(operations is { IsPublic: true, IsInterface: false, IsEnum: false, ContainsGenericParameters: false }, RhinoReason.Invalid, operations))
                .Apply(static (routed, _) => routed)
                .As())
            .Bind(routed => IO.lift(() => HostUtils.RegisterComputeEndpoint(routed, operations)));

    public static IO<Seq<(string Prefix, Type Operations)>> CustomEndpoints
        => IO.lift(static () => Conversions.Rows(HostUtils.GetCustomComputeEndpoints()).Map(static entry => (entry.Item1, entry.Item2)).Strict());
}
