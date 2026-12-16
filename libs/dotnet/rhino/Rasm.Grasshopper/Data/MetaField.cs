using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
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
    private static readonly Seq<(StateMember Member, MetaField<object> Field)> s_fields = StateShape.Of<TMeta>() switch {
        StateShape.Record { Members: var members } => members.Choose(static member => member.Key switch {
            Key.Named { Name: var name } when string.Equals(member.Name, StateShape.Worded(name), StringComparison.Ordinal) => Some((Member: member, Field: new MetaField<object>(name))),
            Key.Named => Some((Member: member, Field: new MetaField<object>(member.Name))),
            Key.Ordinal or Key.Position or Key.Handle or Key.Path => None,
        }).Strict(),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
    };

    private static readonly HashMap<Key, MetaField<object>> s_byKey = toHashMap(s_fields.Map(static row => (row.Member.Key, row.Field)));

    private MetaData Kept { get; init; } = MetaData.Empty;

    public static Fin<Tagged<T, TMeta>> Of(Pear<T> pear)
        => StateShape.Of<TMeta>().Built<TMeta>(member => s_byKey.Find(member.Key).Bind(field => field.Read(pear.Meta)))
            .Map(meta => new Tagged<T, TMeta>(pear.Item, meta) { Kept = pear.Meta ?? MetaData.Empty });

    public Fin<Pear<T>> ToPear()
        => s_fields
            .FoldM(Kept, (meta, field) => ShapeArchive.Held(field.Member, Meta).Match(
                Some: value => field.Field.Write(meta, value),
                None: Fin<MetaData> () => meta.Remove([field.Field.Name])))
            .As()
            .Map(meta => Garden.Pear(Value, meta));
}
