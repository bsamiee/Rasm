using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Sessions;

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
    private readonly Option<Spot> _spot;
    internal Option<SpotReading> Reading { get; init; }
    public Option<Spot> Spot { get => Reading.Fold(_spot, static (_, reading) => reading.Read()); init => _spot = value; }
    public Option<(Key Key, SKRect Frame)> Hover { get; init; }

    public bool Equals([NotNullWhen(true)] SessionView? other)
        => other is not null && (Stage, Panel, Tool, Hidden, _spot, Hover, Reading.IsSome)
            == (other.Stage, other.Panel, other.Tool, other.Hidden, other._spot, other.Hover, other.Reading.IsSome);

    public override int GetHashCode() => HashCode.Combine(Stage, Panel, Tool, Hidden, _spot, Hover, Reading.IsSome);
}

internal sealed class SpotReading(Option<Spot> latest) {
    private Option<Spot> _latest = latest;

    internal bool Taken { get; private set; }

    internal Option<Spot> Read() {
        Taken = true;
        return _latest;
    }

    internal void Follow(Option<Spot> spot) => _latest = spot;

}

public sealed record SessionLayout(Key Tool) {
    public PanelState Panel { get; init; } = PanelState.Docked;
    public HashSet<Key> Unfolded { get; init; }
    public HashMap<Key, UnitPoint> Moved { get; init; }
    public HashMap<Key, (float X, float Y)> Windows { get; init; }
    public HashMap<Key, float> Sized { get; init; }
    public HashMap<Key, Shortcut> Keys { get; init; }
    public HashSet<Key> Pinned { get; init; }
    public HashSet<Key> Linked { get; init; }
    public HashMap<Key, string> Queries { get; init; }
    [Description("What a person selected in a text that is only read, with the length the text had")]
    public HashMap<Key, (int Anchor, int Focus, CaretAffinity Affinity, int Length)> Selected { get; init; }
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

        [Description("Holds nothing once the text is no longer as long as it was")]
        public Bound<TextSelection> Selected(Key key, string text)
            => layout.Setting(key, nameof(SessionLayout.Selected),
                held => held.Selected.Find(key).Filter(kept => kept.Length == text.Length)
                    .Map(kept => new TextSelection(text, kept.Anchor, kept.Focus) { Affinity = kept.Affinity }),
                (held, selection) => held with { Selected = held.Selected.AddOrUpdate(key, (selection.Anchor, selection.Focus, selection.Affinity, selection.Length)) });

        public Bound<HashMap<Key, float>> Sized(Key key)
            => layout.Setting(key, nameof(SessionLayout.Sized), static held => Some(held.Sized), static (held, sized) => held with { Sized = sized });

        private Bound<bool> Member(Key key, string name, Func<SessionLayout, HashSet<Key>> read, Func<SessionLayout, HashSet<Key>, SessionLayout> write)
            => layout.Setting(key, name, held => Some(read(held).Contains(key)), (held, on) => write(held, on ? read(held).TryAdd(key) : read(held).Remove(key)));
    }
}
