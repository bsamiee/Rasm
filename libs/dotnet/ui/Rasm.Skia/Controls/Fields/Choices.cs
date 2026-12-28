using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Choices<T>(Bound Owner, Seq<(Key Key, T Item)> Rows, Func<T, Item<T>> Face, Option<Func<T, Key>> Identity, CultureInfo Culture) where T : notnull {
    private readonly HashMap<Key, T> _items = Keyed.Index(Rows);
    private readonly HashMap<T, Key> _keys = Keyed.Index(Rows.Map(static row => (row.Item, row.Key)));

    internal static Seq<T> Stated
        => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => toSeq(held.Map(static item => item.Item).OfType<T>()),
            StateShape.Cases { Instances: var held } => toSeq(held.OfType<T>()),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        };

    internal Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;
    internal Option<Key> Hover { get; init; }
    internal Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }

    internal static Choices<T> Of(Bound owner, Seq<T> offered, Func<T, Item<T>> face, CultureInfo culture, Option<Func<T, Key>> identity = default) {
        Option<Func<T, Key>> identify = identity || Item<T>.Identifier;
        return new(owner, toSeq(offered.Distinct().Map((item, index) => (Key: identify.Map(id => id(item)).IfNone(() => item switch {
            Key key => key,
            string name => new Key.Named(name),
            Enum named => new Key.Named(named.ToString()),
            _ => new Key.Ordinal((uint)index),
        }).Under(owner.Key), Item: item)).DistinctBy(static row => row.Key)).Strict(), item => face(item).In(culture), identify, culture);
    }

    // --- [LOOKUP]

    internal Seq<Key> Keys => Rows.Map(static row => row.Key).Strict();

    internal Option<T> Find(Key key) => _items.Find(key);

    internal Option<Key> KeyOf(T item) => Identity.Map(id => id(item).Under(Owner.Key)).Filter(_items.ContainsKey) || _keys.Find(item);

    internal Option<T> Named(string typed)
        => Rows.Map(static row => row.Item).Find(item => Culture.CompareInfo.Compare(Face(item).Name, typed, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) is 0);

    internal Fin<T> Resolved(string typed)
        => (Named(typed) || Some(Search.Of(typed)).Filter(static find => !find.Terms.IsEmpty).Bind(find => Found(find).Head)).ToFin(Fault.Of(SkiaReason.Missing, typed));

    private Seq<T> Found(Search find) => Rows.Map(static row => row.Item).Filter(item => find.Matches(Face(item), Culture));

    // --- [LIST]

    internal CollectionView<T> Arranged(Arrangement arrangement, Search find)
        => new(Bound.ReadOnly(Owner.Key, Owner.Name, Rows.Map(static row => row.Item)), Face, item => KeyOf(item).IfNone(Owner.Key)) {
            Arrangement = arrangement, Find = find, Hover = Hover, Hovered = Hovered, Pictures = Pictures,
        };

    internal CollectionView<T> Picking(Search find, Option<T> chosen, Func<T, IO<Unit>> pick)
        => Arranged(new Arrangement.List { ScrollChosenIntoView = true }, find) with {
            Chosen = Some(Bound.ReadOnly<Selection>(Owner.Key, Owner.Name, new Selection.One(chosen.Bind(KeyOf)))),
            Activated = Some(pick),
        };

    internal FieldList Listing(Option<T> chosen, Func<T, IO<Unit>> pick)
        => new(() => Picking(Search.Everything, chosen, pick)) {
            Matching = Some<Func<string, Option<View>>>(typed => Some(Search.Of(typed)).Filter(find => Found(find) switch {
                [] => false,
                [var only] => !string.Equals(Face(only).Name, typed, StringComparison.Ordinal),
                _ => true,
            }).Map<View>(find => Picking(find, Named(typed), pick))),
        };

    // --- [FACES]

    internal static View Drawn(Item<T> item, Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures) {
        View face = item.Picture.Map(picture => LivePicture.Pictured(picture, pictures)).IfNone(() => new View.Flex(PhysicalAxis.Horizontal,
            item.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq()
            + Seq<View>(new View.Text(item.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + item.Note.Map<View>(static note => new View.Text(note) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Center,
        });
        return face with { Spoken = face.Spoken.Combine(Accessible.Derived with { Label = item.Name, Help = item.Note }) };
    }
}
