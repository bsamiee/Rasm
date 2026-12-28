using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;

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
    public static SolveWire Of(GrasshopperDefinition definition, DefinitionSource source)
        => source switch {
            ReadOnlyMemory<byte> bytes => new(Algo: Convert.ToBase64String(bytes.Span), FileName: definition.FileName.ValueUnsafe()),
            string pointer => new(Pointer: pointer, FileName: definition.FileName.ValueUnsafe()),
            null => new(FileName: definition.FileName.ValueUnsafe()),
        };

    public Fin<SolveWire> Solving(SolveContext context, DefinitionContract contract, DefinitionInputs inputs) {
        SolveWire solving = this with {
            AbsoluteTolerance = context.Tolerances.Absolute,
            AngleTolerance = double.RadiansToDegrees(context.Tolerances.Angle),
            ModelUnits = context.Units.ToString(),
            DataVersion = context.DataVersion.ToNullable(),
            DataFormat = context.DataFormat.ToNullable(),
            CacheSolve = context.CacheSolve.ToNullable(),
            RecursionLevel = context.RecursionLevel.ToNullable(),
        };
        return (inputs switch {
            GrasshopperArchive archive => Fault.Unless(context.DataFormat.ForAll(static format => format is GrasshopperDataFormat.Grasshopper), RhinoReason.Mismatched, context.DataFormat)
                .Map(_ => solving with { DataFormat = GrasshopperDataFormat.Grasshopper, Native = new NativeWire(archive.ToBase64()) }),
            Map<string, GrasshopperTree<object>> values => Encoded(values),
            null => Encoded([]),
        }).Bind(wire => Fault.Unless(wire.DataFormat is not { } format || contract.SupportedDataFormats.Exists(supported => supported == format), RhinoReason.Unsupported, wire.DataFormat)
            .Map(_ => wire));

        Fin<SolveWire> Encoded(Map<string, GrasshopperTree<object>> values)
            => from format in Fault.Unless(values.IsEmpty || solving.DataFormat is not GrasshopperDataFormat.Grasshopper, RhinoReason.Mismatched, nameof(DefinitionInputs))
               from trees in contract.Encode(values, context.DataVersion)
               select solving with { Values = [.. trees.AsEnumerable().Select(static input => TreeWire.Of(input.Key, input.Value))] };
    }

    public Fin<DefinitionResult> Decoded(Option<ComputeTimings> timings)
        => (Calls.Each(toSeq(Values ?? []), static (tree, _) => tree.Decoded).Bind(static trees => Conversions.Unique(trees, static tree => tree.Name, StringComparer.Ordinal)),
                Conversions.Present(Native?.Data).Traverse(GrasshopperArchive.FromBase64).As())
            .Apply((trees, native) => new DefinitionResult(
                toMap(trees),
                native,
                Conversions.Present(Pointer),
                Conversions.Present(ModelUnits).Bind(static units => Enum.TryParse(units, ignoreCase: true, out UnitSystem parsed) && Enum.IsDefined(parsed) ? Some(parsed) : None),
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
            (true, RuntimeState.Ready) => new(Enabled: true, toHashMap(toSeq(Languages ?? [])
                .Choose(static language => ScriptLanguage.TryGet(language.Name, out ScriptLanguage? known) ? Some((known, language.Started ?? false)) : None))),
            (true, RuntimeState.Unavailable or null) => new(Enabled: true, [], Conversions.Present(RuntimeError)),
            (false, _) => new(Enabled: false, [], Conversions.Present(DisabledReason)),
        };
}

internal sealed record ScriptWire(string Language, string Script, Dictionary<string, JsonElement>? Inputs = null, string[]? Outputs = null, int? DataVersion = null) {
    public static Fin<ScriptWire> Of(ScriptCall call)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(call.Script), RhinoReason.Invalid, call.Language),
                call.DataVersion.Traverse(static version => Fault.Unless(version >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, version)).As(),
                Calls.Each(toSeq(call.Inputs.Pairs), static (input, index) => ComputeJson.Element(input.Value).Map(value => (input.Key, Value: value))
                    .MapFail(error => Fault.Of(RhinoReason.Unwritable, input.Key, index, error))))
            .Apply((_, _, inputs) => new ScriptWire(
                call.Language.Key,
                call.Script,
                inputs.IsEmpty ? null : inputs.AsEnumerable().ToDictionary(static input => input.Key, static input => input.Value, StringComparer.Ordinal),
                call.Outputs.IsEmpty ? null : [.. call.Outputs],
                call.DataVersion.ToNullable()))
            .As();
}

internal sealed record ScriptReplyWire(Dictionary<string, JsonElement>? Outputs = null, string? Stdout = null, string? Stderr = null, double? ElapsedMs = null) {
    public ScriptResult Decoded
        => new(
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
