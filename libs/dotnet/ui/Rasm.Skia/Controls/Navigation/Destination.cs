using Rasm.Editing;
using Rasm.Editing.Fields;

namespace Rasm.Skia.Controls.Navigation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Destination(Key Key, Item<Key> Face) {
    public Destination(Key key, Item<Key> face, Func<View> content) : this(key, face) => Content = Some(content);

    public Option<Func<View>> Content { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Enabled { get; init; } = true;
}
