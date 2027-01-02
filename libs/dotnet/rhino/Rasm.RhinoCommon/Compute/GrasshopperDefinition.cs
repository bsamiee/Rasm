using System.Globalization;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Units;
using Rhino;

namespace Rasm.RhinoCommon.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ValueFormat { Json = 0, Archive = 1 }

internal sealed record ArchiveWire(ReadOnlyMemory<byte>? Data = null);

internal sealed record SolveWire(
    byte[]? Algo = null,
    string? Pointer = null,
    string? FileName = null,
    double AbsoluteTolerance = 0d,
    double AngleTolerance = 0d,
    string? ModelUnits = null,
    int DataVersion = SolveWire.DefaultVersion,
    ValueFormat DataFormat = ValueFormat.Json,
    bool CacheSolve = false,
    int RecursionLevel = 0,
    TreeWire[]? Values = null,
    [property: JsonPropertyName("values-grasshopper")] ArchiveWire? Archive = null,
    string[]? Warnings = null,
    string[]? Errors = null) {
    internal const int DefaultVersion = 7;
}

public sealed record DefinitionPort(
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
    public Option<string> Description { get; init; } = Description.Bind(Conversions.Present);

    internal Fin<TreeWire> Wire(GrasshopperTree values, int rhinoVersion)
        => (Minimum.Traverse(static bound => ComputeJson.Read<double>(bound)).As(), Maximum.Traverse(static bound => ComputeJson.Read<double>(bound)).As())
            .Apply(static (least, most) => (Least: least, Most: most)).As()
            .Bind(bounds => values.Wire(Name, rhinoVersion, item => (bounds.Least || bounds.Most).IsNone
                ? unit
                : ComputeJson.Read<double>(item).Bind(number => bounds.Least.ForAll(least => number >= least) && bounds.Most.ForAll(most => number <= most)
                    ? Fin.Succ(unit) : Fault.Of(RhinoReason.OutOfRange, (Name, Seq(number), bounds)))))
            .Bind(tree => TreeAccess || (AtLeast, AtMost) is (-1, -1)
                ? tree
                : Fault.Ensure(tree, held => held.InnerTree.Values.Sum(static branch => branch.Length) >= AtLeast
                    && held.InnerTree.Values.All(branch => branch.Length <= AtMost), RhinoReason.OutOfRange));
}

public sealed record SolveContext(UnitSystem Units, Tolerances Tolerances) {
    public bool CacheSolve { get; init; }
    public int RecursionLevel { get; init; }
}

public sealed record GrasshopperDefinition {
    private sealed record Ports(string? Description = null, string? CacheKey = null, string? Icon = null,
        Seq<DefinitionPort>? Inputs = null, Seq<DefinitionPort>? Outputs = null, Seq<ValueFormat>? SupportedDataFormats = null, Seq<string>? Warnings = null, Seq<string>? Errors = null);

    private readonly SolveWire _source;
    private readonly Ports _ports;

    private GrasshopperDefinition(SolveWire source, Ports ports) => (_source, _ports) = (source, ports);

    public Option<string> Description => Conversions.Present(_ports.Description);
    public Option<string> Icon => Conversions.Present(_ports.Icon);
    public Seq<DefinitionPort> Inputs => _ports.Inputs ?? [];
    public Seq<DefinitionPort> Outputs => _ports.Outputs ?? [];
    public Seq<ValueFormat> SupportedDataFormats => _ports.SupportedDataFormats ?? [];
    public bool TakesArchives => SupportedDataFormats.Exists(static format => format is ValueFormat.Archive);
    public Seq<string> Warnings => _ports.Warnings ?? [];
    public Seq<string> Errors => _ports.Errors ?? [];

    // --- [READING]

    public static ComputeCall<GrasshopperDefinition> Read(ReadOnlyMemory<byte> file, Option<string> fileName = default)
        => Read(new SolveWire(Algo: file.ToArray(), FileName: fileName.ValueUnsafe()));

    public static ComputeCall<GrasshopperDefinition> Read(string pointer, Option<string> fileName = default) => Read(new SolveWire(Pointer: pointer, FileName: fileName.ValueUnsafe()));

    private static ComputeCall<GrasshopperDefinition> Read(SolveWire source)
        => new(new Request("io", (version, _) => ComputeJson.Written(source with { DataVersion = version }, version).Map(static json => (json, 0))),
            (answer, _) => ComputeJson.Read<Ports>(answer).Map(ports => new GrasshopperDefinition(source, ports)));

    // --- [SOLVING]

