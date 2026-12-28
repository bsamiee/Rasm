using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;
using UnitsNet;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Interface<TState>(params Seq<Tool<TState>> Tools) where TState : notnull {
    public Seq<Pane<TState>> Panes { get; init; }
    public Seq<Row<TState>> Commands { get; init; }
    public Option<Func<TState, Seq<FileSystemInfo>, Fin<IO<Unit>>>> Dropped { get; init; }
    public Option<Func<SessionView, Tool<TState>, Option<View>, Option<TextField>, Form<TState>, View>> Panel { get; init; }
    public Option<Key> Start { get => field || Tools.Head.Map(static tool => tool.Key); init; }
    public SessionLayout InitialLayout => new(Start.IfNone(Slots.Tools));
    public Place ToolsAt { get; init; } = new Place.Panel();
    public UnitPoint FloatsAt { get; init; } = UnitPoint.Center;
    public Place.Floating UndockedAt { get; init; } = new(UnitPoint.Center) { Movable = true };
    public Place NoticesAt { get; init; } = new Place.Floating(UnitPoint.Top);
    public Arrangement Switcher { get; init; } = new Arrangement.Icons();
    public Side SwitcherSide { get; init; } = Side.Top;
    public bool Collapses { get; init; } = true;
    public Option<Fraction> WhileHeld { get; init; }
    public Option<Shortcut> Hide { get; init; }
    public Option<Shortcut> Search { get; init; }
    public Func<Theme, Theme> Theme { get; init; } = identity;
    public Option<Arrangement> SearchArrangement { get; init; }
    public Func<TState, SessionView, Option<IO<Unit>>, Option<IO<Unit>>> Cancel { get; init; } = static (_, _, unhide) => unhide;
    public LivePicturePolicy LivePictures { get; init; } = new();
    public Messages Messages { get; init => field = value | Messages.Of(typeof(View).Assembly); } = Messages.Of(typeof(TState).Assembly) | Messages.Of(typeof(View).Assembly);

    public IO<InterfaceSession<TState>> Open(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, TimeProvider clock)
        => InterfaceSession<TState>.Opened(host, store, layout, this, clock);

    public Interface<TState> In(CultureInfo culture) {
        StateScope<TState, TState> scope = StateScope.Localized<TState>(Messages, culture);
        return this with { Tools = Tools.Map(tool => tool.Under(scope)), Panes = Panes.Map(pane => pane.Under(scope)), Commands = Commands.Map(row => row.Under(scope)) };
    }

    internal Seq<Row<TState>> Rows(SessionView view)
        => Tools.Map(static Row<TState> (tool) => tool.Entry([.. tool.Groups, .. tool.Actions], tool.Shown))
            + Panes.Map(Row<TState> (pane) => pane.Entry([.. pane.Open.ToSeq(), .. pane.Groups], state => pane.Shown(state, view))
                .Styled(keys: pane.Keys || pane.Open.Bind(static open => open.Keys), arrangement: pane.Arrangement)) + Commands;

    internal Seq<Tool<TState>> Shown(Snapshot<TState> snapshot) => Tools.Filter(tool => snapshot.Targets.Head.Map(tool.Shown).IfNone(noneValue: true));

    internal bool Shows(Pane<TState> pane, Snapshot<TState> snapshot, Key chosen) {
        Seq<Tool<TState>> shown = Shown(snapshot);
        return pane.Tools.IsEmpty || (shown.Find(tool => tool.Key == chosen) || shown.Head).Exists(tool => pane.Tools.Exists(tool.Key.Equals));
    }

    internal static Seq<Row<TState>> Within(Seq<Row<TState>> rows)
        => rows.Bind(static row => toSeq(SuperEnumerable.TraverseDepthFirst(row, static child => child.Children)));
}

public sealed record LivePicturePolicy {
    public int Concurrency { get; init; } = 4;
    public int DragBudget { get; init; } = 4;
    public int CacheCapacity { get; init; } = 256;
    public NodaTime.Duration InteractiveFrameInterval { get; init; } = NodaTime.Duration.FromSeconds(1d / 30d);
    public StyleLength PrefetchMargin { get; init; } = new(200f);
    public FootprintPolicy Footprint { get; init; } = FootprintPolicy.Default;
    public Option<SKSizeI> ResolutionBudget { get; init; }

