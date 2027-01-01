using Rasm.Editing.Quantities;
using Rasm.Skia.Hosting;
using Rasm.Skia.Text;
using Rasm.Typography;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Skia.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class NavigableText {
    private readonly AccessibilityNode _node;
    private readonly bool _secret;

    public Option<TextSession> Session { get; }

    public NavigableText(AccessibilityNode node, Option<TextSession> entering) {
        Option<TextSession> current = entering.Filter(session => session.Field == node.FullPath);
        _node = node;
        _secret = node.Properties.Secret || current.Exists(static session => session.Rules.Secret);
        Session = _secret ? None : current;
    }

    public Option<string> Content
        => _secret ? None : Session.Map(static session => session.Selection.Text)
            || _node.Properties.Value.Filter(_ => _node.Properties.Range.IsNone)
            || _node.Properties.Label.Filter(_ => _node.IsWritten)
            || _node.StatusAlone;

    public int Length => Content.Map(static content => content.Length).IfNone(0);
    public bool Navigable => _node.HasText && !_secret;
    public bool Selectable => _node.Enabled && Navigable && (Session.IsSome || _node.Focusable);
    public bool Writable => _node.Enabled && Navigable && !_node.Properties.ReadOnly && Session.ForAll(static session => !session.ReadOnly);

    public Option<string> Spoken(QuantityFormat format) => _secret ? None : Content || _node.Properties.Text(format);

    // --- [EDITS]

    public Option<InputEvent> Assign(string text)
        => Writable ? Session.Map<InputEvent>(session => session.Stamp(new InputEvent.TextInput.Assign(text))) || _node.Act(text) : None;

    public Option<InputEvent> Insert(string text)
        => Session.Filter(_ => Writable).Map<InputEvent>(session => session.Stamp(new InputEvent.Inserted(text)));

    // --- [SELECTION]

    public Option<TextSelection> Selection => Session.Map(static session => session.Selection)
        || _node.Properties.Selection.Filter(selection => Navigable && Content == Some(selection.Text));

    public (int Start, int End) SelectedRange
        => Selection.Map(static selection => selection.Range).IfNone((0, 0));

    public Option<InputEvent> Select((int Start, int End) range, Option<CaretAffinity> affinity = default)
        => Selectable ? Covered(range, affinity).Bind(wanted =>
            Session.Map<InputEvent>(session => session.Stamp(new InputEvent.TextInput.Select(wanted))) || _node.Act(wanted)) : None;

    private Option<TextSelection> Covered((int Start, int End) range, Option<CaretAffinity> affinity)
        => Content.Map(content => new TextSelection(content).WithGraphemeRange(range.Start, range.End,
            affinity || Selection.Filter(held => held.Focus == range.End).Map(static held => held.Affinity), Geometry.Map(static geometry => geometry.Set)));

    // --- [RANGES]

    public Option<TextGeometry> Geometry => Session.Match(Some: static session => session.Geometry, None: () => _node.Placed.Bind(static held => held.Geometry))
        .Filter(geometry => Content == Some(geometry.Set.Text));
    public Seq<int> Graphemes => Content.Map(static content => TextBoundaries.Graphemes(content)).IfNone([0]);
    public Seq<int> Words => Content.Map(TextBoundaries.Words).IfNone([0]);

    public Seq<(int Start, int End)> VisibleRanges
        => (from viewport in _node.VisibleFrame
            from content in Content
            select Geometry.Filter(static geometry => geometry.Set.Truncated || !geometry.VisualLines.IsEmpty)
                .Map(geometry => geometry.VisibleRanges(viewport)).IfNone(() => [(0, content.Length)])).IfNone([]);

    public (int Start, int End) Character(int offset, bool previousAtEnd = false) {
        int at = int.Clamp(offset, 0, int.Max(0, Length - (previousAtEnd ? 1 : 0)));
        return Geometry.Map(geometry => geometry.Set.CharacterRange(at))
            .IfNone(() => TextBoundaries.Around(Graphemes, at));
    }

    public Seq<SKRect> Rectangles((int Start, int End) range, Option<CaretAffinity> affinity = default)
        => Content.IsNone ? [] : (from geometry in Geometry
                                  from covered in Covered(range, affinity)
                                  select geometry.SelectionRects(covered.Anchor, covered.Focus) switch {
                                      [] => Seq(geometry.CaretAt(covered.Range.Start, covered.Affinity).Primary),
                                      var rects => rects,
                                  }).IfNone(() => [Session.Map(static session => session.Frame).IfNone(_node.Frame)]);
}
