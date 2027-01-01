using Rasm.Skia.Interactions;
using Rasm.Typography;

namespace Rasm.Skia.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewComparison {
    internal static Option<TextSelection> Selection(View view) => view.Behavior.Interaction.Bind(Option<TextSelection> (part) => part switch {
        Interaction.Select select => view.Written.Bind(text => select.Share(text.Content)),
        Interaction.Enter enter => enter.CurrentSelection,
        Interaction.Press or Interaction.Choose or Interaction.Drag or Interaction.Navigate or Interaction.Trace or Interaction.Chord or Interaction.Browse => None,
    });

    internal static bool SameView(View prior, View next)
        => ReferenceEquals(prior, next) || (next is View.List or View.Text or View.Image or View.Glyph or View.Native
            && ReferenceEquals(prior.Behavior, next.Behavior) && prior.Equals(next) && (prior, next) switch {
                (View.Text a, View.Text b) => a.Spans.Zip(b.Spans).ForAll(static pair => SameReference(pair.First.Interaction, pair.Second.Interaction)),
                (View.List a, View.List b) => ReferenceEquals(a.Element, b.Element) && SameReference(a.Estimate, b.Estimate) && SameReference(a.ExactExtent, b.ExactExtent),
                _ => true,
            });

    internal static bool SameLook(View prior, View next)
        => ReferenceEquals(prior, next) || (prior.BoxSizing == next.BoxSizing && prior.Style == next.Style && prior.Entrance == next.Entrance
            && (prior, next) switch {
                (View.Text a, View.Text b) => a.Spans == b.Spans && a.Role == b.Role && a.MaxLines == b.MaxLines && a.MaxHeight == b.MaxHeight
                    && a.Truncation == b.Truncation && a.Alignment == b.Alignment && a.KashidaShare == b.KashidaShare && a.VerticalAlignment == b.VerticalAlignment
                    && a.Placeholder == b.Placeholder && Selection(a) == Selection(b),
                (View.Glyph a, View.Glyph b) => a.Icon == b.Icon,
                (View.Image a, View.Image b) => a.Source == b.Source && a.Rules == b.Rules,
                (View.Mark a, View.Mark b) => a.Figure == b.Figure && a.Inspect == b.Inspect && Selection(a) == Selection(b),
                (View.Native a, View.Native b) => a.Control == b.Control,
                (View.Flex a, View.Flex b) => a.Axis == b.Axis && a.Gap == b.Gap && a.Align == b.Align && a.Wraps == b.Wraps && a.Baseline == b.Baseline && a.Views.Count == b.Views.Count,
                (View.Grid a, View.Grid b) => a.Columns == b.Columns && a.Align == b.Align && a.Rows.Count == b.Rows.Count
                    && a.Rows.Zip(b.Rows).ForAll(static pair => pair.First.Count == pair.Second.Count),
                (View.List, View.List) => SameView(prior, next),
                (View.Scroll a, View.Scroll b) => a.Axis == b.Axis && a.Snap == b.Snap && a.Follows == b.Follows && a.KeepsEnd == b.KeepsEnd,
                (View.Layers a, View.Layers b) => a.Align == b.Align && a.Views.Count == b.Views.Count,
                (View.Arranged a, View.Arranged b) => a.Rule == b.Rule && a.Views.Count == b.Views.Count,
                (View.Canvas a, View.Canvas b) => a.Drawing.Equals(b.Drawing),
                (View.Fitted a, View.Fitted b) => a.Along == b.Along && a.Others.Count == b.Others.Count,
                (View.Overflowing a, View.Overflowing b) => a.Axis == b.Axis && a.FromStart == b.FromStart && a.Align == b.Align && a.Kept == b.Kept
                    && a.Views.Count == b.Views.Count && ReferenceEquals(a.Rest, b.Rest),
                (View.Opening a, View.Opening b) => a.Trigger == b.Trigger && a.Tier == b.Tier && a.Side == b.Side && a.Gap == b.Gap && a.Flips == b.Flips,
                (View.Plotted a, View.Plotted b) => a.Plane == b.Plane && a.Guides == b.Guides && a.Views.Count == b.Views.Count
                    && a.Views.Zip(b.Views).ForAll(static pair => pair.First.At == pair.Second.At && pair.First.Covers == pair.Second.Covers && pair.First.Span == pair.Second.Span && pair.First.Align == pair.Second.Align),
                _ => false,
            });

    internal static bool SameReference<T>(Option<T> left, Option<T> right) where T : class
        => ReferenceEquals(left.Case, right.Case);
}
