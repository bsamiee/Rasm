using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Provider;
using System.Windows.Automation.Text;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Eto.Accessibility;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfTextRange(WpfElementPeer owner, int start, int end,
    Option<WeakReference<TextSession>> observed, Option<CaretAffinity> affinity) : ITextRangeProvider {
    private int _start = start;
    private int _end = end;
    private Option<CaretAffinity> _affinity = affinity;

    private WpfElementPeer Owner => owner;

    private (int Start, int End) Range(int length) {
        int from = int.Clamp(_start, 0, length);
        return (from, int.Clamp(_end, from, length));
    }

    public ITextRangeProvider Clone() => new WpfTextRange(owner, _start, _end, observed, _affinity);

    // --- [COMPARISON]

    public bool Compare(ITextRangeProvider range)
        => range is WpfTextRange other && ReferenceEquals(other.Owner, owner)
            && owner.Text.Length is var length && Range(length) == other.Range(length);

    public int CompareEndpoints(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint)
        => Offset(endpoint).CompareTo(SharedRange(targetRange).Offset(targetEndpoint));

    private WpfTextRange SharedRange(ITextRangeProvider range)
        => range is WpfTextRange other && ReferenceEquals(other.Owner, owner)
            ? other
            : throw new ArgumentException("Range belongs to a different text provider.", nameof(range));

    private int Offset(TextPatternRangeEndpoint endpoint)
        => endpoint switch {
            TextPatternRangeEndpoint.Start => Range(owner.Text.Length).Start,
            TextPatternRangeEndpoint.End => Range(owner.Text.Length).End,
        };

    // --- [CONTENT]

    public ITextRangeProvider? FindAttribute(int attribute, object value, bool backward)
        => attribute == TextPatternIdentifiers.IsReadOnlyAttribute.Id && Equals(value, !owner.Text.Writable) ? Clone() : null;

    public ITextRangeProvider? FindText(string text, bool backward, bool ignoreCase) {
        if (owner.Text.Content.ValueUnsafe() is not { } content) return null;
        (int from, int to) = Range(content.Length);
        ReadOnlySpan<char> slice = content.AsSpan(from, to - from);
        StringComparison comparison = ignoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        int found = backward ? slice.LastIndexOf(text, comparison) : slice.IndexOf(text, comparison);
        return found >= 0 && text.Length > 0 ? new WpfTextRange(owner, from + found, from + found + text.Length, observed, None) : null;
    }

    public object GetAttributeValue(int attribute)
        => attribute == TextPatternIdentifiers.IsReadOnlyAttribute.Id ? !owner.Text.Writable : AutomationElementIdentifiers.NotSupported;

    public double[] GetBoundingRectangles() {
        AccessibilityText text = owner.Text;
        Seq<Rect> rects = text.Content.Bind(content => owner.Node.VisibleFrame.Map(visible =>
            text.Rectangles(Range(content.Length), _affinity).Map(rect => SKRect.Intersect(visible, rect))
                .Filter(static rect => !rect.IsEmpty).Map(owner.ScreenedTextRect))).IfNone([]);
        return [.. rects.Filter(static rect => !rect.IsEmpty).Bind(static rect => Seq(rect.Left, rect.Top, rect.Width, rect.Height))];
    }

    public IRawElementProviderSimple[] GetChildren() => [];

    public IRawElementProviderSimple GetEnclosingElement() => owner.Provider;

    public string GetText(int maxLength) {
        ArgumentOutOfRangeException.ThrowIfLessThan(maxLength, -1);
        return WpfAccessibility.RequiredText(owner.Text.Content.Map(content => {
            (int from, int to) = Range(content.Length);
            int length = maxLength < 0 ? to - from : int.Min(to - from, maxLength);
            return content.Substring(from, length);
        }).ValueUnsafe());
    }

    // --- [SELECTION]

    public void Select() => owner.SelectText(Range(owner.Text.Length), observed, _affinity);

    public void AddToSelection() => throw new InvalidOperationException("This text provider supports a single selection.");

    public void RemoveFromSelection() => throw new InvalidOperationException("This text provider supports a single selection.");

    public void ScrollIntoView(bool alignToTop) => owner.ShowText(Range(owner.Text.Length), _affinity, alignToTop);

    // --- [MOVEMENT]

    public void ExpandToEnclosingUnit(TextUnit unit) {
        AccessibilityText text = owner.Text;
        (_start, _end) = Enclosing(text, unit, Range(text.Length).Start, _affinity.IfNone(CaretAffinity.Leading));
    }

    public int Move(TextUnit unit, int count) {
        AccessibilityText text = owner.Text;
        (int from, int to) = Range(text.Length);
        bool wholeRange = from != to;
        (int next, int moved) = Step(text, unit, count, wholeRange ? Enclosing(text, unit, from, _affinity.IfNone(CaretAffinity.Leading)).Start : from, wholeRange);
        if (count is not 0) {
            (_start, _end) = wholeRange ? Enclosing(text, unit, next) : (next, next);
            if (next != from) _affinity = CaretAffinity.Leading;
        }

        return moved;
    }

    public int MoveEndpointByUnit(TextPatternRangeEndpoint endpoint, TextUnit unit, int count) {
        AccessibilityText text = owner.Text;
        (int next, int moved) = Step(text, unit, count, Offset(endpoint));
        if (moved is not 0) MoveEndpoint(endpoint, next, Some(CaretAffinity.Leading));
        return moved;
    }

    public void MoveEndpointByRange(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint) {
        WpfTextRange target = SharedRange(targetRange);
        MoveEndpoint(endpoint, target.Offset(targetEndpoint), target._affinity);
    }

    private void MoveEndpoint(TextPatternRangeEndpoint endpoint, int target, Option<CaretAffinity> affinity) {
        (_start, _end) = endpoint switch {
            TextPatternRangeEndpoint.Start => (target, int.Max(target, Offset(TextPatternRangeEndpoint.End))),
            TextPatternRangeEndpoint.End => (int.Min(Offset(TextPatternRangeEndpoint.Start), target), target),
        };
        _affinity = _start == _end ? affinity : None;
    }

    private static (int Start, int End) Enclosing(AccessibilityText text, TextUnit unit, int origin, CaretAffinity lineAffinity = CaretAffinity.Leading) {
        int length = text.Length;
        return unit switch {
            TextUnit.Character => text.Character(origin, previousAtEnd: true),
            TextUnit.Word or TextUnit.Format => text.Geometry.Map(geometry => geometry.WordRange(origin)).IfNone((0, length)),
            TextUnit.Line => text.Geometry.Map(geometry => geometry.VisualLines.At(geometry.CaretAt(origin, lineAffinity).Line)
                .Map(static line => (line.Start, line.End)).IfNone(() => geometry.LineRange(origin, lineAffinity))).IfNone((0, length)),
            TextUnit.Paragraph or TextUnit.Page or TextUnit.Document => (0, length),
        };
    }

    private static (int Next, int Moved) Step(AccessibilityText text, TextUnit unit, int count, int origin, bool wholeRange = false) {
        int length = text.Length;
        return (unit, count) switch {
            (_, 0) => (origin, 0),
            (TextUnit.Character, _) => StepByEdges([.. text.Graphemes], origin, count, wholeRange),
            (TextUnit.Line, _) => text.Geometry.Match(
                Some: geometry => geometry.VisualLines.IsEmpty
                    ? StepBoundaries(offset => geometry.LineRange(offset), length, origin, count, wholeRange)
                    : StepByEdges([.. geometry.VisualLines.Map(static line => line.Start).Add(length).Distinct()], origin, count, wholeRange),
                None: Document),
            (TextUnit.Word or TextUnit.Format, _) => text.Geometry.Match(
                Some: geometry => StepBoundaries(geometry.WordRange, length, origin, count, wholeRange),
                None: Document),
            (TextUnit.Paragraph or TextUnit.Page or TextUnit.Document, _) => Document(),
        };

        (int Next, int Moved) Document() {
            int next = wholeRange ? origin : count > 0 ? length : 0;
            return (next, int.Sign(next - origin));
        }
    }

    private static (int Next, int Moved) StepByEdges(int[] edges, int origin, int count, bool wholeRange) {
        int lower = System.Array.BinarySearch(edges, origin) switch {
            < 0 and var after => int.Max(0, ~after - 1),
            var exact => exact,
        };
        int startIndex = count < 0 && edges[lower] != origin ? lower + 1 : lower;
        int limit = int.Max(0, edges.Length - (wholeRange ? 2 : 1));
        int target = (int)long.Clamp((long)startIndex + count, 0, limit);
        return (edges[target], target - startIndex);
    }

    private static (int Next, int Moved) StepBoundaries(Func<int, (int Start, int End)> bounds, int length, int origin, int count, bool wholeRange) {
        int direction = int.Sign(count);
        long steps = long.Abs(count);
        return LanguageExt.List.unfold((Next: origin, Moved: 0), held => {
            (int low, int high) = bounds(int.Clamp(held.Next + int.Min(direction, 0), 0, length));
            int next = direction > 0
                ? int.Clamp(high, held.Next, length)
                : int.Clamp(low, 0, held.Next);
            (int Next, int Moved) updated = (next, held.Moved + direction);
            return next != held.Next && (!wholeRange || next < length) && long.Abs(held.Moved) < steps ? Some((updated, updated)) : None;
        }).Prepend((origin, 0)).Last();
    }
}