    public ComputeCall<DefinitionResult> Solve(SolveContext context, params Seq<(string Name, GrasshopperTree Values)> inputs) {
        ILookup<string, DefinitionPort> ports = Inputs.ToLookup(static port => port.Name, StringComparer.Ordinal);
        FrozenSet<string> supplied = inputs.Map(static input => input.Name).ToFrozenSet(StringComparer.Ordinal);
        return Solve(context, version => (
                Conversions.Unique(inputs, static input => input.Name, StringComparer.Ordinal),
                Calls.Each(Inputs.Filter(static port => port is { AtLeast: > 0, Default.IsNone: true }), (port, _) =>
                    Fault.Unless(supplied.Contains(port.Name), RhinoReason.Missing, port.Name)),
                Calls.Each(inputs, (input, _) => Optional(ports[input.Name].FirstOrDefault()).ToFin(Fault.Of(RhinoReason.Unsupported, input.Name))
                    .Bind(port => port.Wire(input.Values, version))))
            .Apply(static (_, _, trees) => new SolveWire(Values: [.. trees])).As(), inputs);
    }

    public ComputeCall<DefinitionResult> Solve(SolveContext context, ReadOnlyMemory<byte> archive)
        => Solve(context, _ => Fault.Unless(TakesArchives, RhinoReason.Unsupported, _source.FileName)
            .Map(_ => new SolveWire(DataFormat: ValueFormat.Archive, Archive: archive.IsEmpty ? null : new ArchiveWire(archive))));

    private ComputeCall<DefinitionResult> Solve(SolveContext context, Func<int, Fin<SolveWire>> given, Seq<(string Name, GrasshopperTree Values)> inputs = default)
        => new(
            new Request("grasshopper", (version, whole) => (
                    Fault.Unless(context.Units is not UnitSystem.Unset and not UnitSystem.CustomUnits && Enum.IsDefined(context.Units), RhinoReason.Unsupported, context.Units),
                    given(version))
                .Apply((_, wire) => wire with {
                    Algo = whole ? _source.Algo : null,
                    Pointer = whole ? _source.Pointer : _ports.CacheKey,
                    FileName = _source.FileName,
                    AbsoluteTolerance = context.Tolerances.Absolute,
                    AngleTolerance = double.RadiansToDegrees(context.Tolerances.Angle),
                    ModelUnits = context.Units.ToString(),
                    DataVersion = version,
                    CacheSolve = context.CacheSolve,
                    RecursionLevel = context.RecursionLevel,
                })
                .As().Bind(wire => ComputeJson.Written(wire, version)).Map(json => (json, inputs.Fold(0, (release, input) => int.Max(release, input.Values.Release(version)))))) {
                Shortens = _source.Algo is not null && !string.IsNullOrEmpty(_ports.CacheKey),
                Explained = static reply => reply.Json.Bind(json => Solved(json, reply.Timing)).Match(
                    Succ: static _ => None, Fail: static error => error.HasReason(RhinoReason.Raised) ? Some(error) : None),
            },
            Solved);

    private static Fin<DefinitionResult> Solved(JsonElement answer, Option<string> timing)
        => from wire in ComputeJson.Read<SolveWire>(answer)
           from trees in Calls.Each(toSeq(wire.Values ?? []), static (tree, _) => GrasshopperTree.Read(tree).Map(read => (tree.ParamName, read)))
           from unique in Conversions.Unique(trees, static tree => tree.ParamName, StringComparer.Ordinal)
           let archive = wire.Archive?.Data is { Length: > 0 } data ? Some(data) : Option<ReadOnlyMemory<byte>>.None
           let solved = new DefinitionResult(toMap(unique), archive, toSeq(wire.Warnings ?? []), toSeq(wire.Errors ?? []),
               toSeq(Conversions.Unset(timing).Split(',')).Choose(static entry => NameValueWithParametersHeaderValue.TryParse(entry, out NameValueWithParametersHeaderValue? metric)
                   ? toSeq(metric.Parameters).Find(static held => string.Equals(held.Name, "dur", StringComparison.OrdinalIgnoreCase))
                       .Bind(static held => double.TryParse(held.Value, NumberStyles.Float, CultureInfo.InvariantCulture, out double span) ? ComputeJson.Elapsed(span) : None)
                       .Map(span => (metric.Name, Span: span))
                   : None).Fold(Map<string, NodaTime.Duration>(), static (held, step) => held.AddOrUpdate(step.Name, step.Span)))
           from clean in Fault.Unless(solved.Errors.IsEmpty, RhinoReason.Raised, solved)
           select solved;
}

public sealed record DefinitionResult(
    Map<string, GrasshopperTree> Outputs,
    Option<ReadOnlyMemory<byte>> Archive,
    Seq<string> Warnings,
    Seq<string> Errors,
    Map<string, NodaTime.Duration> Timings) {
    public Fin<Seq<T>> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(static tree => tree.Values<T>());

    public override string ToString() => string.Join(' ', Errors);
}
