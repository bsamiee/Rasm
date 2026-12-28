using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextSession(Key Pane, Key Field, TextSelection Selection, TextRules Rules) {
    public required SKRect Frame { get; init; }
    public int Revision { get; init; }
    public Option<TextGeometry> Geometry { get; init; }
    public bool ReadOnly { get; init; }
    public bool CanUndo { get; init; }
    public bool CanRedo { get; init; }
    public bool IsComposing => Editor.Match(Some: static editor => editor.IsComposing, None: () => Selection.HasMarkedText);
    public Option<Error> Refused { get; init; }
    internal Option<TextEditorState> Editor { get; init; }
    internal Option<string> Unconfirmed { get; init; }
    internal IO<Unit> Cancelled { get; init; } = unitIO;
    internal bool PreserveOnBlur { get; init; }

    public SKRect FirstLine(int start, int end) => Geometry.Map(held => held.FirstVisualLine(start, end)).IfNone(Frame);

    public CaretAffinity AffinityAt(int offset) => offset == Selection.Focus ? Selection.Affinity : CaretAffinity.Leading;

    public InputEvent.TextInput Stamp(InputEvent.TextInput input) => input with { Field = Field, Revision = Revision };

    internal bool Retyped(Option<TextSession> before)
        => (before.Filter(held => held.Field == Field).Map(static held => held.Selection.Text) || Editor.Map(static state => state.SavedText)) != Some(Selection.Text);

    public bool Matches(Option<Key> field, Option<int> revision) => field.ForAll(target => target == Field) && revision.ForAll(expected => expected == Revision);
}

internal closed record TextEditCommand {
    internal sealed record Move(CaretDirection Direction, TextGranularity By, bool Extend) : TextEditCommand;

    internal sealed record Selection(InputEvent.SelectText Input) : TextEditCommand {
        internal bool Matches(int revision) => Input.Revision.ForAll(expected => expected == revision);

        internal TextSelection Within(TextSelection text, Option<TextLayout> layout = default)
            => text.WithGraphemeRange(Input.Start, Input.End, Input.Affinity, layout);
    }

    internal sealed record Delete(CaretDirection Direction, TextGranularity By) : TextEditCommand;

    internal sealed record Paste(string Text) : TextEditCommand;

    internal sealed record Assign(string Text) : TextEditCommand;

    internal sealed record Undo : TextEditCommand;

    internal sealed record Redo : TextEditCommand;

    internal sealed record Settle(bool Commit) : TextEditCommand;

    internal sealed record Suggest(string Text) : TextEditCommand;
}
