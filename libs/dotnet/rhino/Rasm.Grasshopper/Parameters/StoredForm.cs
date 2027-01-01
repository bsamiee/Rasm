using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.RhinoCommon;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StoredValue {
    private readonly Option<Value> _item;
    private readonly Option<Node> _branch;

    public int Version { get; }

    internal StoredValue(IReader reader, Name name, int version)
        => (Version, _item, _branch) = (version, Optional(reader.FindItem(name)), Optional(reader.FindReader(name) as Node).Map(StoredForm.Copy));

    public Fin<Unit> Write(IWriter writer, Name name)
        => Try.lift(() => {
            _ = _item.Iter(value => writer.AddItem(new Item(name, value)));
            _ = _branch.Iter(node => ignore(StoredForm.Added(writer.CreateWriter(name), node)));
            return StoredForm.Numbered(writer, name, Version);
        }).Run();
}

public sealed record StoredForm<T>(Func<IWriter, Name, T, Fin<Unit>> Encode, Func<IReader, Name, Fin<T>> Decode) where T : notnull {
    private static readonly ConditionalWeakTable<object, StoredValue>? s_newer = typeof(T).IsValueType ? null : [];

    private Func<IReader, Name, int, Fin<T>> Earlier { get; init; } = static (_, name, stored) => Fault.Of(RhinoReason.Unsupported, (name, stored));
    public int Version { get; init; } = 1;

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

    public Fin<Unit> Write(IWriter writer, Name name, T value)
        => s_newer is { } values && values.TryGetValue(value, out StoredValue? newer) && newer.Version > Version ? newer.Write(writer, name) : Try.lift(() => {
            Node staged = Node.Create(writer.Name);
            return Encode(staged, name, value).Map(_ => StoredForm.Numbered(staged, name, Version)).Map(_ => StoredForm.Added(writer, staged));
        }).Run();

    public Fin<Envelope<T, StoredValue>> Open(IReader reader, Name name) => Try.lift(() => Opened(reader, name)).Run();

    public Fin<T> Read(IReader reader, Name name)
        => Try.lift(() => Opened(reader, name).Bind(Fin<T> (envelope) => envelope switch {
            Envelope<T, StoredValue>.Decoded { Value: var value } => value,
            Envelope<T, StoredValue>.Absent => Fault.Of(RhinoReason.Missing, name),
            Envelope<T, StoredValue>.Newer { Raw: var raw } => Decode(reader, name)
                .Map(value => fun(() => s_newer?.AddOrUpdate(value, raw))().Return(value))
                .MapFail(error => Fault.Of(RhinoReason.Unsupported, (name, Stored: raw.Version, Current: Version), inner: error)),
        })).Run();

    private Fin<Envelope<T, StoredValue>> Opened(IReader reader, Name name)
        => !reader.HasItemOrNode(name) ? new Envelope<T, StoredValue>.Absent()
            : StoredForm.Numbered(reader, name).Bind(Fin<Envelope<T, StoredValue>> (stored) => stored > Version
                ? new Envelope<T, StoredValue>.Newer(new StoredValue(reader, name, stored))
                : Decoded(reader, name, stored).Map<Envelope<T, StoredValue>>(static value => new Envelope<T, StoredValue>.Decoded(value)));
}

internal sealed record StoredTree<T>(Tree<T> Read, Node Data) where T : notnull {
    private static readonly Name s_type = new("τ");
    private static readonly Name s_nulls = new("νκ");

    internal static Option<StoredTree<T>> Open(Parameter<T> owner, IReader reader, Func<Tree<T>, Tree<T>> opened) {
        Option<Node> data = Optional(reader.FindReader(nameof(owner.PersistentData)) as Node);
        owner.PersistentData = opened(data.Filter(_ => owner.PersistentData.PathCount is 0).Bind(static node => Optional(Garden.ReadTree<T>(node))).IfNone(owner.PersistentData));
        return data.Filter(static node => TypeDefinition.Assistant<T>().IsSome && (!node.HasItem(s_type) || node.Type(s_type) is not { } stored || stored == typeof(T)))
            .Map(node => new StoredTree<T>(owner.PersistentData, StoredForm.Copy(node)));
    }