    public FootprintPolicy Resolved(FootprintPolicy local)
        => ResolutionBudget.Fold(local.Inherit(Footprint), static (policy, budget) => policy.ConstrainedBy(budget));
}

public closed record Page<TState>(string Name, params Seq<Group<TState>> Groups) where TState : notnull {
    private readonly Option<Seq<Group<TState>>> _groups = Groups.IsEmpty ? None : Some(Groups);
    private readonly Option<Option<Icon>> _icon;
    public Seq<Group<TState>> Groups { get => _groups.IfNone(Group.Derived<TState>); init => _groups = Some(value); }

    public Key Key { get => field ?? new Key.Named(Name); init; }
    public Option<Icon> Icon { get => _icon.IfNone(() => Appearances.Embedded(typeof(TState).Assembly, Name)); init => _icon = Some(value); }
    public Option<string> Help { get; init; }
    public Option<Shortcut> Keys { get; init; }
    public Option<Key> Focus { get; init; }
    public Option<Func<Snapshot<TState>, SessionView, SolvedTheme, Seq<Group<TState>>>> Composed { get; init; }

    internal Group<TState> Entry(Seq<Row<TState>> rows, Func<TState, bool> shown)
        => new(rows) { Key = Key, Name = Name, Help = Help, Shown = shown, Appearance = new RowAppearance { Icon = Some(Icon), Keys = Keys } };

    private protected TPage Lifted<TOuter, TPage>(TPage page, StateScope<TOuter, TState> scope) where TOuter : notnull where TPage : Page<TOuter>
        => page with {
            Name = scope.Worded(Name),
            Groups = Groups.Map(group => group.Under(scope)),
            Key = scope.Qualify(Key),
            Icon = Icon,
            Help = Help.Map(scope.Worded),
            Keys = Keys,
            Focus = Focus.Map(scope.Qualify),
            Composed = Composed.Map<Func<Snapshot<TOuter>, SessionView, SolvedTheme, Seq<Group<TOuter>>>>(compose => (snapshot, session, theme) =>
                compose(scope.In(snapshot), session, theme).Map(group => group.Under(scope))),
        };
}

public sealed record Tool<TState>(string Name, params Seq<Group<TState>> Groups) : Page<TState>(Name, Groups) where TState : notnull {
    public Seq<Command<TState>> Actions { get; init; }
    public Func<TState, bool> Shown { get; init; } = static _ => true;

    public Tool<TOuter> Under<TOuter>(StateScope<TOuter, TState> scope) where TOuter : notnull
        => Lifted(new Tool<TOuter>(Name) {
            Actions = Actions.Map(action => action.Under(scope)),
            Shown = outer => scope.Read(outer).Exists(Shown),
        }, scope);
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

public sealed record Question<TAnswer>(string Title, TAnswer Initial, params Seq<Group<TAnswer>> Groups) where TAnswer : notnull {
    public Option<string> Accept { get; init; }
    public Option<string> Cancel { get; init; }
    public Option<Key> Focus { get; init; }
    public Emphasis Emphasis { get; init; } = Emphasis.Primary;

    public Question<TAnswer> In(Messages messages, CultureInfo culture) {
        StateScope<TAnswer, TAnswer> scope = StateScope.Localized<TAnswer>(messages, culture);
        return this with { Title = scope.Worded(Title), Accept = Accept.Map(scope.Worded), Cancel = Cancel.Map(scope.Worded), Groups = Groups.Map(group => group.Under(scope)) };
    }
}

public sealed record Toast(string Text) {
    public Option<Angle> Hue { get; init; }
    public Option<Progress> Progress { get; init; }
    public Option<(string Name, IO<Unit> Run)> Action { get; init; }

    public Toast In(Messages messages, CultureInfo culture)
        => this with {
            Text = messages.Localized(culture, Text),
            Action = Action.Map(action => (messages.Localized(culture, action.Name), action.Run)),
        };

    internal NodaTime.Duration Lifetime(Waits waits) => NodaTime.Duration.Max(waits.Reading.Least, waits.Reading.Each * new StringInfo(Text).LengthInTextElements);
}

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
