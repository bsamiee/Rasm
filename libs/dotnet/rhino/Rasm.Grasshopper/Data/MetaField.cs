using System.ComponentModel.DataAnnotations;
using System.Reflection;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MetaField<T>(MetaName Name) where T : notnull {
    public Option<T> Read(MetaData? meta)
        => meta?[Name]?.IntendedData switch {
            T value => value,
            IPear { Item: T value } => value,
            _ => None,
        };

    public Fin<MetaData> Write(MetaData meta, T value, MergeBehaviour merge = MergeBehaviour.Overwrite)
        => MetaValue.TryCreate(value, out MetaValue entry, out string failure)
            ? meta.Merge(new MetaData((Name, entry)), merge)
            : Fault.Of(RhinoReason.Declined, Name.ToString(), inner: Error.New(failure));

    public Fin<Pear<TItem>> On<TItem>(Pear<TItem> pear, T value) => Write(pear.Meta ?? MetaData.Empty, value).Map(pear.WithMeta);
}

public sealed record Tagged<T, TMeta>(T Value, TMeta Meta) where T : notnull where TMeta : notnull {
    private static readonly Seq<(StateMember Member, MetaName Field)> s_fields = StateShape.Of<TMeta>() switch {
        StateShape.Record { Members: var members } => members.Choose(static member => member.Key switch {
            Key.Named { Name: var name } => Some((Member: member, Field: MetaName.Parse(Labelled(name)))),
            Key.Ordinal or Key.Handle or Key.Path => None,
        }),
        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
    };

    private MetaData Kept { get; init; } = MetaData.Empty;

    public static Fin<Tagged<T, TMeta>> Of(Pear<T> pear)
        => from built in ShapeArchive.Built(StateShape.Of<TMeta>(), member => s_fields
               .Find(field => field.Member == member)
               .Bind(field => Optional(pear.Meta?[field.Field]?.IntendedData))
               .Map(static data => data is IPear { Item: { } item } ? item : data))
           from meta in Conversions.Cast<TMeta>(built, typeof(TMeta))
           select new Tagged<T, TMeta>(pear.Item, meta) { Kept = pear.Meta ?? MetaData.Empty };

    public Fin<Pear<T>> ToPear()
        => s_fields
            .Fold(Fin.Succ(Kept), (written, field) => written.Bind(meta => ShapeArchive.Member(Meta, field.Member).Match(
                Some: value => new MetaField<object>(field.Field).Write(meta, value),
                None: () => Fin.Succ(meta - field.Field))))
            .Map(meta => Garden.Pear(Value, meta));

    private static string Labelled(string name)
        => (Optional(typeof(TMeta).GetProperty(name)).Bind(static property => Optional(property.GetCustomAttribute<DisplayAttribute>()))
                || toSeq(typeof(TMeta).GetConstructors())
                    .Bind(static constructor => toSeq(constructor.GetParameters()))
                    .Find(parameter => string.Equals(parameter.Name, name, StringComparison.OrdinalIgnoreCase))
                    .Bind(static parameter => Optional(parameter.GetCustomAttribute<DisplayAttribute>())))
            .Bind(static display => Optional(display.GetName()))
            .IfNone(name);
}
