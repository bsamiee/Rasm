using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Motion;
using Rasm.UI.Styling;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Pane<TState>(string Name, Place Place, params Seq<Group<TState>> Groups) where TState : notnull {
    public Option<Field<TState, bool>> Open { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Option<Tier> Tier { get; init; }
    public Option<Entrance> Entrance { get; init; }
    public Sizing Width { get; init; } = Sizing.Content;
    public bool Captured { get; init; }
}

public closed record Place {
    public sealed record Panel : Place;

    public sealed record Beside(Option<Key> Source = default) : Place;

    public sealed record Floating(UnitPoint At) : Place {
        public Region Region { get; init; } = Region.Stage;
        public bool Movable { get; init; }
    }

    public sealed record Pointer : Place;

    public sealed record Modal : Place;
}

[SmartEnum]
public sealed partial class Region {
    public static readonly Region Stage = new(), Active = new(), Each = new();
}
