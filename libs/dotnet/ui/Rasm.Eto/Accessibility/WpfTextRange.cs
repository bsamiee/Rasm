using System.Runtime.Versioning;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Provider;
using System.Windows.Automation.Text;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Eto.Accessibility;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal sealed class WpfTextRange(WpfElementPeer owner, int start, int end) : ITextRangeProvider {
    private int _start = start;
    private int _end = end;

    private int Length => owner.TextContent?.Length ?? 0;

    private WpfElementPeer Owner => owner;

    private (int Start, int End) Range {
        get {
            int length = Length;
            int from = int.Clamp(_start, 0, length);
            return (from, int.Clamp(_end, from, length));
        }
    }

    public ITextRangeProvider Clone() => new WpfTextRange(owner, _start, _end);

    public bool Compare(ITextRangeProvider range)
        => range is WpfTextRange other && ReferenceEquals(other.Owner, owner) && Range == other.Range;

    public int CompareEndpoints(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint)
        => Offset(endpoint).CompareTo(SharedRange(targetRange).Offset(targetEndpoint));

    public void ExpandToEnclosingUnit(TextUnit unit) => (_start, _end) = Enclosing(unit, Range.Start);

    public ITextRangeProvider? FindAttribute(int attribute, object value, bool backward)
        => attribute == TextPatternIdentifiers.IsReadOnlyAttribute.Id && Equals(value, owner.IsTextReadOnly) ? Clone() : null;

    public ITextRangeProvider? FindText(string text, bool backward, bool ignoreCase) {
        (int from, int to) = Range;
        ReadOnlySpan<char> slice = owner.TextContent.AsSpan(from, to - from);
        StringComparison comparison = ignoreCase ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        int found = backward ? slice.LastIndexOf(text, comparison) : slice.IndexOf(text, comparison);
        return found >= 0 && text.Length > 0 ? new WpfTextRange(owner, from + found, from + found + text.Length) : null;
    }

    public object GetAttributeValue(int attribute)
        => attribute == TextPatternIdentifiers.IsReadOnlyAttribute.Id ? owner.IsTextReadOnly : AutomationElementIdentifiers.NotSupported;

    public double[] GetBoundingRectangles() {
        (int from, int to) = Range;
        Seq<SKRect> bounds = owner.ActiveSession.Match(
            Some: session => session.Geometry.Map(geo => geo.SelectionRects(from, to)).IfNone([session.Bounds(from, to)]),
            None: () => [owner.Node.Frame]);
        Seq<Rect> rects = owner.Node.VisibleFrame.Map(visible => bounds.Map(rect => SKRect.Intersect(visible, rect))
            .Filter(static rect => !rect.IsEmpty).Map(owner.ScreenedTextRect)).IfNone([]);
        return [.. rects.Filter(static rect => !rect.IsEmpty).Bind(static rect => Seq(rect.Left, rect.Top, rect.Width, rect.Height))];
    }

    public IRawElementProviderSimple[] GetChildren() => [];

    public IRawElementProviderSimple GetEnclosingElement() => owner.Provider;

    public string GetText(int maxLength) {
        (int from, int to) = Range;
        int length = maxLength < 0 ? to - from : int.Min(to - from, maxLength);
        return owner.TextContent.AsSpan(from, length).ToString();
    }

    public int Move(TextUnit unit, int count) {
        (int from, int to) = Range;
        (int next, int moved) = Step(unit, count, from == to ? from : Enclosing(unit, from).Start);
        if (moved is not 0) (_start, _end) = from == to ? (next, next) : Enclosing(unit, next);
        return moved;
    }

    public int MoveEndpointByUnit(TextPatternRangeEndpoint endpoint, TextUnit unit, int count) {
        (int next, int moved) = Step(unit, count, Offset(endpoint));
        MoveEndpoint(endpoint, next);
        return moved;
    }

    public void MoveEndpointByRange(TextPatternRangeEndpoint endpoint, ITextRangeProvider targetRange, TextPatternRangeEndpoint targetEndpoint)
        => MoveEndpoint(endpoint, SharedRange(targetRange).Offset(targetEndpoint));

    public void Select() {
        (int from, int to) = Range;
        owner.SelectText(from, to);
    }

    public void AddToSelection() => throw new InvalidOperationException("This text provider supports a single selection.");

    public void RemoveFromSelection() => throw new InvalidOperationException("This text provider supports a single selection.");

    public void ScrollIntoView(bool alignToTop) => owner.ShowText();

    private WpfTextRange SharedRange(ITextRangeProvider range)
        => range is WpfTextRange other && ReferenceEquals(other.Owner, owner)
            ? other
            : throw new ArgumentException("Range belongs to a different text provider.", nameof(range));

    private int Offset(TextPatternRangeEndpoint endpoint)
        => endpoint switch {
            TextPatternRangeEndpoint.Start => Range.Start,
            TextPatternRangeEndpoint.End => Range.End,
        };

    private void MoveEndpoint(TextPatternRangeEndpoint endpoint, int target)
        => (_start, _end) = endpoint switch {
            TextPatternRangeEndpoint.Start => (target, int.Max(target, Range.End)),
            TextPatternRangeEndpoint.End => (int.Min(Range.Start, target), target),
        };

    private (int Start, int End) Enclosing(TextUnit unit, int origin) {
        int length = Length;
        return unit switch {
            TextUnit.Character => EnclosingCharacter(origin),
            TextUnit.Word or TextUnit.Line => Geometry(unit).Map(bounds => bounds(origin)).IfNone((0, length)),
            TextUnit.Paragraph or TextUnit.Page or TextUnit.Document or TextUnit.Format => (0, length),
        };
    }

    private Option<Func<int, (int Start, int End)>> Geometry(TextUnit unit)
        => owner.ActiveSession.Bind(static session => session.Geometry)
            .Map(geo => unit is TextUnit.Word ? geo.WordRange : geo.LineRange);

    private (int Start, int End) EnclosingCharacter(int origin) {
        int[] edges = [.. Shaping.GraphemeBreaks(owner.TextContent.AsSpan())];
        int startIndex = int.Clamp(FloorIndex(edges, origin), 0, int.Max(0, edges.Length - 2));
        return (edges[startIndex], edges[int.Min(startIndex + 1, edges.Length - 1)]);
    }

    private static int FloorIndex(int[] ordered, int value)
        => System.Array.BinarySearch(ordered, value) switch {
            >= 0 and var index => index,
            var insertion => ~insertion - 1,
        };

    private (int Next, int Moved) Step(TextUnit unit, int count, int origin)
        => (unit, count) switch {
            (_, 0) => (origin, 0),
            (TextUnit.Character, _) => StepCharacters(origin, count),
            (TextUnit.Word or TextUnit.Line, _) => Geometry(unit).Match(
                Some: bounds => StepBoundaries(bounds, Length, origin, count),
                None: () => StepDocument(Length, origin, count)),
            (TextUnit.Paragraph or TextUnit.Page or TextUnit.Document or TextUnit.Format, _) => StepDocument(Length, origin, count),
        };

    private (int Next, int Moved) StepCharacters(int origin, int count) {
        int[] edges = [.. Shaping.GraphemeBreaks(owner.TextContent.AsSpan())];
        int lower = FloorIndex(edges, origin);
        int startIndex = count < 0 && edges[lower] != origin ? lower + 1 : lower;
        int target = (int)long.Clamp((long)startIndex + count, 0, edges.Length - 1);
        return (edges[target], target - startIndex);
    }

    private static (int Next, int Moved) StepDocument(int length, int origin, int count) {
        int next = count > 0 ? length : 0;
        return (next, int.Sign(next - origin));
    }

    private static (int Next, int Moved) StepBoundaries(Func<int, (int Start, int End)> bounds, int length, int origin, int count) {
        int direction = int.Sign(count);
        long steps = long.Abs(count);
        return LanguageExt.List.unfold((Next: origin, Moved: 0), held => {
            (int low, int high) = bounds(int.Clamp(held.Next + int.Min(direction, 0), 0, length));
            int next = direction > 0
                ? int.Clamp(high, held.Next, length)
                : int.Clamp(low, 0, held.Next);
            (int Next, int Moved) updated = (next, held.Moved + direction);
            return next != held.Next && long.Abs(held.Moved) < steps ? Some((updated, updated)) : None;
        }).Prepend((origin, 0)).Last();
    }
}
