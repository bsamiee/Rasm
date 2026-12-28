using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Place {
    public sealed record Panel : Place;

    public sealed record Beside(Option<Key> Source = default) : Place {
        public Option<UnitPoint> Side { get; init; }
        public StyleLength Gap { get; init; } = Styling.Gap.Row;
        public bool Flips { get; init; } = true;
    }

    public sealed record Floating(params Seq<UnitPoint> At) : Place {
        public Region Region { get; init; } = Region.Stage;
        public bool Overlaps { get; init; }
        public bool Movable { get; init; }
        internal Option<(float X, float Y)> Window { get; init; }
    }

    public sealed record Pointer : Place {
        public Option<StyleLength> Offset { get; init; }
        internal Option<Spot> Anchor { get; init; }
    }

    public sealed record Modal : Place;

    public Place Anchored(Option<Spot> spot) => this is Pointer pointer ? pointer with { Anchor = spot || pointer.Anchor } : this;
}

[SmartEnum]
public sealed partial class Region {
    public static readonly Region Stage = new();
    public static readonly Region Active = new();
    public static readonly Region Each = new();
}

public sealed record Pane<TState>(string Name, Place Place, params Seq<Group<TState>> Groups) : Page<TState>(Name, Groups) where TState : notnull {
    public Option<Field<TState, bool>> Open { get; init; }
    public Seq<Key> Tools { get; init; }
    public Func<TState, SessionView, bool> Shown { get; init; } = static (_, _) => true;
    public bool WhileHidden { get; init; }
    public ElementStyle Style { get; init; } = ElementStyle.None;
    public Sizing Width { get; init; } = Sizing.Content;
    public Sizing Height { get; init; } = Sizing.Content;
    public Arrangement Arrangement { get; init; } = new Arrangement.Form();
    public Option<Tier> Tier { get; init; }
    public Option<Entrance> Entrance { get; init; }
    public Option<Fraction> WhileHeld { get; init; }
    public bool Captured { get; init; }

    [Description("A pane drawn by hand, such as a caption over the view. It shows while the drawing gives one")]
    public Pane(string name, Place place, Func<TState, Snapshot<TState>, SessionView, SolvedTheme, Option<View>> draw) : this(name, place) {
        Groups = [];
        Composed = Some<Func<Snapshot<TState>, SessionView, SolvedTheme, Seq<Group<TState>>>>((snapshot, session, theme) => [
            new Group<TState>(new Display<TState, View>((state, _) => draw(state, snapshot, session, theme)) { Key = new Key.Named(name) }),
        ]);
    }

    internal PaneContent Content(View view)
        => new(Key, Place, Tier.IfNone(Styling.Tier.Card), view) {
            Width = Width, Height = Height, Entrance = Entrance, WhileHeld = WhileHeld, Captured = Captured,
        };

    public Pane<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull
        => Lifted(new Pane<TOuter>(Name, Place) {
            Open = Open.Map(open => open.Under(scope)),
            Tools = Tools.Map(scope.Qualify),
            Shown = (outer, session) => scope.Read(outer).Exists(state => Shown(state, session)),
            WhileHidden = WhileHidden,
            Style = Style,
            Width = Width,
            Height = Height,
            Arrangement = Arrangement,
            Tier = Tier,
            Entrance = Entrance,
            WhileHeld = WhileHeld,
            Captured = Captured,
        }, scope);
}
