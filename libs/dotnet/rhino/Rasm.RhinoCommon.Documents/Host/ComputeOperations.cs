using System.Buffers;
using System.Globalization;
using System.Text.Json;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class ReturnProjection : IEquatable<ReturnProjection> {
    private static readonly SearchValues<char> s_disallowed = SearchValues.Create("=&?/# \t\r\n");

    private ReturnProjection(string typeName, Seq<string> properties) => (TypeName, Properties) = (typeName, properties);

    public string TypeName { get; }

    public Seq<string> Properties { get; }

    public string QueryKey => $"return.{TypeName}";

    public string QueryValue => string.Join(',', Properties);

    public static Fin<ReturnProjection> From(string typeName, params Seq<string> properties) {
        Seq<string> strict = properties.Strict();
        return from validType in Fault.Unless(typeName.Length > 0 && !typeName.AsSpan().ContainsAny(s_disallowed), RhinoReason.Unqualified, typeName)
               from nonEmpty in Fault.Unless(!strict.IsEmpty, RhinoReason.Invalid, strict)
               from validProperties in Calls.Each(strict, static (property, index) =>
                   Fault.Unless(property.Length > 0 && !property.AsSpan().ContainsAny(s_disallowed) && !property.Contains(',', StringComparison.Ordinal),
                       RhinoReason.Unqualified, property, index))
               from unique in Conversions.Unique(strict, identity, StringComparer.Ordinal)
               select new ReturnProjection(typeName, unique);
    }

    public bool Equals(ReturnProjection? other) => other is not null && string.Equals(TypeName, other.TypeName, StringComparison.Ordinal) && Properties.Equals(other.Properties);

    public override bool Equals(object? obj) => obj is ReturnProjection other && Equals(other);

    public override int GetHashCode() => HashCode.Combine(StringComparer.Ordinal.GetHashCode(TypeName), Properties);
}

public sealed record GeometryCall {
    private GeometryCall(string route, Seq<JsonElement> arguments) => (Route, Arguments) = (route, arguments);

    public string Route { get; }

    public Seq<JsonElement> Arguments { get; }

    public Option<ReturnProjection> Projection { get; init; }

    public Option<RequestIdentity> Identity { get; init; }

    public static Fin<GeometryCall> From(
        string route, Seq<JsonElement> arguments, Option<ReturnProjection> projection = default, Option<RequestIdentity> identity = default)
        => NormalizedRoute(route).Map(normalized => new GeometryCall(normalized, arguments.Strict()) {
            Projection = projection,
            Identity = identity,
        });

    internal static Fin<string> NormalizedRoute(string route) {
        string trimmed = route.Trim().TrimStart('/');
        return Fault.Unless(
                trimmed.Length > 0 && !trimmed.Contains("://", StringComparison.Ordinal) && !trimmed.Contains('?', StringComparison.Ordinal) && !trimmed.Contains('#', StringComparison.Ordinal),
                RhinoReason.Unqualified,
                route)
            .Map(_ => trimmed);
    }
}

public sealed record GeometryBatch {
    private GeometryBatch(string route, Seq<Seq<JsonElement>> calls) => (Route, Calls) = (route, calls);

    public string Route { get; }

    public Seq<Seq<JsonElement>> Calls { get; }

    public Option<ReturnProjection> Projection { get; init; }

    public Option<RequestIdentity> Identity { get; init; }

    public static Fin<GeometryBatch> From(
        string route, Seq<Seq<JsonElement>> calls, Option<ReturnProjection> projection = default, Option<RequestIdentity> identity = default)
        => GeometryCall.NormalizedRoute(route).Map(normalized => new GeometryBatch(normalized, calls.Map(static row => row.Strict()).Strict()) {
            Projection = projection,
            Identity = identity,
        });
}

