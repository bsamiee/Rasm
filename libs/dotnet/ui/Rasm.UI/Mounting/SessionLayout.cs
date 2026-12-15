using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PanelState {
    public static readonly PanelState Docked = new(), Undocked = new(), Collapsed = new();
}

public sealed record SessionLayout(Key Tool) {
    public PanelState Panel { get; init; } = PanelState.Docked;
    public HashSet<Key> Unfolded { get; init; }
    public HashMap<Key, UnitPoint> Moved { get; init; }
    public HashMap<Key, float> Sized { get; init; }
    public HashMap<Key, Shortcut> Keys { get; init; }
    public HashSet<Key> Pinned { get; init; }
    public HashSet<Key> Linked { get; init; }
}

public sealed record SessionState(SessionLayout Layout) {
    public bool Hidden { get; init; }
    public Option<Key> Hovered { get; init; }
    public Option<Key> Focused { get; init; }
    public Option<Spot> Spot { get; init; }
}
