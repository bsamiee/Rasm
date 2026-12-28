using System.ComponentModel;
using System.Globalization;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ValueFormat {
    Json = 0,
    Archive = 1,
}

internal sealed record ArchiveWire(string? Data = null);

internal sealed record SolveWire(
    string? Algo = null,
    string? Pointer = null,
    string? FileName = null,
    double AbsoluteTolerance = 0d,
    double AngleTolerance = 0d,
    string? ModelUnits = null,
    int DataVersion = ComputeJson.ServerVersion,
    ValueFormat DataFormat = ValueFormat.Json,
    bool CacheSolve = false,
    int RecursionLevel = 0,
    TreeWire[]? Values = null,
    [property: JsonPropertyName("values-grasshopper")] ArchiveWire? Archive = null,
    string[]? Warnings = null,
    string[]? Errors = null);

file sealed record PortsWire(
    string? Description = null,
    string? CacheKey = null,
    string? Icon = null,
    DefinitionInput[]? Inputs = null,
    DefinitionInput[]? Outputs = null,
    ValueFormat[]? SupportedDataFormats = null,
    string[]? Warnings = null,
    string[]? Errors = null);

public sealed record DefinitionInput(
    string Name,
    string ParamType,
    Option<string> Nickname = default,
    Option<string> Description = default,
    int AtLeast = 1,
    int AtMost = int.MaxValue,
    bool TreeAccess = false,
    Option<JsonElement> Default = default,
    Option<JsonElement> Minimum = default,
    Option<JsonElement> Maximum = default) {
    internal Fin<TreeWire> Wire(GrasshopperTree values, int rhinoVersion)
        => (Minimum.Traverse(static bound => ComputeJson.Read<double>(bound)).As(), Maximum.Traverse(static bound => ComputeJson.Read<double>(bound)).As())
            .Apply(static (least, most) => (Least: least, Most: most)).As()
            .Bind(bounds => values.Wire(Name, rhinoVersion, item => (bounds.Least || bounds.Most).IsNone
                ? unit
                : GrasshopperTree.Of(item).Values<double>().Bind(numbers => Fault.Unless(
                    numbers.ForAll(number => bounds.Least.ForAll(least => number >= least) && bounds.Most.ForAll(most => number <= most)), RhinoReason.OutOfRange, (Name, numbers, bounds)))));
}

[Description("Units and tolerances a definition is solved in")]
public sealed record SolveContext(UnitSystem Units, Tolerances Tolerances) {
    [Description("The server keeps the solution and answers an equal request with it")]
    public bool CacheSolve { get; init; }

    [Description("How many definitions deep this one is solved, as Hops counts them")]
    public int RecursionLevel { get; init; }
}

[Description("A Grasshopper definition as a server read it, with the inputs it takes and the outputs it gives")]
public sealed record GrasshopperDefinition {
    private readonly SolveWire _source;
    private readonly Option<string> _cacheKey;

    private GrasshopperDefinition(SolveWire source, Option<string> cacheKey) => (_source, _cacheKey) = (source, cacheKey);

    public Option<string> Description { get; private init; }

    [Description("PNG as base64, for a definition of a single component")]
    public Option<string> Icon { get; private init; }

    public Seq<DefinitionInput> Inputs { get; private init; }

    public Seq<(string Name, string ParamType)> Outputs { get; private init; }

    [Description("Whether its server takes and gives values as an archive of Grasshopper")]
    public bool TakesArchives { get; private init; }

    public Seq<string> Warnings { get; private init; }

    [Description("What was wrong when it loaded, a missing plug-in among it")]
    public Seq<string> Errors { get; private init; }

    // --- [READING]

    [Description("Reads the bytes of a .gh or .ghx file")]
    public static ComputeCall<GrasshopperDefinition> Read(ReadOnlyMemory<byte> file, Option<string> fileName = default)
        => Read(new SolveWire(Algo: Convert.ToBase64String(file.Span), FileName: fileName.ValueUnsafe()));

    [Description("Reads a definition the server finds itself, at a URL or a path of its own")]
    public static ComputeCall<GrasshopperDefinition> Read(string pointer, Option<string> fileName = default) => Read(new SolveWire(Pointer: pointer, FileName: fileName.ValueUnsafe()));

    private static ComputeCall<GrasshopperDefinition> Read(SolveWire source)
        => new(new Request("io", (version, _) => ComputeJson.Written(source, version).Map(static json => (json, 0))), (answer, _) => ComputeJson.Read<PortsWire>(answer).Map(read => {
            Seq<ValueFormat> formats = toSeq(read.SupportedDataFormats ?? []);
            return new GrasshopperDefinition(source, Conversions.Present(read.CacheKey)) {
                Description = Conversions.Present(read.Description),
                Icon = Conversions.Present(read.Icon),
                Inputs = toSeq(read.Inputs ?? []).Map(static port => port with { Description = port.Description.Filter(static text => text.Length > 0) }).Strict(),
                Outputs = toSeq(read.Outputs ?? []).Map(static port => (port.Name, port.ParamType)).Strict(),
                TakesArchives = formats.Exists(static format => format is ValueFormat.Archive),
                Warnings = toSeq(read.Warnings ?? []),
                Errors = toSeq(read.Errors ?? []),
            };
        }));

    // --- [SOLVING]

