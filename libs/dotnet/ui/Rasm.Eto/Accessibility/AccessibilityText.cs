using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class AccessibilityText(AccessibilityNode node, Option<TextSession> entering) {
    internal bool Secret { get; } = node.Secret(entering);
    internal Option<TextSession> Session { get; } = node.ActiveText(entering);
    internal Option<AccessText> Pattern { get; } = node.TextPattern(entering);

    internal Option<string> Content { get; } = node.TextContent(entering)
        || node.Spoken.Label.Filter(_ => !node.Secret(entering) && (node.Role == AccessRole.Text || node.Role == AccessRole.Heading
            || node.Spoken.Grid.Exists(static grid => grid.IsHeader)));

    internal int Length => Content.Map(static content => content.Length).IfNone(0);
    internal bool Supported => Pattern.IsSome || Content.IsSome;
    internal bool Selectable => node.Enabled && Pattern.IsSome && (Session.IsSome || node.Focusable);
    internal bool Writable => node.Enabled && Pattern.Exists(static pattern => !pattern.ReadOnly)
        && Session.ForAll(static session => !session.ReadOnly);

    internal Option<TextGeometry> Geometry => Session.Bind(static session => session.Geometry);
    internal (int Start, int End) Selection => node.SelectionRange(entering);
    internal Option<int> Revision => Session.Map(static session => session.Revision);
    internal Option<CaretAffinity> Affinity => Session.Map(static session => session.Selection.Affinity) || Pattern.Map(static pattern => pattern.Affinity);

    internal Option<string> Value(QuantityFormat format)
        => Content || node.Value(entering).Map(value => value.Spoken(format));

    internal Seq<(int Start, int End)> VisibleRanges
        => (from viewport in node.VisibleFrame
            from content in Content
            select Geometry.Filter(static geometry => !geometry.VisualLines.IsEmpty)
                .Map(geometry => geometry.VisibleRanges(viewport)).IfNone(() => [(0, content.Length)])).IfNone([]);

    internal Option<InputEvent> Select((int Start, int End) span, Option<CaretAffinity> affinity = default)
        => Selectable
            ? Some<InputEvent>(new InputEvent.SelectText(node.FullPath, span.Start, span.End) {
                Revision = Revision,
                Affinity = affinity || Affinity,
            }) : None;

    internal Seq<SKRect> Rectangles((int Start, int End) span, Option<CaretAffinity> affinity = default)
        => Session.Map(session => session.Geometry.Map(geometry => span.Start == span.End
                ? Seq(geometry.CaretAt(span.Start, affinity.IfNone(session.Selection.Affinity)).Primary)
                : geometry.SelectionRects(span.Start, span.End))
            .Filter(static rects => !rects.IsEmpty).IfNone(() => [session.Bounds(span.Start, span.End)])).IfNone([node.Frame]);

    internal int[] Graphemes => field ??= Content.Match<int[]>(Some: static content => [.. Shaping.GraphemeBreaks(content)], None: static () => [0]);

    internal (int Start, int End) Character(int offset, bool previousAtEnd = false) {
        int[] boundaries = Graphemes;
        int limit = int.Max(0, boundaries.Length - (previousAtEnd ? 2 : 1));
        int index = int.Clamp(BoundaryIndex(boundaries, offset), 0, limit);
        return (boundaries[index], boundaries[int.Min(index + 1, boundaries.Length - 1)]);
    }

    internal static int BoundaryIndex(int[] boundaries, int offset)
        => System.Array.BinarySearch(boundaries, offset) switch {
            >= 0 and var index => index,
            var insertion => ~insertion - 1,
        };
}
