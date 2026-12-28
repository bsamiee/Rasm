using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public PaneContent Content(View view, Option<Spot> anchor = default)
        => new(Key, Place.Anchored(anchor), Tier.IfNone(Styling.Tier.Card), view) {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Pane {
    public static Pane<TState> Overlay<TState>(string name, Place place, Func<TState, Snapshot<TState>, SessionView, SolvedTheme, Option<View>> draw) where TState : notnull
        => new(name, place) {
            Groups = [],
            Composed = Some<Func<Snapshot<TState>, SessionView, SolvedTheme, Seq<Group<TState>>>>((snapshot, session, theme) => [
                new Group<TState>(new Display<TState, View>((state, _) => draw(state, snapshot, session, theme)) { Key = new Key.Named(name) }),
            ]),
        };
}
