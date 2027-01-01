using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Media;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Interface<TState>(params Seq<Tool<TState>> Tools) where TState : notnull {
    public Seq<Pane<TState>> Panes { get; init; }
    public Seq<Row<TState>> Commands { get; init; }
    public Option<Func<TState, DataTransfer, Fin<IO<Unit>>>> Dropped { get; init; }
    public Option<Key> Start { get => field || Tools.Head.Map(static tool => tool.Key); init; }
    public PanelArrangement Docked { get; init; } = new(new Place.Panel());
    public PanelArrangement Undocked { get; init; } = new(new Place.Floating(UnitPoint.Center) { Movable = true, Region = Region.Active });
    public Option<CollapsedPanel> Collapsed { get; init; } = new CollapsedPanel.Handle();
    public Option<Func<Group<TState>, Seq<Row<TState>>>> Bar { get; init; }
    public Func<Snapshot<TState>, ElementStyle> Style { get; init; } = static _ => StyleRole.Panel;
    public Place NoticesAt { get; init; } = new Place.Floating(UnitPoint.Top);
    public int NoticeLimit { get; init; } = 3;
    public Option<Fraction> WhileHeld { get; init; }
    public Option<Shortcut> Hide { get; init; }
    public Option<Shortcut> Search { get; init; }
    public Func<Theme, Theme> Theme { get; init; } = identity;
    public Option<Arrangement> SearchArrangement { get; init; }
    public Func<TState, SessionView, Option<IO<Unit>>, Option<IO<Unit>>> Cancel { get; init; } = static (_, _, unhide) => unhide;
    public LivePicturePolicy LivePictures { get; init; } = new();
    public Messages Messages { get; init => field = value | Messages.Of(typeof(View).Assembly); } = Messages.Of(typeof(TState).Assembly) | Messages.Of(typeof(View).Assembly);

    public SessionLayout InitialLayout => new(Start.IfNone(Slots.Tools));
    internal PanelState Afloat => Icons.IsSome ? PanelState.Flyout : PanelState.Undocked;

    internal Option<CollapsedPanel.Icons> Icons
        => Collapsed.Bind(static held => held switch {
            CollapsedPanel.Icons icons => Some(icons),
            CollapsedPanel.Handle => Option<CollapsedPanel.Icons>.None,
        });

    // --- [OPENING]

    public IO<InterfaceSession<TState>> Open(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, TimeProvider clock)
        => InterfaceSession<TState>.Opened(host, store, layout, this, clock);

    public IO<InterfaceSession<TState>> Open(IPaneHost host, StateSource<TState> state, TimeProvider clock, Option<StateSource<SessionLayout>> layout = default)
        => InterfaceSession<TState>.Opened(host, state, layout.IfNone(() => StateSource.Held(InitialLayout)), this, clock);

    public Interface<TState> In(CultureInfo culture) {
        StateScope<TState, TState> scope = StateScope.Localized<TState>(Messages, culture);
        return this with {
            Tools = Tools.Map(tool => tool.Under(scope)),
            Panes = Panes.Map(pane => pane.Under(scope)),
            Commands = Commands.Map(row => row.Under(scope)),
            Bar = Bar.Map<Func<Group<TState>, Seq<Row<TState>>>>(rows => tools => rows(tools).Map(row => ReferenceEquals(row, tools) ? row : row.Under(scope))),
        };
    }

    // --- [PROJECTIONS]

    internal Seq<Row<TState>> Rows(SessionView view)
        => Tools.Map(static Row<TState> (tool) => tool.Entry([.. tool.Groups, .. tool.Actions], tool.Shown))
            + Panes.Map(Row<TState> (pane) => pane.Entry([.. pane.Open.ToSeq(), .. pane.Groups], state => pane.Shown(state, view))
                .Styled(keys: pane.Keys || pane.Open.Bind(static open => open.Keys), arrangement: pane.Arrangement)) + Commands;

    internal (Seq<Tool<TState>> Tools, Option<Tool<TState>> Current, Seq<Pane<TState>> Panes) Visible(Snapshot<TState> snapshot, SessionView view) {
        Option<TState> head = snapshot.Targets.Head;
        Seq<Tool<TState>> tools = Tools.Filter(tool => head.ForAll(tool.Shown)).Strict();
        Option<Tool<TState>> current = Current(tools, view.Tool);
        return (tools, current, Panes.Filter(pane => (!view.Hidden || pane.WhileHidden) && head.Exists(state => pane.Shown(state, view))
            && (pane.Tools.IsEmpty || current.Exists(tool => pane.Tools.Exists(tool.Key.Equals)))).Strict());
    }

    // --- [PLACES]

    public SessionLayout Opened(SessionLayout layout, Key tool) {
        PanelState back = Icons.IsSome ? PanelState.Flyout : PanelState.Docked;
        return layout with {
            Tool = tool,
            Panel = layout.Panel.Map(docked: PanelState.Docked, undocked: PanelState.Undocked, flyout: PanelState.Flyout, collapsed: back, closed: back),
        };
    }

    internal SessionLayout Toggled(SessionLayout layout, Key tool)
        => layout.Panel == PanelState.Flyout && layout.Tool == tool ? layout with { Panel = PanelState.Collapsed } : Opened(layout, tool);

    internal Option<PanelArrangement> Arranged(PanelState state)
        => state.Switch(
            this,
            docked: static held => Some(held.Docked),
            undocked: static held => Some(held.Undocked),
            flyout: static held => held.Icons.Map(static icons => icons.Flyout) || Some(held.Undocked),
            collapsed: static held => held.Collapsed.IsNone ? Some(held.Docked) : None,
            closed: static _ => None);

    internal static Option<Tool<TState>> Current(Seq<Tool<TState>> shown, Option<Key> chosen) => chosen.Bind(key => shown.Find(tool => tool.Key == key)) || shown.Head;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Interface {
    public static Interface<TState> Of<TState>(Func<TState, View> view, string name = "") where TState : notnull
        => new(new Tool<TState>(name) {
            Key = Slots.Tools,
            Groups = [],
            Icon = None,
            Drawn = Some<Func<Form<TState>, View>>(form => form.State.Targets.Head.Map(view).IfNone(View.Empty)),
        }) {
            Docked = new PanelArrangement(new Place.Panel()) { Lines = [[PanelPart.Content]] },
            Collapsed = None,
            Style = static _ => ElementStyle.None,
        };
}