public closed record DefinitionSource {
    public sealed record Inline(ReadOnlyMemory<byte> Bytes, Option<string> FileName = default) : DefinitionSource {
        public bool Equals(Inline? other) => other is not null && FileName == other.FileName && Bytes.Span.SequenceEqual(other.Bytes.Span);

        public override int GetHashCode() {
            HashCode hash = new();
            hash.Add(FileName);
            hash.AddBytes(Bytes.Span);
            return hash.ToHashCode();
        }
    }

    public sealed record Pointer(string Target, Option<string> FileName = default) : DefinitionSource;

    public sealed record Cached(string CacheKey, ReadOnlyMemory<byte> FallbackBytes, Option<string> FileName = default) : DefinitionSource {
        public bool Equals(Cached? other)
            => other is not null && string.Equals(CacheKey, other.CacheKey, StringComparison.Ordinal) && FileName == other.FileName
                && FallbackBytes.Span.SequenceEqual(other.FallbackBytes.Span);

        public override int GetHashCode() {
            HashCode hash = new();
            hash.Add(CacheKey, StringComparer.Ordinal);
            hash.Add(FileName);
            hash.AddBytes(FallbackBytes.Span);
            return hash.ToHashCode();
        }
    }

    public Option<string> DeclaredFileName
        => this switch {
            Inline { FileName: var fileName } => fileName,
            Pointer { FileName: var fileName } => fileName,
            Cached { FileName: var fileName } => fileName,
        };

    public Fin<DefinitionSource> Validated()
        => this switch {
            Inline { Bytes.IsEmpty: false } inline => inline,
            Inline inline => Fault.Of(RhinoReason.Invalid, inline),
            Pointer { Target: var target } pointer when !string.IsNullOrWhiteSpace(target) => pointer,
            Pointer pointer => Fault.Of(RhinoReason.Invalid, pointer),
            Cached { CacheKey: var key, FallbackBytes.IsEmpty: false } cached when !string.IsNullOrWhiteSpace(key) => cached,
            Cached cached => Fault.Of(RhinoReason.Invalid, cached),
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
        => SupportedDataFormats.Exists(static format => format is GrasshopperDataFormat.Grasshopper)
            ? GrasshopperDataFormat.Grasshopper
            : GrasshopperDataFormat.Resthopper;

    public Fin<Unit> ValidateInputs(Map<string, GrasshopperTree<GrasshopperItem>> inputs) {
        HashSet<string> knownNames = toHashSet(Inputs.Map(static port => port.Name));
        Fin<Unit> unknown = toSeq(inputs.Keys)
            .Traverse(name => Fault.Unless(knownNames.Contains(name), RhinoReason.Unknown, name))
            .As().Map(static _ => unit);
        Fin<Unit> missing = Inputs
            .Filter(static port => port.AtLeast > 0 && port.Default.IsNone)
            .Traverse(port => Fault.Unless(inputs.ContainsKey(port.Name), RhinoReason.Missing, port.Name))
            .As().Map(static _ => unit);
        return (unknown, missing).Apply(static (_, _) => unit).As();
    }

    public static Fin<DefinitionContract> Parse(JsonElement node) {
        if (node.ValueKind is not JsonValueKind.Object)
            return Fault.Of(RhinoReason.Unreadable, typeof(DefinitionContract));

        Seq<DefinitionInputPort> inputs = node.TryGetProperty("Inputs", out JsonElement inputArray) && inputArray.ValueKind is JsonValueKind.Array
            ? toSeq(inputArray.EnumerateArray().Select(static item => new DefinitionInputPort(
                JsonFields.String(item, "Name").IfNone(""),
                JsonFields.String(item, "Nickname").IfNone(""),
                JsonFields.String(item, "ParamType").IfNone(""),
                JsonFields.String(item, "Description"),
                JsonFields.Int(item, "AtLeast").IfNone(1),
                JsonFields.Int(item, "AtMost").IfNone(int.MaxValue),
                JsonFields.Bool(item, "TreeAccess").IfNone(false),
                JsonFields.Property(item, "Default"),
                JsonFields.Property(item, "Minimum"),
                JsonFields.Property(item, "Maximum")))).Strict()
            : [];
        Seq<DefinitionOutputPort> outputs = node.TryGetProperty("Outputs", out JsonElement outputArray) && outputArray.ValueKind is JsonValueKind.Array
            ? toSeq(outputArray.EnumerateArray().Select(static item => new DefinitionOutputPort(
                JsonFields.String(item, "Name").IfNone(""),
                JsonFields.String(item, "Nickname").IfNone(""),
                JsonFields.String(item, "ParamType").IfNone("")))).Strict()
            : [];
        Seq<GrasshopperDataFormat> formats = JsonFields.Property(node, "supporteddataformats").Match(
            Some: static array => array.ValueKind is JsonValueKind.Array
                ? toSeq(array.EnumerateArray().Select(static item => item.ValueKind is JsonValueKind.Number && item.TryGetInt32(out int code)
                    ? Conversions.Known((GrasshopperDataFormat)code).ToOption()
                    : None)).Somes().Strict()
                : [],
            None: static () => []);

        return new DefinitionContract(
            JsonFields.String(node, "Description"),
            JsonFields.String(node, "FileName"),
            JsonFields.String(node, "CacheKey"),
            JsonFields.String(node, "Icon"),
            inputs,
            outputs,
            formats.IsEmpty ? [GrasshopperDataFormat.Resthopper] : formats,
            JsonFields.Strings(node, "Warnings"),
            JsonFields.Strings(node, "Errors"));
    }
}

public sealed record SolveContext {
    private SolveContext(UnitSystem units, Tolerances tolerances, int dataVersion, GrasshopperDataFormat dataFormat, bool cacheSolve, int recursionLevel)
        => (Units, Tolerances, DataVersion, DataFormat, CacheSolve, RecursionLevel) = (units, tolerances, dataVersion, dataFormat, cacheSolve, recursionLevel);

    public UnitSystem Units { get; }

    public Tolerances Tolerances { get; }

    public int DataVersion { get; }

    public GrasshopperDataFormat DataFormat { get; }

    public bool CacheSolve { get; }

    public int RecursionLevel { get; }

    public double AngleToleranceDegrees => double.RadiansToDegrees(Tolerances.Angle);

    public static Fin<SolveContext> From(
        LengthUnit unit,
        Tolerances tolerances,
        int dataVersion = 7,
        GrasshopperDataFormat dataFormat = GrasshopperDataFormat.Resthopper,
        bool cacheSolve = false,
        int recursionLevel = 0)
        => unit.IsKnownUnitSystem(out UnitSystem system)
            ? From(system, tolerances, dataVersion, dataFormat, cacheSolve, recursionLevel)
            : Fault.Of(RhinoReason.Unsupported, unit);

    public static Fin<SolveContext> From(
        UnitSystem units,
        Tolerances tolerances,
        int dataVersion = 7,
        GrasshopperDataFormat dataFormat = GrasshopperDataFormat.Resthopper,
        bool cacheSolve = false,
        int recursionLevel = 0)
        => (Fault.Unless(units is not UnitSystem.Unset and not UnitSystem.CustomUnits && Enum.IsDefined(units), RhinoReason.Unsupported, units),
            Fault.Unless(dataVersion >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, dataVersion),
            Conversions.Known(dataFormat),
            Fault.Unless(recursionLevel >= 0, RhinoReason.OutOfRange, recursionLevel))
            .Apply((_, _, validFormat, _) => new SolveContext(units, tolerances, dataVersion, validFormat, cacheSolve, recursionLevel))
            .As();
}

public sealed record DefinitionSolveRequest(DefinitionSource Source, SolveContext Context, Map<string, GrasshopperTree<GrasshopperItem>> Inputs) {
    public Option<GrasshopperArchive> NativeInputs { get; init; }

    public Option<DefinitionContract> Contract { get; init; }

    public Option<RequestIdentity> Identity { get; init; }
}

public sealed record DefinitionSolveResult(
    Map<string, GrasshopperTree<GrasshopperItem>> Outputs,
    Option<GrasshopperArchive> NativeArchive,
    Option<string> CacheKey,
    Option<UnitSystem> ReportedUnits,
    SolveContext RequestedContext,
    GrasshopperDataFormat ReportedFormat,
    Seq<string> Warnings,
    Seq<string> Errors,
    Option<ComputeTimings> Timings) {
    public Fin<DefinitionSolveResult> Succeeded => Errors.IsEmpty ? this : Fault.Of(RhinoReason.Raised, Errors);

    public Fin<GrasshopperTree<T>> Output<T>(string name, GrasshopperCodec<T> codec) where T : notnull
        => Outputs.Find(name)
            .ToFin(Fault.Of(RhinoReason.Missing, name))
            .Bind(tree => GrasshopperCodecs.DecodeTree(tree, codec));

    public Option<Fin<GrasshopperTree<T>>> TryOutput<T>(string name, GrasshopperCodec<T> codec) where T : notnull
        => Outputs.Find(name).Map(tree => GrasshopperCodecs.DecodeTree(tree, codec));

    public static Fin<DefinitionSolveResult> Parse(JsonElement node, SolveContext requestedContext, Option<ComputeTimings> timings = default) {
        if (node.ValueKind is not JsonValueKind.Object)
            return Fault.Of(RhinoReason.Unreadable, typeof(DefinitionSolveResult));

        Seq<string> errors = JsonFields.Strings(node, "errors");
        Seq<string> warnings = JsonFields.Strings(node, "warnings");
        Fin<Option<GrasshopperArchive>> nativeArchive = JsonFields.Property(node, "values-grasshopper")
            .Bind(static container => JsonFields.String(container, "Data"))
            .Traverse(GrasshopperArchive.FromBase64).As();
        Fin<Map<string, GrasshopperTree<GrasshopperItem>>> parsedTrees = JsonFields.Property(node, "values")
            .Match<Fin<Map<string, GrasshopperTree<GrasshopperItem>>>>(
                Some: static values => values.ValueKind is JsonValueKind.Array
                    ? toSeq(values.EnumerateArray()).Traverse(static entry => {
                        string name = JsonFields.String(entry, "ParamName").IfNone("");
                        return Fault.Unless(name.Length > 0, RhinoReason.Unreadable, "ParamName")
                            .Bind(_ => JsonFields.Property(entry, "InnerTree").Match<Fin<GrasshopperTree<GrasshopperItem>>>(
                                Some: static inner => inner.ValueKind is JsonValueKind.Object
                                    ? toSeq(inner.EnumerateObject()).Traverse(static branch =>
                                        GrasshopperPath.Parse(branch.Name).Bind(path =>
                                            branch.Value.ValueKind is JsonValueKind.Array
                                                ? toSeq(branch.Value.EnumerateArray()).Traverse(static Fin<Option<GrasshopperItem>> (item) => item.ValueKind is JsonValueKind.Null
                                                    ? Option<GrasshopperItem>.None
                                                    : JsonFields.Property(item, "data").ToNullable() is { } dataField
                                                        ? Some(new GrasshopperItem(
                                                            JsonFields.String(item, "type").IfNone(""),
                                                            dataField.ValueKind is JsonValueKind.String ? dataField.GetString() ?? "" : dataField.GetRawText()))
                                                        : Fault.Of(RhinoReason.Unreadable, "ResthopperObject")).As().Map(items => (path, items.Strict()))
                                                : Fault.Of(RhinoReason.Unreadable, branch.Name))).As().Bind(GrasshopperTree<GrasshopperItem>.OfBranches)
                                    : Fault.Of(RhinoReason.Unreadable, "InnerTree"),
                                None: static () => GrasshopperTree<GrasshopperItem>.Empty))
                            .Map(tree => (name, tree));
                    }).As().Map(toMap)
                    : Map<string, GrasshopperTree<GrasshopperItem>>(),
                None: static () => Map<string, GrasshopperTree<GrasshopperItem>>());
        Option<UnitSystem> reportedUnits = JsonFields.String(node, "modelunits")
            .Bind(static text => Enum.TryParse(text, ignoreCase: true, out UnitSystem parsed) && Enum.IsDefined(parsed) ? Some(parsed) : None);
        GrasshopperDataFormat reportedFormat = JsonFields.Int(node, "dataformat")
            .Bind(static code => Conversions.Known((GrasshopperDataFormat)code).ToOption())
            .IfNone(GrasshopperDataFormat.Resthopper);

        return (parsedTrees, nativeArchive)
            .Apply((trees, archive) => new DefinitionSolveResult(
                trees,
                archive,
                JsonFields.String(node, "pointer"),
                reportedUnits,
                requestedContext,
                reportedFormat,
                warnings,
                errors,
                timings))
            .As();
    }
}

public sealed record ScriptEvaluationRequest {
    private ScriptEvaluationRequest(ScriptLanguage language, string script, Map<string, JsonElement> inputs, Seq<string> outputs)
        => (Language, Script, Inputs, Outputs) = (language, script, inputs, outputs);

    public ScriptLanguage Language { get; }

    public string Script { get; }

    public Map<string, JsonElement> Inputs { get; }

    public Seq<string> Outputs { get; }

    public Option<int> DataVersion { get; init; }

    public Option<RequestIdentity> Identity { get; init; }

    public static Fin<ScriptEvaluationRequest> From(
        ScriptLanguage language,
        string script,
        Map<string, JsonElement> inputs = default,
        Seq<string> outputs = default,
        Option<int> dataVersion = default,
        Option<RequestIdentity> identity = default)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(script), RhinoReason.Invalid, nameof(script)),
            dataVersion.Traverse(static version => Fault.Unless(version >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, version)).As())
            .Apply((_, _) => new ScriptEvaluationRequest(language, script, inputs, outputs.Strict()) {
                DataVersion = dataVersion,
                Identity = identity,
            })
            .As();
}

