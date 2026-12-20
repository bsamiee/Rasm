using System.Text.Json;
using System.Text.Json.Nodes;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;

namespace Rasm.Grasshopper.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record OpaqueNode(string Name, ReadOnlyMemory<byte> Serialised) {
    public static Fin<OpaqueNode> Capture(Node node, Option<string> pathHint = default)
        => Try.lift(() => GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint.ValueUnsafe())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, node.Name, inner: error))
            .Map(bytes => new OpaqueNode(node.Name.ToString(), bytes));

    public static Fin<Option<OpaqueNode>> CaptureChild(Node parent, Name name, Option<string> pathHint = default)
        => Optional(parent.FindNode(name)).Traverse(child => Capture(child, pathHint)).As();

    public Fin<Unit> AttachTo(Node parent)
        => Fault.Unless(!Serialised.IsEmpty, RhinoReason.Invalid, Name)
            .Bind(_ => Try.lift(() => { parent.AddSerialisedNode(Serialised.ToArray()); }).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unwritable, Name, inner: error)));

    public Fin<Node> Materialise(Option<string> pathHint = default)
        => Fault.Unless(!Serialised.IsEmpty, RhinoReason.Invalid, Name)
            .Bind(_ => Try.lift(() => Conversions.Cast<Node>(GrasshopperIO.IO.ReadNodeFromByteArray(Serialised.ToArray(), pathHint.ValueUnsafe()), Name)).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unreadable, Name, inner: error)));
}

public sealed record StorableCodec<T>(
    string Name,
    int Version,
    StoreCodec<T> Codec,
    int MinimumVersion = 0,
    Seq<Func<JsonNode, Fin<JsonNode>>> Migrations = default) where T : notnull {
    public Fin<Unit> Write(IWriter writer, T value)
        => from valid in Validated()
           from encoded in Codec.Encode(value)
           from written in Try.lift(() => {
               IWriter child = writer.CreateWriter(Name);
               child.Integer32(StorableCodec.VersionItem, Version);
               child.String(StorableCodec.KindItem, encoded.Kind.Key);
               child.Integer8Array(StorableCodec.BytesItem, encoded.Bytes.ToArray());
           }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, Name, inner: error))
           select written;

    public Fin<Unit> WriteEnvelope(Node parent, Envelope<T, OpaqueNode> envelope)
        => envelope switch {
            Envelope<T, OpaqueNode>.Decoded { Value: var value } => Write(parent, value),
            Envelope<T, OpaqueNode>.Absent => unit,
            Envelope<T, OpaqueNode>.Newer { Raw: var raw } => raw.AttachTo(parent),
        };

    public Fin<Envelope<T, OpaqueNode>> Read(IReader reader)
        => Validated().Bind(_ => Optional(reader.FindReader(Name)).Match(
            Some: child => Field(() => child.Integer32(StorableCodec.VersionItem)).Bind(stored => Read(child, stored)),
            None: static () => new Envelope<T, OpaqueNode>.Absent()));

    private Fin<Envelope<T, OpaqueNode>> Read(IReader child, int stored)
        => stored switch {
            _ when stored > Version => child is Node node
                ? OpaqueNode.Capture(node).Map<Envelope<T, OpaqueNode>>(static raw => new Envelope<T, OpaqueNode>.Newer(raw))
                : Fault.Of(RhinoReason.Unsupported, (Name, Stored: stored, Current: Version)),
            _ when stored < MinimumVersion => new Envelope<T, OpaqueNode>.Absent(),
            _ => Field(() => child.String(StorableCodec.KindItem))
                .Bind(raw => CodecKind.TryGet(raw, out CodecKind? kind) ? Fin.Succ(kind) : Fault.Of(RhinoReason.Unreadable, (Name, Kind: raw)))
                .Bind(kind => Field(() => child.Integer8Array(StorableCodec.BytesItem)).Bind(bytes => Decode(stored, kind, bytes)))
                .Map<Envelope<T, OpaqueNode>>(static value => new Envelope<T, OpaqueNode>.Decoded(value)),
        };

    private Fin<T> Decode(int stored, CodecKind kind, byte[] bytes)
        => stored == Version ? Codec.Decode(new EncodedBytes(kind, bytes))
            : kind != CodecKind.Json ? Fault.Of(RhinoReason.Unsupported, (Name, Stored: stored, Current: Version, Kind: kind.Key))
            : from root in DictionaryCodec.Decoded(Name, () => JsonNode.Parse(bytes))
              from migrated in StorableCodec.Migrate(Name, root, stored, Version, Migrations)
              from value in Codec.Decode(new EncodedBytes(kind, JsonSerializer.SerializeToUtf8Bytes(migrated, DictionaryCodec.Options)))
              select value;

    private Fin<TField> Field<TField>(Func<TField> read)
        => Try.lift(read).Run().MapFail(error => Fault.Of(RhinoReason.Unreadable, Name, inner: error));

    private Fin<Unit> Validated()
        => Fault.Unless(!string.IsNullOrWhiteSpace(Name) && MinimumVersion >= 0 && Version >= MinimumVersion, RhinoReason.Invalid, (Name, Version, MinimumVersion));
}

