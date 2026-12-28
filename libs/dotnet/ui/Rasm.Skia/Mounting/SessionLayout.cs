using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>(SkipIComparable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class PanelState {
    public static readonly PanelState Docked = new(nameof(Docked));
    public static readonly PanelState Undocked = new(nameof(Undocked));
    public static readonly PanelState Collapsed = new(nameof(Collapsed));
    public static readonly PanelState Closed = new(nameof(Closed));
}

public sealed record SessionView(Stage Stage, PanelState Panel, Key Tool, bool Hidden) {
    public Option<Spot> Spot { get; init; }
    public Option<(Key Key, SKRect Frame)> Hover { get; init; }
}

public sealed record SessionLayout(Key Tool) {
    public PanelState Panel { get; init; } = PanelState.Docked;
    public HashSet<Key> Unfolded { get; init; }
    public HashMap<Key, UnitPoint> Moved { get; init; }
    public HashMap<Key, float> Sized { get; init; }
    public HashMap<Key, Shortcut> Keys { get; init; }
    public HashSet<Key> Pinned { get; init; }
    public HashSet<Key> Linked { get; init; }
    public HashMap<Key, string> Queries { get; init; }
    public Key Query => new Key.Named(nameof(Queries)).Under(Tool);
}

public sealed record SessionState(SessionLayout Layout) {
    public bool Hidden { get; init; }
    public Option<Key> Hovered { get; init; }
    public Option<Key> Focused { get; init; }
    public Option<Spot> Spot { get; init; }
}