public sealed record ScriptEvaluationResult(ScriptLanguage Language, Map<string, JsonElement> Outputs, string Stdout, string Stderr, NodaTime.Duration Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull
        => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(ComputeJson.Deserialize<T>);

    public static Fin<ScriptEvaluationResult> Parse(JsonElement node, ScriptLanguage language) {
        if (node.ValueKind is not JsonValueKind.Object)
            return Fault.Of(RhinoReason.Unreadable, language.Route);

        Map<string, JsonElement> outputs = JsonFields.Property(node, "outputs").Match(
            Some: static map => map.ValueKind is JsonValueKind.Object
                ? toMap(map.EnumerateObject().Select(static property => (property.Name, property.Value.Clone())))
                : [],
            None: static () => []);
        NodaTime.Duration elapsed = JsonFields.Property(node, "elapsedMs")
            .Bind(static value => value.ValueKind is JsonValueKind.Number && value.TryGetDouble(out double ms) && double.IsFinite(ms) ? Some(NodaTime.Duration.FromMilliseconds(ms)) : None)
            .IfNone(NodaTime.Duration.Zero);
        return new ScriptEvaluationResult(language, outputs, JsonFields.String(node, "stdout").IfNone(""), JsonFields.String(node, "stderr").IfNone(""), elapsed);
    }
}

