using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TokenField<T>(Bound<Seq<T>> Value) : View.Component where T : notnull {
    public Option<Seq<T>> Offered { get; init; }
    public Func<T, Item<T>> Face { get; init; } = static value => Item.Named(unit, value);
    public Option<string> Placeholder { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictures { get; init; } = static _ => None;

    public override View Drawn(Context context) {
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        Func<T, Key> identify = Item<T>.Identifier.IfNone(static () => static item => Item.KeyOf(item));
        Seq<(Key Key, T Item)> Tokens(Seq<T> held) => held.Fold((Counts: HashMap<Key, uint>(), Tokens: Seq<(Key, T)>()), (state, item) => {
            Key identity = identify(item);
            uint count = state.Counts.Find(identity).IfNone(0u);
            return (state.Counts.AddOrUpdate(identity, count + 1u), state.Tokens.Add((new Key.Ordinal(count).Under(identity), item)));
        }).Tokens;
        Seq<T> items = Value.Value.IfNone([]);
        Seq<(Key Key, T Item)> tokens = Tokens(items).Strict();
        Seq<Key> keys = tokens.Map(static token => token.Key).Strict();
        HashSet<Key> window = toHashSet(keys);
        HashSet<Key> taken = toHashSet(items.Map(identify));
        Choices<T> choices = Choices<T>.Of(Value,
            (Offered.IfNone(static () => Choices<T>.Stated) + (Value.Domain is Domain<Seq<T>>.Text { Rules.Suggestions: var suggestions }
                ? suggestions.Choose(static text => text is T held ? Some(held) : None) : [])).Filter(item => !taken.Contains(identify(item))),
            Face, culture) with { Pictures = Pictures };
        IO<Unit> Added(T item) => Value.Edited(new Edit<Seq<T>>(EditPhase.Commit, current => current.Add(item)));
        IO<Unit> Removed(Key token) => Value.Edited(new Edit<Seq<T>>(EditPhase.Commit,
            current => Tokens(current).Filter(held => held.Key != token).Map(static held => held.Item)));
        Part.Choose choose = new(keys) {
            Order = Value.Settable ? Some(Value.Focused(current => Some(Tokens(current).Map(static token => token.Key)),
                (current, order) => Keyed.Reordered(Tokens(current), static token => token.Key, window, order).Map(static token => token.Item))) : None,
            Ordered = Value.Settable,
            Removable = Value.Settable,
        };
        View chips = choose.Drawn(member => new Flex(PhysicalAxis.Horizontal, tokens.Map(token => {
            Item<T> face = choices.Face(token.Item);
            return member(new Flex(PhysicalAxis.Horizontal, Choices<T>.Drawn(face with { Note = None }, Pictures).Cons(Value.Settable
                ? Seq<View>(Buttons.Dismiss(new Key.Named("Remove").Under(token.Key), Readout.Words.Write(culture, "Item.Remove", ("item", face.Name)), Removed(token.Key)))
                : [])) {
                Align = UnitPoint.Center,
                Style = StyleRole.Chip,
                Spoken = Accessible.Derived with { Role = AccessRole.ListItem, Label = face.Name, Help = face.Note },
            }, token.Key);
        })) { Wraps = true, Gap = Gap.Row });
        View entry = (TextField.Projected(Value with { Key = new Key.Named(nameof(TextField)).Under(Value.Key) }, static _ => "",
            (held, typed) => Read(typed).Map(item => held.IfNone([]).Add(item)), previews: false) with {
            Placeholder = items.IsEmpty ? Placeholder : None,
        }).WithState(StyleState.Borderless);
        return new FieldFrame(Value, [chips, .. Value.Settable ? Seq(entry) : []]) {
            Wraps = true,
            Opens = choices.Rows.IsEmpty ? None : choices.Listing(None, Added),
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }.Drawn(culture);

        Fin<T> Read(string typed) => typed is T text ? choices.Named(typed).IfNone(text) : choices.Resolved(typed);
    }
}