    [Description("Names every missing, unknown and unfit input before anything is sent")]
    public ComputeCall<DefinitionResult> Solve(SolveContext context, params Seq<(string Name, GrasshopperTree Values)> inputs)
        => Solve(context, inputs.Fold(0, static (release, input) => int.Max(release, input.Values.Release)), version => (
                Conversions.Unique(inputs, static input => input.Name, StringComparer.Ordinal),
                Calls.Each(Inputs.Filter(static port => port is { AtLeast: > 0, Default.IsNone: true }), (port, _) =>
                    Fault.Unless(inputs.Exists(input => string.Equals(input.Name, port.Name, StringComparison.Ordinal)), RhinoReason.Missing, port.Name)),
                Calls.Each(inputs, (input, _) => Inputs.Find(port => string.Equals(port.Name, input.Name, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unsupported, input.Name))
                    .Bind(port => port.Wire(input.Values, version))))
            .Apply(static (_, _, trees) => new SolveWire(Values: [.. trees])).As());

    [Description("Takes and gives values as an archive of Grasshopper, which keeps what JSON has no form for. No bytes solve with the values stored in the definition")]
    public ComputeCall<DefinitionResult> Solve(SolveContext context, ReadOnlyMemory<byte> archive)
        => Solve(context, 0, _ => Fault.Unless(TakesArchives, RhinoReason.Unsupported, _source.FileName)
            .Map(_ => new SolveWire(DataFormat: ValueFormat.Archive, Archive: archive.IsEmpty ? null : new ArchiveWire(Convert.ToBase64String(archive.Span)))));

    private ComputeCall<DefinitionResult> Solve(SolveContext context, int release, Func<int, Fin<SolveWire>> given)
        => new(
            new Request("grasshopper", (version, whole) => (
                    Fault.Unless(context.Units is not UnitSystem.Unset and not UnitSystem.CustomUnits && Enum.IsDefined(context.Units), RhinoReason.Unsupported, context.Units),
                    given(version))
                .Apply((_, wire) => wire with {
                    Algo = whole ? _source.Algo : null,
                    Pointer = whole ? _source.Pointer : _cacheKey.ValueUnsafe(),
                    FileName = _source.FileName,
                    AbsoluteTolerance = context.Tolerances.Absolute,
                    AngleTolerance = double.RadiansToDegrees(context.Tolerances.Angle),
                    ModelUnits = context.Units.ToString(),
                    DataVersion = version,
                    CacheSolve = context.CacheSolve,
                    RecursionLevel = context.RecursionLevel,
                })
                .As().Bind(wire => ComputeJson.Written(wire, version)).Map(json => (json, release))) {
                Shortens = _source.Algo is not null && _cacheKey.IsSome,
                Explained = static reply => reply.Json.Bind(json => Solved(json, reply.Timing)).Match<Option<Error>>(
                    Succ: static _ => None, Fail: static error => error.HasReason(RhinoReason.Raised) ? Some(error) : None),
            },
            Solved);

    private static Fin<DefinitionResult> Solved(JsonElement answer, Option<string> timing)
        => from wire in ComputeJson.Read<SolveWire>(answer)
           from trees in Calls.Each(toSeq(wire.Values ?? []), static (tree, _) => GrasshopperTree.Read(tree).Map(read => (tree.ParamName, read)))
           from unique in Conversions.Unique(trees, static tree => tree.ParamName, StringComparer.Ordinal)
           from archive in (wire.Values is { Length: > 0 } ? None : Conversions.Present(wire.Archive?.Data))
               .Traverse(static data => Try.lift(() => (ReadOnlyMemory<byte>)Convert.FromBase64String(data)).Run()).As()
           let solved = new DefinitionResult(toMap(unique), archive, toSeq(wire.Warnings ?? []), toSeq(wire.Errors ?? []),
               toSeq(Conversions.Unset(timing).Split(',')).Choose(static entry => NameValueWithParametersHeaderValue.TryParse(entry, out NameValueWithParametersHeaderValue? metric)
                   ? toSeq(metric.Parameters).Find(static held => string.Equals(held.Name, "dur", StringComparison.OrdinalIgnoreCase))
                       .Bind(static held => double.TryParse(held.Value, NumberStyles.Float, CultureInfo.InvariantCulture, out double span) && span is >= 0d and < double.PositiveInfinity
                           ? Some(span)
                           : None)
                       .Map(span => (metric.Name, Span: NodaTime.Duration.FromMilliseconds(span)))
                   : None).Fold(Map<string, NodaTime.Duration>(), static (held, step) => held.AddOrUpdate(step.Name, step.Span)))
           from clean in Fault.Unless(solved.Errors.IsEmpty, RhinoReason.Raised, solved)
           select solved;
}

public sealed record DefinitionResult(
    Map<string, GrasshopperTree> Outputs,
    Option<ReadOnlyMemory<byte>> Archive,
    Seq<string> Warnings,
    [property: Description("What components reported. A result with errors is the subject of the failure, so its other outputs can still be read")] Seq<string> Errors,
    [property: Description("Time the server spent on each step it names, such as decode, solve and encode")] Map<string, NodaTime.Duration> Timings) {
    [Description("Every value of an output in order. Outputs holds them in their branches")]
    public Fin<Seq<T>> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(static tree => tree.Values<T>());

    public override string ToString() => string.Join(' ', Errors);
}
