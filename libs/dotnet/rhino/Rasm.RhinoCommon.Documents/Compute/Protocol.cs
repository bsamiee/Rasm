using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rhino;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Grasshopper;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

[JsonConverter(typeof(JsonStringEnumConverter<RuntimeState>))]
internal enum RuntimeState {
    Ready,
    Unavailable,
}

[JsonConverter(typeof(JsonStringEnumConverter<ScriptFault>))]
internal enum ScriptFault {
    ScriptingDisabled,
    BadRequest,
    ScriptRuntimeUnavailable,
    ScriptRuntimeBindingError,
    ScriptError,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TreeWire(
    [property: JsonPropertyName(nameof(TreeWire.ParamName))] string ParamName,
    [property: JsonPropertyName(nameof(TreeWire.InnerTree))] Dictionary<GrasshopperPath, GrasshopperItem?[]> InnerTree) {
    public static TreeWire Of(string name, GrasshopperTree<GrasshopperItem> tree)
        => new(name, tree.Branches.AsEnumerable().ToDictionary(static branch => branch.Key, static branch => branch.Value.Map(static slot => slot.ValueUnsafe()).ToArray()));

    public Fin<(string Name, GrasshopperTree<GrasshopperItem> Tree)> Decoded
        => GrasshopperTree.OfBranches(toSeq(InnerTree).Map(static branch => (branch.Key, toSeq(branch.Value).Map(static slot => Optional(slot)))))
            .Map(tree => (ParamName, tree));
}

internal sealed record NativeWire([property: JsonPropertyName(nameof(NativeWire.Data))] string? Data = null);

internal sealed record SolveWire(
    [property: JsonPropertyName("absolutetolerance")] double? AbsoluteTolerance = null,
    [property: JsonPropertyName("angletolerance")] double? AngleTolerance = null,
    [property: JsonPropertyName("modelunits")] string? ModelUnits = null,
    [property: JsonPropertyName("dataversion")] int? DataVersion = null,
    [property: JsonPropertyName("dataformat")] GrasshopperDataFormat? DataFormat = null,
    string? Algo = null,
    string? Pointer = null,
    [property: JsonPropertyName("filename")] string? FileName = null,
    [property: JsonPropertyName("cachesolve")] bool? CacheSolve = null,
    [property: JsonPropertyName("recursionlevel")] int? RecursionLevel = null,
    TreeWire[]? Values = null,
    [property: JsonPropertyName("values-grasshopper")] NativeWire? Native = null,
    string[]? Warnings = null,
    string[]? Errors = null) {
    public static SolveWire Source(DefinitionSource source)
        => source switch {
            DefinitionSource.Inline { Bytes: var bytes } => new(Algo: Convert.ToBase64String(bytes.Span), FileName: source.DeclaredFileName.ValueUnsafe()),
            DefinitionSource.Pointer { Target: var target } => new(Pointer: target, FileName: source.DeclaredFileName.ValueUnsafe()),
            DefinitionSource.Cached { CacheKey: var key } => new(Pointer: key, FileName: source.DeclaredFileName.ValueUnsafe()),
        };

    public static SolveWire Solve(DefinitionSolveRequest request, DefinitionSource source)
        => Source(source) with {
            AbsoluteTolerance = request.Context.Tolerances.Absolute,
            AngleTolerance = request.Context.AngleToleranceDegrees,
            ModelUnits = request.Context.Units.ToString(),
            DataVersion = request.Context.DataVersion.ToNullable(),
            DataFormat = request.Format.ToNullable(),
            CacheSolve = request.Context.CacheSolve.ToNullable(),
            RecursionLevel = request.Context.RecursionLevel.ToNullable(),
            Values = [.. request.Inputs.AsEnumerable().Select(static input => TreeWire.Of(input.Key, input.Value))],
            Native = request.NativeInputs.Map(static archive => new NativeWire(archive.ToBase64())).ValueUnsafe(),
        };

    public Fin<DefinitionSolveResult> Decoded(SolveContext requested, Option<ComputeTimings> timings)
        => (Calls.Each(toSeq(Values ?? []), static (tree, _) => tree.Decoded).Bind(static trees => Conversions.Unique(trees, static tree => tree.Name, StringComparer.Ordinal)),
                Conversions.Present(Native?.Data).Traverse(GrasshopperArchive.FromBase64).As())
            .Apply((trees, native) => new DefinitionSolveResult(
                toMap(trees),
                native,
                Conversions.Present(Pointer),
                Conversions.Present(ModelUnits).Bind(static units => Enum.TryParse(units, ignoreCase: true, out UnitSystem parsed) && Enum.IsDefined(parsed) ? Some(parsed) : None),
                requested,
                Optional(DataFormat).Bind(static format => Conversions.Known(format).ToOption()),
                toSeq(Warnings ?? []),
                toSeq(Errors ?? []),
                timings))
            .As();
}

internal sealed record InputWire(
    string Name,
    string ParamType,
    string? Nickname = null,
    string? Description = null,
    int AtLeast = 1,
    int AtMost = int.MaxValue,
    bool TreeAccess = false,
    JsonElement? Default = null,
    JsonElement? Minimum = null,
    JsonElement? Maximum = null);

internal sealed record OutputWire(string Name, string ParamType, string? Nickname = null);

internal sealed record IoWire(
    string? Description = null,
    string? FileName = null,
    string? CacheKey = null,
    string? Icon = null,
    InputWire[]? Inputs = null,
    OutputWire[]? Outputs = null,
    GrasshopperDataFormat[]? SupportedDataFormats = null,
    string[]? Warnings = null,
    string[]? Errors = null) {
    public DefinitionContract Decoded
        => new(
            Conversions.Present(Description),
            Conversions.Present(FileName),
            Conversions.Present(CacheKey),
            Conversions.Present(Icon),
            toSeq(Inputs ?? []).Map(static port => new DefinitionInputPort(
                port.Name,
                port.Nickname ?? port.Name,
                port.ParamType,
                Conversions.Present(port.Description),
                port.AtLeast,
                port.AtMost,
                port.TreeAccess,
                Optional(port.Default),
                Optional(port.Minimum),
                Optional(port.Maximum))),
            toSeq(Outputs ?? []).Map(static port => new DefinitionOutputPort(port.Name, port.Nickname ?? port.Name, port.ParamType)),
            toSeq(SupportedDataFormats ?? []).Choose(static format => Conversions.Known(format).ToOption()) switch {
                { IsEmpty: true } => Seq(GrasshopperDataFormat.Resthopper),
                var formats => formats,
            },
            toSeq(Warnings ?? []),
            toSeq(Errors ?? []));
}

internal sealed record VersionWire(Version Rhino, Version Compute, [property: JsonPropertyName("git_sha")] string? Commit = null) {
    public ComputeVersion Decoded => new(Rhino, Compute, Conversions.Present(Commit));
}

internal sealed record LanguageWire(string Name, bool? Started = null);

internal sealed record LanguagesWire(bool Enabled, RuntimeState? Runtime = null, string? DisabledReason = null, string? RuntimeError = null, LanguageWire[]? Languages = null) {
    public ScriptRuntime Decoded
        => (Enabled, Runtime) switch {
            (false, _) => new ScriptRuntime.Disabled(Conversions.Present(DisabledReason)),
            (true, RuntimeState.Ready) => new ScriptRuntime.Ready(toHashMap(toSeq(Languages ?? [])
                .Choose(static language => ScriptLanguage.TryGet(language.Name, out ScriptLanguage? known) ? Some((known, language.Started ?? false)) : None))),
            (true, RuntimeState.Unavailable or null) => new ScriptRuntime.Unavailable(Conversions.Present(RuntimeError)),
        };
}

internal sealed record ScriptWire(string Language, string Script, Dictionary<string, JsonElement>? Inputs = null, string[]? Outputs = null, int? DataVersion = null) {
    public static ScriptWire Of(ScriptEvaluationRequest request)
        => new(
            request.Language.Key,
            request.Script,
            request.Inputs.IsEmpty ? null : request.Inputs.AsEnumerable().ToDictionary(static input => input.Key, static input => input.Value, StringComparer.Ordinal),
            request.Outputs.IsEmpty ? null : [.. request.Outputs],
            request.DataVersion.ToNullable());
}

internal sealed record ScriptReplyWire(Dictionary<string, JsonElement>? Outputs = null, string? Stdout = null, string? Stderr = null, double? ElapsedMs = null) {
    public ScriptEvaluationResult Decoded(ScriptLanguage language)
        => new(
            language,
            toMap(Outputs?.Select(static output => (output.Key, output.Value)) ?? []),
            Optional(Stdout),
            Optional(Stderr),
            Optional(ElapsedMs).Filter(static span => span is >= 0d and < double.PositiveInfinity).Map(static span => NodaTime.Duration.FromMilliseconds(span)));
}

internal sealed record ScriptFaultWire(
    ScriptFault Error, string? Message = null, string? Type = null, string? Traceback = null, string? Stdout = null, string? Stderr = null) {
    public Fin<T> Decoded<T>(ScriptLanguage language)
        => Error switch {
            ScriptFault.ScriptingDisabled => Fault.Of(RhinoReason.Unsupported, (language, Message)),
            ScriptFault.BadRequest => Fault.Of(RhinoReason.Invalid, (language, Message)),
            ScriptFault.ScriptRuntimeUnavailable => Fault.Of(RhinoReason.Unavailable, (language, Message)),
            ScriptFault.ScriptRuntimeBindingError => Fault.Of(RhinoReason.Failed, (language, Message)),
            ScriptFault.ScriptError => Fault.Of(RhinoReason.Raised, new ScriptFailure(
                Conversions.Present(Type), Conversions.Present(Message), Conversions.Present(Traceback), Optional(Stdout), Optional(Stderr))),
        };
}

internal sealed record PoolWire(int[]? Shutdown = null, int[]? Spawned = null, int? Active = null) {
    public ChildPoolResult Decoded => new(toSeq(Shutdown ?? []), toSeq(Spawned ?? []), Optional(Active));
}

internal sealed record PurgeWire(long Purged);

// --- [COMPOSITION] ---------------------------------------------------------------------

[JsonSourceGenerationOptions(
    PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    PropertyNameCaseInsensitive = true,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    RespectNullableAnnotations = true,
    RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(SolveWire))]
[JsonSerializable(typeof(IoWire))]
[JsonSerializable(typeof(VersionWire))]
[JsonSerializable(typeof(LanguagesWire))]
[JsonSerializable(typeof(ScriptWire))]
[JsonSerializable(typeof(ScriptReplyWire))]
[JsonSerializable(typeof(ScriptFaultWire))]
[JsonSerializable(typeof(PoolWire))]
[JsonSerializable(typeof(PurgeWire))]
[JsonSerializable(typeof(Dictionary<string, string>))]
[JsonSerializable(typeof(DateTimeOffset))]
[JsonSerializable(typeof(JsonElement))]
[JsonSerializable(typeof(JsonElement[]))]
[JsonSerializable(typeof(JsonElement[][]))]
internal sealed partial class ComputeWire : JsonSerializerContext;