    internal Unit Restore(IWriter writer, Tree<T> tree)
        => Optional((writer as Node)?.FindNode(nameof(Parameter<>.PersistentData))).Iter(written => (
            from branch in toSeq(written.Nodes).Filter(static branch => branch.Name.IsIndexed)
            from at in Conversions.Present(Read.Paths.Index(tree.Paths[branch.Name.Index])).ToSeq()
            from stored in Optional(Data.FindNode(branch.Name.WithIndex(at))).ToSeq()
            let twig = tree.Twigs[branch.Name.Index]
            let read = Read.Twigs[at]
            let unchanged = ReferenceEquals(twig, read)
            where unchanged || (!branch.HasItem(Garden.BulkItemsName) && !stored.HasItem(Garden.BulkItemsName))
            let kept = unchanged ? null : twig.Pears.Zip(read.Pears, Unchanged).ToArray()
            let nulls = kept is { } mask && twig.NullCount > 0 ? twig.NullCount - Enumerable.Range(0, mask.Length)
                .Count(index => mask[index] && twig.NullAt(index) && stored.HasItemOrNode(Garden.BulkItemsName.WithIndex(index))) : 0
            select (Branch: branch, Stored: stored, Kept: kept, Nulls: nulls))
            .Strict().Iter(row => {
                written.RemoveNode(row.Branch.Name);
                Node target = written.EmitNode(row.Branch.Name);
                bool Kept(Name name) => row.Kept is null || (name.IsIndexed && name.Index < row.Kept.Length && row.Kept[name.Index]);
                _ = StoredForm.Added(target, row.Branch, name => name != s_nulls && !Kept(name));
                _ = StoredForm.Added(target, row.Stored, Kept);
                _ = Conversions.Present(row.Nulls > 0, row.Nulls).Iter(count => target.Integer32(s_nulls, count));
            }));

    private static bool Unchanged(Pear<T>? next, Pear<T>? prior)
        => next is null ? prior is null : prior is not null && EqualityComparer<T>.Default.Equals(next.Item, prior.Item) && MetaData.Equals(next.Meta, prior.Meta);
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
                from kind in ShapeArchive.Field<string>(node, s_kind, DataType.String)
                    .Bind(key => CodecKind.TryGet(key, out CodecKind? known) ? Fin.Succ(known) : Fault.Of(RhinoReason.Unreadable, (name, key)))
                from bytes in ShapeArchive.Field<byte[]>(node, s_bytes, DataType.Byte)
                from value in codec.Decode(new EncodedBytes(kind, bytes))
                select value);

    // --- [ARCHIVES]

    internal static Node Copy(Node content) {
        Node copy = Node.Create(content.Name);
        return Added(copy, content).Return(copy);
    }

    internal static Unit Added(IWriter writer, Node content, Func<Name, bool>? include = null) {
        _ = toSeq(include is null ? content.Items : content.Items.Where(item => include(item.Name))).Iter(writer.AddItem);
        return toSeq(include is null ? content.Nodes : content.Nodes.Where(node => include(node.Name))).Iter(writer.AddNode);
    }

    internal static Unit Numbered(IWriter writer, Name name, int version)
        => version is 1 ? unit : fun(() => writer.Integer32(VersionOf(name), version))();

    internal static Fin<int> Numbered(IReader reader, Name name) {
        Name version = VersionOf(name);
        return reader.HasItemOrNode(version) ? ShapeArchive.Field<int>(reader, version, DataType.Integer32) : 1;
    }

    private static Name VersionOf(Name name) => new($"{name.Label}.{nameof(StoredValue.Version)}", name.Index);
}
