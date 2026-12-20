using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Input;

// --- [GEOMETRY] ------------------------------------------------------------------------

public sealed record TextCaret(SKRect Primary, Option<SKRect> Secondary, int Line, bool IsRtl, float Baseline);

public sealed record TextPointHit(int Offset, bool Trailing, CaretAffinity Affinity, int Line, bool IsInside);

public sealed record TextGeometry {
    public required Func<int, int, Seq<SKRect>> SelectionRects { get; init; }
    public required Func<int, int, SKRect> FirstVisualLine { get; init; }
    public required Func<int, CaretAffinity, TextCaret> CaretAt { get; init; }
    public required Func<SKPoint, TextPointHit> HitTest { get; init; }
    public required Func<SKPoint, Option<int>> CharacterIndexAt { get; init; }
    public required Func<int, (int Start, int End)> LineRange { get; init; }
    public required Func<int, (int Start, int End)> WordRange { get; init; }
    public Seq<(int Start, int End, SKRect Bounds)> VisualLines { get; init; }

    public Seq<(int Start, int End)> VisibleRanges(SKRect viewport)
        => viewport.IsEmpty ? [] : toSeq(VisualLines.AsEnumerable().Index()
            .Where(line => line.Item.Bounds is { Width: 0f } caret
                ? caret.IntersectsWithInclusive(viewport) && caret.Bottom > viewport.Top && caret.Top < viewport.Bottom
                : line.Item.Bounds.IntersectsWith(viewport))
            .Select(static (line, index) => (Gap: line.Index - index, line.Item.Start, line.Item.End))
            .GroupAdjacent(static range => range.Gap, static (_, rows) => (rows[0].Start, rows[^1].End))).Strict();
}

// --- [EDITOR] --------------------------------------------------------------------------

public sealed record TextSession(Key Pane, Key Field, TextSelection Selection, TextRules Rules) {
    public required Func<int, int, SKRect> Bounds { get; init; }
    public int Revision { get; init; }
    public Option<TextGeometry> Geometry { get; init; }
    public bool ReadOnly { get; init; }
    public bool CanUndo { get; init; }
    public bool CanRedo { get; init; }
    public bool IsComposing => Editor.Match(Some: static editor => editor.IsComposing, None: () => Selection.HasMarkedText);
    public Option<Error> Refused { get; init; }
    internal Option<TextEditorState> Editor { get; init; }
    internal IO<Unit> Cancelled { get; init; } = unitIO;
    internal bool PreserveOnBlur { get; init; }

    public bool Matches(Option<Key> field, Option<int> revision) => field.ForAll(target => target == Field) && revision.ForAll(expected => expected == Revision);
}

internal closed record TextEditCommand {
    internal sealed record Move(TextMove Direction, bool Extend) : TextEditCommand;

    internal sealed record Selection(InputEvent.SelectText Input) : TextEditCommand {
        internal bool Matches(int revision) => Input.Revision.ForAll(expected => expected == revision);

        internal TextSelection Within(TextSelection text, Option<Typeset> typeset = default)
            => text.WithGraphemeRange(Input.Start, Input.End, Input.Affinity, typeset);
    }

    internal sealed record Delete(bool Forward, bool ByWord, bool ToLineEnd) : TextEditCommand;

    internal sealed record Paste(string Text) : TextEditCommand;

    internal sealed record Assign(string Text) : TextEditCommand;

    internal sealed record Undo : TextEditCommand;

    internal sealed record Redo : TextEditCommand;

    internal sealed record Settle(bool Commit) : TextEditCommand;

    internal sealed record Suggest(string Text) : TextEditCommand;
}
