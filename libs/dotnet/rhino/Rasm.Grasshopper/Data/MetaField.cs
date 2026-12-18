using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Types.Colour;
using Grasshopper2.Types.Numeric;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MetaField<T>(MetaName Name) where T : notnull {
    public Option<T> Read(MetaData? meta) => DecodeEntry(meta, typeof(T)).ToOption().Bind(static value => value.Map(static held => (T)held));

    public Fin<T> Required(MetaData? meta)
        => DecodeEntry(meta, typeof(T)).Bind(value => value.ToFin(Fault.Of(RhinoReason.Missing, Name))).Map(static held => (T)held);

    internal Fin<Option<object>> DecodeEntry(MetaData? meta, Type type)
        => meta?[Name]?.IntendedData switch {
            null => Fin.Succ<Option<object>>(None),
            IPear pear when type != typeof(object) && type.IsInstanceOfType(pear) => Fin.Succ(Some<object>(pear)),
            IPear { Item: var value } => Decoded(value, type),
            var held => Decoded(held, type),
        };

    private Fin<Option<object>> Decoded(object value, Type type)
        => value switch {
            byte[] bytes when type.IsInstanceOfType(bytes) => Fin.Succ(Some<object>(bytes.ToArray())),
            Colour colour when type == typeof(Eto.Drawing.Color) => Fin.Succ(Some<object>(colour.ToEto())),
            Colour colour when type == typeof(System.Drawing.Color) => Fin.Succ(Some<object>(System.Drawing.Color.FromArgb(colour.ToEto().ToArgb()))),
            Colour colour when type == typeof(Unicolour) => Fin.Succ(Some<object>(HostValues.ToUnicolour(colour))),
            Angle angle when type == typeof(UnitsNet.Angle) => Fin.Succ(Some<object>(UnitsNet.Angle.FromRadians(Quantities.Exact(angle.Radians)))),
            double number when type == typeof(float) && number.Equals((double)(float)number) => Fin.Succ(Some<object>((float)number)),
            _ when type.IsInstanceOfType(value) => Fin.Succ(Some(value)),
            _ => Fault.Of(RhinoReason.Mismatched, (Name, Actual: value.GetType(), Expected: type)),
        };

    public Fin<MetaData> Write(MetaData meta, T value, MergeBehaviour merge = MergeBehaviour.Overwrite)
        => Encoded(value).Map(entry => meta.Merge(new MetaData((Name, entry)), merge));

    internal Fin<MetaValue> Encoded(T value)
        => MetaValue.TryCreate(value switch {
            byte[] bytes => bytes.ToArray(),
            Unicolour colour => HostValues.ToColour(colour),
            System.Drawing.Color colour => Colour.FromGdi(colour),
            UnitsNet.Angle angle => Angle.FromRadians(angle.Radians.ToDouble()),
            _ => (object)value,
        }, out MetaValue entry, out string failure)
            ? entry
            : Fault.Of(RhinoReason.Declined, Name.ToString(), inner: Error.New(failure));

    public Fin<Pear<TItem>> On<TItem>(Pear<TItem> pear, T value) => Write(pear.Meta ?? MetaData.Empty, value).Map(pear.WithMeta);

    public Fin<Tree<TItem>> On<TItem>(Tree<TItem> tree, Func<Site, Pear<TItem>, Fin<T>> value, CancellationToken cancellationToken = default) where TItem : notnull
        => tree.MapPears<TItem>((site, pear) => value(site, pear).Bind(held => On(pear, held)), cancellationToken);
}

public sealed record Tagged<T, TMeta>(T Value, TMeta Meta) where T : notnull where TMeta : notnull {
    internal MetaData Kept { get; init; } = MetaData.Empty;

    public Fin<Pear<T>> ToPear()
        => from fields in Tagged.Fields<TMeta>.Validated
           from edits in fields.Traverse(field => ShapeArchive.Held(field.Member, Meta).Traverse(field.Field.Encoded).As()
               .Map(value => (field.Field.Name, Value: value))).As()
           let additions = edits.Choose(static row => row.Value.Map(value => (row.Name, value))).ToArray()
           let remaining = Kept.Remove([.. edits.Filter(static row => row.Value.IsNone).Map(static row => row.Name)]) ?? MetaData.Empty
           select Garden.Pear(Value, additions.Length == 0 ? remaining : remaining.Merge(new MetaData(additions), MergeBehaviour.Overwrite));
}

public static class Tagged {
    public static Fin<Tagged<T, TMeta>> Of<T, TMeta>(Pear<T> pear) where T : notnull where TMeta : notnull
        => from fields in Fields<TMeta>.Validated
           from decoded in fields.Traverse(row => row.Field.DecodeEntry(pear.Meta,
                   row.Member.Shape is StateShape.Maybe { Inner: var inner } ? inner.Type : row.Member.Shape.Type)
               .Map(value => value.Map(held => (row.Member.Key, held)))).As()
           let byKey = toHashMap(decoded.Choose(static row => row))
           from meta in StateShape.Of<TMeta>().Built<TMeta>(member => byKey.Find(member.Key))
           select new Tagged<T, TMeta>(pear.Item, meta) { Kept = pear.Meta ?? MetaData.Empty };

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

        internal static Fin<Seq<(StateMember Member, MetaField<object> Field)>> Validated { get; } = Conversions.Unique(All, static row => row.Field.Name);
    }
}
