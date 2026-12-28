using Rasm.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class NavigableText(AccessibilityNode node, Option<TextSession> entering) {
    public Option<TextSession> Session { get; } = entering.Filter(session => session.Field == node.FullPath && !node.Properties.Secret);

    public Option<string> Content
        => Session.Map(static session => session.Selection.Text)
            || node.Properties.Value.Filter(_ => node.Properties.Range.IsNone)
            || node.Properties.Label.Filter(_ => !node.Properties.Secret && node.IsWritten)
            || node.StatusAlone;

    public int Length => Content.Map(static content => content.Length).IfNone(0);
    public bool Navigable => node.HasText && !node.Properties.Secret;
    public bool Selectable => node.Enabled && Navigable && (Session.IsSome || node.Focusable);
    public bool Writable => node.Enabled && Navigable && !node.Properties.ReadOnly && Session.ForAll(static session => !session.ReadOnly);

    public Option<string> Spoken(QuantityFormat format) => Content || node.Properties.Text(format);

    // --- [EDITS]

    public Option<InputEvent> Assign(string text) => Writable ? Some<InputEvent>(new InputEvent.Assign(node.FullPath, text)) : None;

    public Option<InputEvent> Insert(string text)
        => Session.Filter(_ => Writable).Map<InputEvent>(session => new InputEvent.Inserted(text) { Field = session.Field, Revision = session.Revision });

    // --- [SELECTION]

    public Option<TextSelection> Selection => Session.Map(static session => session.Selection) || node.Properties.Selection.Filter(_ => Navigable);

    public (int Start, int End) SelectedRange
        => (from content in Content
            from selection in Selection
            select TextSelection.ClampRange(content, selection.Anchor, selection.Focus)).IfNone((0, 0));

    public Option<InputEvent> Select((int Start, int End) range, Option<CaretAffinity> affinity = default)
        => Selectable
            ? Some<InputEvent>(new InputEvent.SelectText(node.FullPath, range.Start, range.End) {
                Revision = Session.Map(static session => session.Revision),
                Affinity = affinity || Selection.Map(static selection => selection.Affinity),
            }) : None;

    // --- [RANGES]

    public Option<TextGeometry> Geometry => Session.Bind(static session => session.Geometry);

    public Seq<int> Graphemes => Content.Map(static content => TextBoundaries.Graphemes(content)).IfNone([0]);

    public (int Start, int End) Character(int offset, bool previousAtEnd = false) {
        Seq<int> edges = Graphemes;
        int index = int.Clamp(edges.AsSpan().UpperBound(offset) - 1, 0, int.Max(0, edges.Count - (previousAtEnd ? 2 : 1)));
        return (edges[index], edges[int.Min(index + 1, edges.Count - 1)]);
    }

    public Seq<(int Start, int End)> VisibleRanges
        => (from viewport in node.VisibleFrame
            from content in Content
            select Geometry.Filter(static geometry => !geometry.VisualLines.IsEmpty)
                .Map(geometry => geometry.VisibleRanges(viewport)).IfNone(() => [(0, content.Length)])).IfNone([]);

    public Seq<SKRect> Rectangles((int Start, int End) range, Option<CaretAffinity> affinity = default)
        => Session.Map(session => session.Geometry.Map(geometry => range.Start == range.End
                ? Seq(geometry.CaretAt(range.Start, affinity.IfNone(session.Selection.Affinity)).Primary)
                : geometry.SelectionRects(range.Start, range.End))
            .Filter(static rects => !rects.IsEmpty).IfNone(() => [session.FirstLine(range.Start, range.End)])).IfNone([node.Frame]);
}
