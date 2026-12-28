using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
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
    [Description("One tool open beside the icon that opened it")]
    public static readonly PanelState Flyout = new(nameof(Flyout));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SessionLayouts {
    extension(Bound<SessionLayout> layout) {
        public Bound<T> Setting<T>(Key key, string name, Func<SessionLayout, Option<T>> read, Func<SessionLayout, T, SessionLayout> write) where T : notnull
            => layout.Focused(read, (held, next) => write(held, next)) with { Key = key, Name = name };

        public Bound<bool> Unfolded(Key key)
            => layout.Member(key, nameof(SessionLayout.Unfolded), static held => held.Unfolded, static (held, keys) => held with { Unfolded = keys });

        public Bound<bool> Pinned(Key key)
            => layout.Member(key, nameof(SessionLayout.Pinned), static held => held.Pinned, static (held, keys) => held with { Pinned = keys });

        public Bound<bool> Linked(Key key)
            => layout.Member(key, nameof(SessionLayout.Linked), static held => held.Linked, static (held, keys) => held with { Linked = keys });

        public Bound<string> Query(Key key)
            => layout.Setting(key, nameof(SessionLayout.Queries), held => held.Queries.Find(key), (held, text) => held with { Queries = held.Queries.AddOrUpdate(key, text) });

        public Bound<HashMap<Key, float>> Sized(Key key)
            => layout.Setting(key, nameof(SessionLayout.Sized), static held => Some(held.Sized), static (held, sized) => held with { Sized = sized });

        private Bound<bool> Member(Key key, string name, Func<SessionLayout, HashSet<Key>> read, Func<SessionLayout, HashSet<Key>, SessionLayout> write)
            => layout.Setting(key, name, held => Some(read(held).Contains(key)), (held, on) => write(held, on ? read(held).TryAdd(key) : read(held).Remove(key)));
    }
}