public sealed record ScriptFailure(string ErrorType, string Message, Option<string> Traceback, string Stdout, string Stderr);

public sealed record ChildPoolResult(Seq<int> Shutdown, Seq<int> Spawned, int Active) {
    public static Fin<ChildPoolResult> Parse(JsonElement node, string subject)
        => JsonFields.Int(node, "active")
            .ToFin(Fault.Of(RhinoReason.Unreadable, subject))
            .Map(active => new ChildPoolResult(JsonFields.Ints(node, "shutdown"), JsonFields.Ints(node, "spawned"), active));
}

public sealed record LocalHostInfo(
    Version Version, int ExeVersion, int SdkVersion, bool IsHeadless, bool IsBatchMode, bool IsUnattended, bool RunningOnMac, bool RunningOnLinux, bool RunningOnWindows);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeadlessHost {
    public const int MinimumChildPort = 6001;
    public const int MaximumChildPort = 65535;

    public static IO<Option<LocalHostInfo>> Current
        => IO.lift(static () => HostUtils.RunningInRhino
            ? Some(new LocalHostInfo(
                RhinoApp.Version,
                RhinoApp.ExeVersion,
                RhinoApp.SdkVersion,
                RhinoApp.IsRunningHeadless,
                RhinoApp.IsRunningBatchMode,
                RhinoApp.IsRunningUnattended,
                HostUtils.RunningOnOSX,
                HostUtils.RunningOnLinux,
                HostUtils.RunningOnWindows))
            : None);

    public static IO<Unit> RegisterEndpoint(string prefix, Type operations)
        => IO.lift(() => (
                GeometryCall.NormalizedRoute(prefix),
                Fault.Unless(operations.IsPublic && !operations.IsInterface && !operations.IsEnum && !operations.ContainsGenericParameters, RhinoReason.Invalid, operations))
            .Apply((normalized, _) => {
                HostUtils.RegisterComputeEndpoint(normalized, operations);
                return unit;
            })
            .As());

    public static IO<Seq<(string Prefix, Type Operations)>> CustomEndpoints
        => IO.lift(static () => Conversions.Rows(HostUtils.GetCustomComputeEndpoints()).Map(static entry => (entry.Item1, entry.Item2)).Strict());

    public static Fin<int> ValidChildPort(int port)
        => Fault.Unless(port is >= MinimumChildPort and <= MaximumChildPort, RhinoReason.OutOfRange, port).Map(_ => port);

    internal static string PortQuery(string route, Option<int> port)
        => port.Match(Some: value => string.Create(CultureInfo.InvariantCulture, $"{route}?port={value}"), None: () => route);
}
