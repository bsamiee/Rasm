using System.Runtime.CompilerServices;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StoredValue {
    private readonly Option<Value> _item;
    private readonly Option<Node> _branch;

    public int Version { get; }

    internal StoredValue(IReader reader, Name name, int version)
        => (Version, _item, _branch) = (version, Optional(reader.FindItem(name)), Optional(reader.FindReader(name) as Node).Map(node => {
            Node copy = Node.Create(name);
            _ = StoredForm.Added(copy, node);
            return copy;
        }));

    public Fin<Unit> Write(IWriter writer, Name name)
        => Try.lift(() => {
            _ = _item.Iter(value => writer.AddItem(new Item(name, value)));
            _ = _branch.Iter(node => ignore(StoredForm.Added(writer.CreateWriter(name), node)));
            return StoredForm.Numbered(writer, name, Version);
        }).Run();
}

public sealed record StoredForm<T>(Func<IWriter, Name, T, Fin<Unit>> Encode, Func<IReader, Name, Fin<T>> Decode) where T : notnull {
    private static readonly ConditionalWeakTable<object, StoredValue> s_newer = [];

    private Func<IReader, Name, int, Fin<T>> Earlier { get; init; } = static (_, name, stored) => Fault.Of(RhinoReason.Unsupported, (name, stored));

    public int Version { get; init; } = 1;

    // --- [VERSIONS]

    public StoredForm<TNext> Then<TNext>(Func<T, Fin<TNext>> change, StoredForm<TNext>? next = null) where TNext : notnull
        => (next ?? StoredForm.Of<TNext>()) with {
            Version = Version + 1,
            Earlier = (reader, name, stored) => Decoded(reader, name, stored).Bind(change),
        };

    private Fin<T> Decoded(IReader reader, Name name, int stored)
        => stored.CompareTo(Version) switch {
            0 => Decode(reader, name),
            < 0 => Earlier(reader, name, stored),
            > 0 => Fault.Of(RhinoReason.Unsupported, (name, Stored: stored, Current: Version)),
        };

    // --- [WRITING]

    public Fin<Unit> Write(IWriter writer, Name name, T value)
        => s_newer.TryGetValue(value, out StoredValue? newer) ? newer.Write(writer, name) : Try.lift(() => {
            Node staged = Node.Create(writer.Name);
            return Encode(staged, name, value).Map(_ => StoredForm.Numbered(staged, name, Version)).Map(_ => StoredForm.Added(writer, staged));
        }).Run();

    // --- [READING]

    public Fin<Envelope<T, StoredValue>> Open(IReader reader, Name name) => Try.lift(() => Opened(reader, name)).Run();

    public Fin<T> Read(IReader reader, Name name)
        => Try.lift(() => Opened(reader, name).Bind(Fin<T> (envelope) => envelope switch {
            Envelope<T, StoredValue>.Decoded { Value: var value } => value,
            Envelope<T, StoredValue>.Absent => Fault.Of(RhinoReason.Missing, name),
            Envelope<T, StoredValue>.Newer { Raw: var raw } => Decode(reader, name)
                .Map(value => fun(() => s_newer.AddOrUpdate(value, raw))().Return(value))
                .MapFail(error => Fault.Of(RhinoReason.Unsupported, (name, Stored: raw.Version, Current: Version), inner: error)),
        })).Run();

    private Fin<Envelope<T, StoredValue>> Opened(IReader reader, Name name)
        => !reader.HasItemOrNode(name) ? new Envelope<T, StoredValue>.Absent()
            : StoredForm.Numbered(reader, name).Bind(Fin<Envelope<T, StoredValue>> (stored) => stored > Version
                ? new Envelope<T, StoredValue>.Newer(new StoredValue(reader, name, stored))
                : Decoded(reader, name, stored).Map<Envelope<T, StoredValue>>(static value => new Envelope<T, StoredValue>.Decoded(value)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoredForm {
    private static readonly Name s_kind = new(nameof(EncodedBytes.Kind));
    private static readonly Name s_bytes = new(nameof(EncodedBytes.Bytes));

    // --- [FORMS]

    public static StoredForm<T> Of<T>() where T : notnull => ShapeArchive.Forms<T>.Stored;

    public static StoredForm<T> Encoded<T>(StoreCodec<T> codec) where T : notnull
        => new(
            (writer, name, value) => codec.Encode(value).Map(encoded => {
                IWriter node = writer.CreateWriter(name);
                node.String(s_kind, encoded.Kind.Key);
                node.Integer8Array(s_bytes, encoded.Bytes.ToArray());
                return unit;
            }),
            (reader, name) =>
                from node in ShapeArchive.Child(reader, name)
                from kind in ShapeArchive.Field(node, s_kind, DataType.String, node.String)
                    .Bind(key => CodecKind.TryGet(key, out CodecKind? known) ? Fin.Succ(known) : Fault.Of(RhinoReason.Unreadable, (name, key)))
                from bytes in Fault.Unless(node.HasItem(s_bytes), RhinoReason.Missing, s_bytes).Map(_ => node.Integer8Array(s_bytes))
                from value in codec.Decode(new EncodedBytes(kind, bytes))
                select value);

    // --- [ARCHIVES]

    internal static Unit Added(IWriter writer, Node content) {
        _ = toSeq(content.Items).Iter(writer.AddItem);
        return toSeq(content.Nodes).Iter(writer.AddNode);
    }

    internal static Unit Numbered(IWriter writer, Name name, int version)
        => version is 1 ? unit : fun(() => writer.Integer32(VersionOf(name), version))();

    internal static Fin<int> Numbered(IReader reader, Name name) {
        Name version = VersionOf(name);
        return reader.HasItemOrNode(version) ? ShapeArchive.Field(reader, version, DataType.Integer32, reader.Integer32) : 1;
    }

    private static Name VersionOf(Name name) => new($"{name.Label}.{nameof(StoredValue.Version)}", name.Index);
}