internal sealed record StoredJson(string Address, int Version, int Minimum, string Raw, Option<(int Version, JsonObject Root)> Current) {
    private const string VersionField = "v";
    private const string DataField = "data";
    private const string BytesField = "bytes";

    internal static Fin<StoredJson> Open(string address, int version, int minimum, Func<string, string> read)
        => from valid in Fault.Unless(!string.IsNullOrWhiteSpace(address) && minimum >= 0 && version >= minimum,
               RhinoReason.Invalid, (address, version, minimum))
           let raw = read(address)
           from current in Conversions.Present(raw).Traverse(text => DictionaryCodec.Decoded(address, () => JsonNode.Parse(text))
               .Bind(node => node is JsonObject root && root[VersionField] is JsonValue field && field.TryGetValue(out int stored)
                   ? Fin.Succ((stored, root)) : Fault.Of(RhinoReason.Unreadable, address))).As()
           select new StoredJson(address, version, minimum, raw, current);

    internal Fin<Option<string>> Changed(Func<StoredJson, Fin<Option<string>>> edit)
        => Current.Filter(row => row.Version > Version).Match<Fin<Option<string>>>(
            Some: row => Fault.Of(RhinoReason.Unreadable, (Address, Stored: row.Version, Current: Version)),
            None: () => edit(this));

    internal Fin<Envelope<T, JsonNode>> Read<T>(Seq<Func<JsonNode, Fin<JsonNode>>> migrations) where T : notnull
        => Decode<T>(DataField, (node, stored) => StorableCodec.Migrate(Address, node, stored, Version, migrations)
            .Bind(migrated => DictionaryCodec.Decoded(Address, () => JsonSerializer.Deserialize(migrated, DictionaryCodec.Info<T>()))));

    internal Fin<Option<string>> Modified<T>(Seq<Func<JsonNode, Fin<JsonNode>>> migrations, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
        => Read<T>(migrations).Bind(current => edit(current.Present)).Bind(next => next.Traverse(Encode).As());

    internal Fin<Envelope<ReadOnlyMemory<byte>, JsonNode>> Bytes
        => Decode<ReadOnlyMemory<byte>>(BytesField, (node, _) => Try.lift(() => (ReadOnlyMemory<byte>)Convert.FromBase64String(node.GetValue<string>())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, Address, inner: error)));

    internal Fin<string> Encode<T>(T value) where T : notnull
        => Try.lift(() => JsonSerializer.SerializeToNode(value, DictionaryCodec.Info<T>())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Invalid, Address, inner: error))
            .Bind(node => Optional(node).ToFin(Fault.Of(RhinoReason.Invalid, Address)))
            .Map(node => Encoded(DataField, node));

    internal Fin<string> EncodeBytes(ReadOnlyMemory<byte> bytes) => Encoded(BytesField, Convert.ToBase64String(bytes.Span));

    private string Encoded(string field, JsonNode value) => new JsonObject { [VersionField] = Version, [field] = value }.ToJsonString(DictionaryCodec.Options);

    private Fin<Envelope<T, JsonNode>> Decode<T>(string field, Func<JsonNode, int, Fin<T>> read)
        => Current.Match<Fin<Envelope<T, JsonNode>>>(
            Some: row => Document.Decode<T, JsonNode>(row.Root, _ => Optional(row.Root[field])
                .ToFin(Fault.Of(RhinoReason.Unreadable, (Address, Field: field)))
                .Bind(node => read(node, row.Version)), row.Version, Version, Minimum),
            None: static () => new Envelope<T, JsonNode>.Absent());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StorableCodec {
    internal const string VersionItem = "Version";
    internal const string KindItem = "Kind";
    internal const string BytesItem = "Bytes";

    public static StorableCodec<T> Json<T>(
        string name,
        int version,
        int minimumVersion = 0,
        Seq<Func<JsonNode, Fin<JsonNode>>> migrations = default) where T : notnull
        => new(name, version, DictionaryCodec.Info<T>(), minimumVersion, migrations);

    internal static Fin<JsonNode> Migrate(string key, JsonNode node, int stored, int current, Seq<Func<JsonNode, Fin<JsonNode>>> migrations) {
        int needed = current - stored;
        return Fault.Unless(needed <= migrations.Count, RhinoReason.Unreadable, (key, Stored: stored, Current: current, Migrations: migrations.Count))
            .Bind(_ => migrations.Skip(migrations.Count - needed).FoldM(node, static (value, step) => step(value)).As());
    }
}
