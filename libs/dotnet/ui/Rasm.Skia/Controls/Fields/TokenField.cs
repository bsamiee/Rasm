using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TokenField<T>(Bound<Seq<T>> Value) : View.Component where T : notnull {
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);

    public override View Drawn(Context context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Item<T> Labeled(T item) => Face(item).In(culture);
        Seq<T> items = Value.Value.IfNone([]);
        Func<T, Key> identify = Item<T>.Identifier.IfNone(static () => static item => Item.KeyOf(item));
        Seq<(Key Key, T Value)> Indexed(Seq<T> current) => current.Fold((Counts: HashMap<Key, uint>(), Tokens: Seq<(Key, T)>()), (state, item) => {
            Key identity = identify(item);
            uint count = state.Counts.Find(identity).IfNone(0u);
            return (state.Counts.AddOrUpdate(identity, count + 1u), state.Tokens.Add((new Key.Ordinal(count).Under(identity), item)));
        }).Tokens;
        Seq<(Key Key, T Value)> rows = Indexed(items);
        Seq<Key> keys = rows.Map(static row => row.Key).Strict();
        HashSet<Key> window = toHashSet(keys);
        Seq<T> offered = Offered.IfNone(static () => StateShape.Of<T>() switch {
            StateShape.Choice { Items: var held } => toSeq(held.Map(static item => item.Item).OfType<T>()),
            StateShape.Cases { Instances: var held } => toSeq(held.OfType<T>()),
            StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        });
        Part.Choose choose = new(keys) {
            Order = Value.Settable ? Some(Value.Focused(current => Some(Indexed(current).Map(static row => row.Key)),
                (current, order) => Keyed.Reordered(Indexed(current), static row => row.Key, window, order).Map(static row => row.Value))) : None,
            Ordered = Value.Settable,
            Removable = Value.Settable,
        };
        return (new Flex(PhysicalAxis.Horizontal,
            Seq(choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, rows.Map(row => member(
                Chip(Labeled(row.Value), row.Key, culture, Value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current =>
                    Indexed(current).Filter(token => token.Key != row.Key).Map(static token => token.Value)))), row.Key))) { Wraps = true, Gap = Gap.Row }))
            + (Value.Settable ? Seq(new TextField(Entry(items, offered, Labeled, culture)).WithState(StyleState.Borderless)) : [])) {
            Wraps = true,
            Gap = Gap.Row,
            Style = StyleRole.Field,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.List },
        }).Showing(Value);
    }

    private Flex Chip(Item<T> face, Key key, CultureInfo culture, IO<Unit> remove)
        => new(PhysicalAxis.Horizontal,
            face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq<View>(new Text(face.Name) { Role = TypeRole.Body, MaxLines = 1 })
            + (Value.Settable
                ? Seq(Buttons.Dismiss(new Key.Named("Remove").Under(key), Readout.Words.Write(culture, "Item.Remove", ("item", face.Name)), remove))
                : [])) {
            Align = UnitPoint.Center,
            Style = StyleRole.Chip,
            Spoken = Accessible.Derived with { Role = AccessRole.ListItem, Label = face.Name, Help = face.Note },
        };

    private Bound<string> Entry(Seq<T> items, Seq<T> offered, Func<T, Item<T>> labeled, CultureInfo culture)
        => new(new Key.Named(nameof(Offered)).Under(Value.Key), Value.Name, Some(""), edit => when(edit.Phase == EditPhase.Commit, Value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current =>
                from typed in edit.Change("")
                let trimmed = typed.Trim()
                from nonEmpty in Fault.Unless(trimmed.Length > 0, SkiaReason.Missing, typed)
                from item in (offered.Find(held => culture.CompareInfo.Compare(labeled(held).Name, trimmed, CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace) is 0)
                        || (trimmed is T text ? Some(text) : None))
                    .ToFin(Fault.Of(SkiaReason.Missing, trimmed))
                select current.Add(item)))).As()) {
            Settable = Value.Settable,
            Domain = new Domain<string>.Text(new TextRules {
                Suggestions = offered.Filter(held => !items.Exists(item => EqDefault<T>.Equals(item, held))).Map(held => labeled(held).Name)
                    + Value.Domain switch {
                        Domain<Seq<T>>.Text { Rules: var rules } => rules.Suggestions,
                        Domain<Seq<T>>.Any or Domain<Seq<T>>.Measured or Domain<Seq<T>>.Offered or Domain<Seq<T>>.File => [],
                    },
            }),
        };
}
