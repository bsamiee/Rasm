using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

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
        => Current.Filter(row => row.Version > Version).Match(
            Some: row => Fault.Of(RhinoReason.Unreadable, (Address, Stored: row.Version, Current: Version)),
            None: () => edit(this));

    internal Fin<Envelope<T, JsonNode>> Read<T>(Seq<Func<JsonNode, Fin<JsonNode>>> migrations) where T : notnull
        => Decode(DataField, (node, stored) => Migrated(node, stored, migrations)
            .Bind(migrated => DictionaryCodec.Decoded(Address, () => migrated.Deserialize(DictionaryCodec.Info<T>()))));

    internal Fin<Option<string>> Modified<T>(Seq<Func<JsonNode, Fin<JsonNode>>> migrations, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
        => Read<T>(migrations).Bind(current => edit(current.Present)).Bind(next => next.Traverse(Encode).As());

    internal Fin<Envelope<ReadOnlyMemory<byte>, JsonNode>> Bytes
        => Decode(BytesField, (node, _) => Try.lift(() => (ReadOnlyMemory<byte>)Convert.FromBase64String(node.GetValue<string>())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, Address, inner: error)));

    internal Fin<string> Encode<T>(T value) where T : notnull
        => Try.lift(() => JsonSerializer.SerializeToNode(value, DictionaryCodec.Info<T>())).Run()
            .MapFail(error => Fault.Of(RhinoReason.Invalid, Address, inner: error))
            .Bind(node => Optional(node).ToFin(Fault.Of(RhinoReason.Invalid, Address)))
            .Map(node => Encoded(DataField, node));

    internal Fin<string> EncodeBytes(ReadOnlyMemory<byte> bytes) => Encoded(BytesField, Convert.ToBase64String(bytes.Span));

    private Fin<JsonNode> Migrated(JsonNode node, int stored, Seq<Func<JsonNode, Fin<JsonNode>>> migrations) {
        int needed = Version - stored;
        return Fault.Unless(needed <= migrations.Count, RhinoReason.Unreadable, (Address, Stored: stored, Current: Version, Migrations: migrations.Count))
            .Bind(_ => migrations.Skip(migrations.Count - needed).FoldM(node, static (value, step) => step(value)).As());
    }

    private string Encoded(string field, JsonNode value) => new JsonObject { [VersionField] = Version, [field] = value }.ToJsonString(DictionaryCodec.Options);

    private Fin<Envelope<T, JsonNode>> Decode<T>(string field, Func<JsonNode, int, Fin<T>> read)
        => Current.Match(
            Some: row => Document.Decode<T, JsonNode>(row.Root, _ => Optional(row.Root[field])
                .ToFin(Fault.Of(RhinoReason.Unreadable, (Address, Field: field)))
                .Bind(node => read(node, row.Version)), row.Version, Version, Minimum),
            None: static () => new Envelope<T, JsonNode>.Absent());
}
