using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextSession(Key Pane, Key Field, TextSelection Selection, TextRules Rules) {
    public required SKRect Frame { get; init; }
    public int Revision { get; init; }
    public Option<TextGeometry> Geometry { get; init; }
    public bool ReadOnly { get; init; }
    public bool CanUndo { get; init; }
    public bool CanRedo { get; init; }
    public Option<Error> Refused { get; init; }
    internal Option<TextEditorState> Editor { get; init; }
    internal Option<string> Unconfirmed { get; init; }
    internal IO<Unit> Blurred { get; init; } = unitIO;

    public bool IsComposing => Editor.Match(Some: static editor => editor.IsComposing, None: () => Selection.HasMarkedText);

    public SKRect FirstLine(int start, int end)
        => Geometry.Map(held => start == end ? held.CaretAt(start, AffinityAt(start)).Primary : held.FirstVisualLine(start, end)).IfNone(Frame);
    public CaretAffinity AffinityAt(int offset) => offset == Selection.Focus ? Selection.Affinity : CaretAffinity.Leading;
    public InputEvent.TextInput Stamp(InputEvent.TextInput input) => input with { Pane = Pane, Field = Field, Revision = Revision };

    internal bool Retyped(Option<TextSession> before)
        => (before.Filter(held => held.Field == Field).Map(static held => held.Selection.Text) || Editor.Map(static state => state.SavedText)) != Some(Selection.Text);

    internal bool Matches(Option<Key> field, Option<int> revision) => field.ForAll(target => target == Field) && revision.ForAll(expected => expected == Revision);
}
