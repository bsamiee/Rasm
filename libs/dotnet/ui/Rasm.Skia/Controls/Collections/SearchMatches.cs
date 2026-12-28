using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Collections;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SearchMatches {

    // --- [QUERIES]

    extension(Search search) {
        internal Search With(Option<Bound<string>> query)
            => query.Bind(static held => held.Value).Map(text => new Search(search.Terms + Search.Of(text).Terms)).IfNone(search);
    }

    extension(Option<Bound<string>> query) {
        internal Option<TextField> Field => query.Map(static asked => new TextField(asked) { Key = Slots.Search.Under(asked.Key), Kind = ControlKind.Search, Clears = true });

        internal View Above(View listed, Option<IO<Unit>> first = default)
            => query.Field.Map<View>(entry => new View.Flex(PhysicalAxis.Vertical, entry with { Submitted = first.Map<Func<string, IO<Unit>>>(static run => _ => run) }, listed) {
                Gap = Gap.Row,
                BoxSizing = listed.BoxSizing,
            }).IfNone(listed);

        internal Option<View> Unfound(CultureInfo culture)
            => query.Bind(static asked => asked.Value).Filter(static text => !Search.Of(text).Terms.IsEmpty)
                .Map<View>(text => new View.Text(Readout.Words.Write(culture, "Search.Nothing", ("words", text.Trim()))) {
                    Role = TypeRole.Note,
                    Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
                });
    }

    // --- [RANKING]

    extension<T>(Seq<T> items) {
        internal Seq<T> Ranked(Func<T, Option<SearchMatch>> matched)
            => toSeq(items.OrderByDescending(item => matched(item).Map(static match => (float)match.Score).IfNone(float.NegativeInfinity))).Strict();
    }

    // --- [FACTS]

    extension(SearchMatch match) {
        internal View Meter => new View.Layers(View.Empty, ValueTrack.Bar.Filled(match.Score, StyleRole.Span)) { Align = UnitPoint.BottomLeading }.Grown();

        internal string Said(CultureInfo culture)
            => new QuantityFormat(culture).Listed(Percent(match.Score, culture).Cons(match.Facts.Map(fact => string.Join(' ', fact.Text.Cons(fact.Share.Map(share => Percent(share, culture)).ToSeq())))));

        internal Option<View> Explained(Search asked, CultureInfo culture, Func<SearchFact, Option<IO<Unit>>> followed)
            => match.Facts.IsEmpty ? None : Some<View>(new View.Overflowing(PhysicalAxis.Horizontal, match.Facts.Map(fact => Shown(fact, asked, culture, followed(fact))),
                hidden => CommandAppearance.Badge($"+{culture.Figure(hidden.Count)}") with { Behavior = Behavior.None with { Help = match.Reasons(asked, culture) } }));

        internal Option<View> Reasons(Search asked, CultureInfo culture)
            => match.Facts.IsEmpty ? None : Some<View>(new View.Flex(PhysicalAxis.Vertical, match.Facts.Map(fact => Shown(fact, asked, culture, None))) { Gap = Gap.Inner });
    }

    private static View Shown(SearchFact fact, Search asked, CultureInfo culture, Option<IO<Unit>> followed)
        => new View.Flex(PhysicalAxis.Horizontal,
            fact.Color.Map(static color => ColorPicker.Patch(color) with {
                BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength { Icons = 1f }), new Sizing.Fixed(new StyleLength { Icons = 1f })),
            }).ToSeq()
            + Seq<View>(new View.Text(asked.Marked(fact.Text, culture)) { Role = TypeRole.Note, MaxLines = 1 })
            + fact.Share.Map<View>(share => new View.Text(Percent(share, culture)) { Role = TypeRole.Value, MaxLines = 1 }).ToSeq()) {
            Align = UnitPoint.Leading,
            Gap = Gap.Inner,
            Style = followed.IsSome ? StyleRole.Link : StyleRole.Caption,
            Behavior = Behavior.None with { Interaction = followed.Map<Interaction>(static run => new Interaction.Press(_ => run)) },
        };

    private static string Percent(Fraction share, CultureInfo culture) => new QuantityFormat(culture).Write(Scale.Percent.Notation, (float)share);
}
