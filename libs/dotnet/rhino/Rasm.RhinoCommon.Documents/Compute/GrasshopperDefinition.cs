using System.Buffers;
using System.Diagnostics.CodeAnalysis;
using System.IO.Compression;
using System.Text.Json;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class GrasshopperArchive : IEquatable<GrasshopperArchive> {
    private readonly byte[] _data;

    public ReadOnlyMemory<byte> Data => _data;

    private GrasshopperArchive(byte[] data) => _data = data;

    public static Fin<GrasshopperArchive> FromBytes(ReadOnlySpan<byte> bytes) => Admitted(bytes.ToArray());

    public static Fin<GrasshopperArchive> FromBase64(string base64)
        => Try.lift(() => Convert.FromBase64String(base64)).Run()
            .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error))
            .Bind(Admitted);

    public string ToBase64() => Convert.ToBase64String(_data);

    public Fin<ReadOnlyMemory<byte>> Inflate(int limit)
        => Fault.Unless(limit > 0, RhinoReason.OutOfRange, limit)
            .Bind(_ => Decompressed(limit).RunSafe())
            .MapFail(static error => error.IsExceptional ? Fault.Of(RhinoReason.Unreadable, typeof(GrasshopperArchive), inner: error) : error);

    private IO<ReadOnlyMemory<byte>> Decompressed(int limit)
        => (from source in use(Decompressor)
            from target in use(static () => new MemoryStream())
            from scratch in use(static () => MemoryPool<byte>.Shared.Rent())
            from bytes in Monad.recur(unit, _ => ReadChunk(source, target, scratch.Memory, limit)).As()
            select bytes).Bracket();

    private static IO<Next<Unit, ReadOnlyMemory<byte>>> ReadChunk(Stream source, MemoryStream target, Memory<byte> scratch, int limit)
        => from count in IO.lift(() => source.Read(scratch.Span[..(int)long.Min(scratch.Length, limit - target.Length + 1L)]))
           let total = target.Length + count
           from validated in IO.lift(Fault.Unless(total <= limit, RhinoReason.OutOfRange, (Limit: limit, Read: total)))
           from written in IO.lift(() => target.Write(scratch.Span[..count]))
           select count is 0 ? Next.Done<Unit, ReadOnlyMemory<byte>>(target.ToArray()) : Next.Loop<Unit, ReadOnlyMemory<byte>>(unit);

    public bool Equals([NotNullWhen(true)] GrasshopperArchive? other) => other is not null && _data.AsSpan().SequenceEqual(other._data);

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is GrasshopperArchive other && Equals(other);

    public override int GetHashCode() {
        HashCode hash = new();
        hash.AddBytes(_data);
        return hash.ToHashCode();
    }

    private static Fin<GrasshopperArchive> Admitted(byte[] data) => Fault.Unless(data.Length > 0, RhinoReason.Invalid, typeof(GrasshopperArchive)).Map(_ => new GrasshopperArchive(data));

    private Stream Decompressor()
        => _data is [0x1F, 0x8B, ..]
            ? new GZipStream(new MemoryStream(_data, writable: false), CompressionMode.Decompress)
            : new DeflateStream(new MemoryStream(_data, writable: false), CompressionMode.Decompress);
}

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
