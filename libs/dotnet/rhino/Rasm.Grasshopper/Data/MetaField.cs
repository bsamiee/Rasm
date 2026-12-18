using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Rasm.RhinoCommon.Documents;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MetaField<T>(MetaName Name) where T : notnull {
    public Option<T> Read(MetaData? meta)
        => Optional(meta?[Name]?.IntendedData).Bind(static data => data switch {
            IPear { Item: T value } => Some(value),
            T value => Some(value),
            _ => None,
        });

    public Fin<MetaData> Write(MetaData meta, T value, MergeBehaviour merge = MergeBehaviour.Overwrite)
        => MetaValue.TryCreate(value, out MetaValue entry, out string failure)
            ? meta.Merge(new MetaData((Name, entry)), merge)
            : Fault.Of(RhinoReason.Declined, Name.ToString(), inner: Error.New(failure));

    public Fin<Pear<TItem>> On<TItem>(Pear<TItem> pear, T value) => Write(pear.Meta ?? MetaData.Empty, value).Map(pear.WithMeta);
}

public sealed record Tagged<T, TMeta>(T Value, TMeta Meta) where T : notnull where TMeta : notnull {
    internal MetaData Kept { get; init; } = MetaData.Empty;

    public Fin<Pear<T>> ToPear()
        => Tagged.Fields<TMeta>.All
            .FoldM(Kept, (meta, field) => ShapeArchive.Held(field.Member, Meta).Match(
                Some: value => field.Field.Write(meta, value),
                None: Fin<MetaData> () => meta.Remove([field.Field.Name]) ?? MetaData.Empty))
            .As()
            .Map(meta => Garden.Pear(Value, meta));
}

public static class Tagged {
    public static Fin<Tagged<T, TMeta>> Of<T, TMeta>(Pear<T> pear) where T : notnull where TMeta : notnull
        => StateShape.Of<TMeta>().Built<TMeta>(member => Fields<TMeta>.ByKey.Find(member.Key).Bind(field => field.Read(pear.Meta)))
            .Map(meta => new Tagged<T, TMeta>(pear.Item, meta) { Kept = pear.Meta ?? MetaData.Empty });

    internal static class Fields<TMeta> where TMeta : notnull {
        internal static Seq<(StateMember Member, MetaField<object> Field)> All { get; } = StateShape.Of<TMeta>() switch {
            StateShape.Record { Members: var members } => members.Choose(static member => member.Key switch {
                Key.Named { Name: var name } when string.Equals(member.Name, StateShape.Worded(name),
                    StringComparison.Ordinal) => Some((Member: member, Field: new MetaField<object>(name))),
                Key.Named => Some((Member: member, Field: new MetaField<object>(member.Name))),
                Key.Ordinal or Key.Position or Key.Slot or Key.Path => None,
            }).Strict(),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

        internal static HashMap<Key, MetaField<object>> ByKey { get; } = toHashMap(All.Map(static row => (row.Member.Key, row.Field)));
    }
}
