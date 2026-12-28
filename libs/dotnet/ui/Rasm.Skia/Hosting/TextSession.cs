using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The text field that has the keyboard, for the text input of a system. Text sent on is stamped first, so what was typed into an older state is refused")]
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

    [Description("The first line of a range in the points of the pane, where an input method puts its window")]
    public SKRect FirstLine(int start, int end) => Geometry.Map(held => held.FirstVisualLine(start, end)).IfNone(Frame);

    public CaretAffinity AffinityAt(int offset) => offset == Selection.Focus ? Selection.Affinity : CaretAffinity.Leading;

    public InputEvent.TextInput Stamp(InputEvent.TextInput input) => input with { Field = Field, Revision = Revision };

    internal bool Retyped(Option<TextSession> before)
        => (before.Filter(held => held.Field == Field).Map(static held => held.Selection.Text) || Editor.Map(static state => state.SavedText)) != Some(Selection.Text);

    internal bool Matches(Option<Key> field, Option<int> revision) => field.ForAll(target => target == Field) && revision.ForAll(expected => expected == Revision);
}
