using System.Collections.Concurrent;
using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class InterfaceSession<TState> : IAsyncDisposable where TState : notnull {
    private sealed record Held(Mount Mount, SessionState State, Snapshot<TState> Snapshot, long Revision) {
        internal Seq<(Key Key, Toast Toast)> Toasts { get; init; }
        internal Seq<(object Asked, PaneContent Pane, IO<Unit> Dismissed, Option<(Key Pane, Key Node)> Returns)> Questions { get; init; }
        internal Option<(string Query, Seq<Row<TState>> Rows)> Search { get; init; }
        internal Option<UnitPoint> DockEdge { get; init; }
        internal Option<Key> SceneHover { get; init; }
        internal HashMap<KeyEquivalent, IO<Unit>> Holding { get; init; }
        internal Option<PendingChord<Binding>> Pending { get; init; }
        internal LivePictures.State Pictures { get; init; } = new();
        internal FrameSchedule Schedule { get; init; } = new FrameSchedule.Event();
        internal Presentation Presented { get; init; } = Presentation.Empty;
        private uint Told { get; init; }

        internal SessionView View => new(Mount.Stage.Untoned, State.Layout.Panel, State.Layout.Tool, State.Hidden) {
            Spot = State.Spot,
            Hover = from key in State.Hovered
                    from path in Mount.Pointers.Hover.Head
                    from frame in Mount.Laid.Map.Staged(path)
                    select (key, frame),
        };

        internal Held Notified(Toast toast, Interface<TState> declared)
            => declared.NoticeLimit <= 0 ? this : this with { Toasts = Toasts.Add((new Key.Ordinal(Told), toast)), Told = Told + 1 };
    }

    private sealed record Binding(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> Struck) {
        internal Option<IO<Unit>> Released { get; init; }
    }

    private sealed record Turn(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> Step) {
        internal Option<Action> Dropped { get; init; }
    }

    private sealed record TurnResult(Turn Turn, Fin<Unit> Outcome) {
        internal bool Taken { get; init; }
        internal Seq<IO<Unit>> Effects { get; init; }
    }

    private static readonly Seq<(Key Key, Seq<Key> Segments)> s_properties = toSeq(Property.Derived<TState>()
        .Map(static property => (property.Key, property.Key.Segments))
        .Filter(static property => !property.Segments.IsEmpty).OrderByDescending(static property => property.Segments.Count)).Strict();

    private readonly LivePictures _pictures;
    private readonly SessionPanes<TState> _panes;
    private readonly IPaneHost _host;
    private readonly IO<bool> _refresh;
    private readonly StateSource<SessionLayout> _layout;
    private readonly Interface<TState> _declared;
    private readonly Func<CultureInfo, Interface<TState>> _localized;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly NodaTime.Duration _origin;
    private readonly ITimer _timer;
    private readonly Broadcast<SessionState> _changes = new(replay: true);
    private readonly Atom<Seq<IO<Unit>>> _subscriptions = Atom(Seq<IO<Unit>>());
    private readonly AsyncLocal<bool> _insideTurn = new();
    private readonly TaskCompletionSource<Fin<Unit>> _ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly ConcurrentQueue<Turn> _turns = new();
    private HashSet<ResourceCache<HitShape, Outline>> _outlines;
    private Presentation _shown = Presentation.Empty;
    private Option<NodaTime.Duration> _deadline;
    private IO<Unit> _close = unitIO;
    private Held _applied;
    private bool _turning;
    private bool _closed;
    private bool _released;

    private InterfaceSession(IPaneHost host, IO<Snapshot<TState>> snapshot, StateSource<SessionLayout> layout, Interface<TState> declared,
        TimeProvider clock, Held held) {
        (_host, _layout, _declared, _clock, _applied, _epoch) = (host, layout, declared, clock, held, clock.GetTimestamp());
        _origin = clock.GetElapsedTime(0L, _epoch).ToDuration();
        _refresh = snapshot.Bind(next => Stepped(current => {
            Snapshot<TState> shown = next with { Hovered = current.State.Hovered };
            return shown == current.Snapshot ? Unchanged(current) : Reshown(current with { Snapshot = shown }, current.State);
        }));
        _pictures = new LivePictures(declared.LivePictures);
        _localized = memo<CultureInfo, Interface<TState>>(declared.In);
        _panes = new SessionPanes<TState>(
            declared.Messages,
            Relaid,
            Show,
            key => Stepped(next => Reshown(next with { Toasts = next.Toasts.Filter(toast => toast.Key != key) }, next.State)).Map(static _ => unit),
            (pane, words) => Stepped(next => (next, Dispatch.Empty.Requesting(new HostRequest.Announce(new Key.Path([pane]), words, LiveRegion.Polite)))).Map(static _ => unit),
            edit => Stepped(next => next.Search.Match(
                Some: open => edit.Phase == EditPhase.Cancel ? Unsearched(next)
                    : edit.Change(open.Query).Bind(query => Reshown(next with { Search = Some(open with { Query = query }) }, next.State)),
                None: () => Unchanged(next))).Map(static _ => unit),
            Stepped(next => Reshown(next with { Search = None }, next.State)).Map(static _ => unit));
        _timer = clock.CreateTimer(_ => Elapsed(), state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    public IO<SessionState> Shown => IO.lift(() => Volatile.Read(ref _applied).State);

    public IO<(SessionView View, SolvedTheme Theme, Option<Key> Hovered)> Observed
        => IO.lift(() => Volatile.Read(ref _applied)).Map(static held => (held.View, held.Mount.Theme,
            held.State.Hovered || held.Mount.Keys.Focus.Filter(static focus => focus.Traversed).Bind(focus => Named(held.Mount, focus.Node))));

    public Source<SessionState> Changed => _changes.Source;

    public IO<Presentation> Presented => IO.lift(() => Volatile.Read(ref _applied).Presented);

    private bool Closed => Volatile.Read(ref _closed);
    private NodaTime.Duration Now => _clock.GetElapsedTime(_epoch).ToDuration();

    internal static IO<InterfaceSession<TState>> Opened(IPaneHost host, StateSource<TState> state, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        => host.Invoke(host.Appearance).Bind(appearance => state.Open(appearance.Format)).Transferring(
            store => Opened(host, store, layout, declared, clock).Map(session => {
                session._close = store.Close();
                return session;
            }));

    internal static IO<InterfaceSession<TState>> Opened(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        => host.Invoke((from stage in host.Stage
                        from appearance in host.Appearance
                        from snapshot in store.Now
                        from theme in IO.lift(() => appearance.Solved(declared.Theme))
                        from kept in layout.Read
                        select new InterfaceSession<TState>(host, store.Now, layout, declared, clock, new Held(
                            Mount.Over(stage, theme, appearance.Fonts), new SessionState(kept.Head.IfNone(() => declared.InitialLayout)), snapshot, 0L)))
            .Transferring(
                session => from shown in session.Stepped(held => session.Reshown(held, held.State))
                           from listened in session.Subscribe(host.Listen(session.Answered), _ => host.Listen(static _ => IO.pure(value: false)))
                           from snapshots in session.Subscribe(store.Changed.ReduceIO(unit, (_, _) =>
                               session.Posted(session._refresh).Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel)
                           from layouts in session.Subscribe(layout.Changed.ReduceIO(unit, (_, _) =>
                               session.Posted(layout.Read.Bind(read => session.Stepped(held =>
                                   session.Reshown(held, held.State with { Layout = read.Head.IfNone(held.State.Layout) }))))
                                   .Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel)
                           select session));

    private IO<Unit> Subscribe<T>(IO<T> acquire, Func<T, IO<Unit>> release)
        => acquire.Transferring(held => {
            IO<Unit> cleanup = release(held);
            return _subscriptions.SwapIO(current => current.Add(cleanup)).Map(unit);
        }, held => release(held));

    private static Fin<(Held Next, Dispatch Dispatch)> Ran(Held held, IO<Unit> effect) => (held, Dispatch.Empty with { Effects = [effect], Taken = true });
    private static Fin<(Held Next, Dispatch Dispatch)> Unchanged(Held held) => (held, Dispatch.Empty);

    private static Fin<(Held Next, Dispatch Dispatch)> Settled(Held held, (Mount Next, Dispatch Dispatch) stepped)
        => (held with {
            Mount = stepped.Next,
            DockEdge = stepped.Next.Stage.DockEdge || held.DockEdge,
        }, stepped.Dispatch);

    private static Option<Key> Named(Mount mount, Seq<Key> path) {
        Seq<Key> segments = path.Flattened;
        return mount.Laid.Map.Owners(path).Choose(owner => owner.Interaction is Interaction.Choose choose
            ? new ChoiceTiles(choose, owner.Layout).Under(path).Map(static tile => tile.Key)
            : None).Head
            || mount.Laid.Map.Node(path).Bind(static layout => layout.View.Case<View.Mark>()).Bind(static mark => mark.Key)
            || s_properties.Find(property => segments.AsSpan().IndexOf(property.Segments.AsSpan()) >= 0).Map(static property => property.Key)
            || path.Rev().Find(static key => key is Key.Named or Key.Path);
    }

    // --- [STEPS]

    public IO<Unit> Show(Func<SessionState, SessionState> change) => Stepped(held => Reshown(held, change(held.State))).Map(static _ => unit);

    public IO<Unit> PointScene(Option<Key> key)
        => Stepped(held => Unchanged(held with { SceneHover = key })).Map(static _ => unit);

    public IO<Option<TAnswer>> Ask<TAnswer>(Question<TAnswer> question) where TAnswer : notnull
        => Observed.Bind(shown => StateSource.Held(question.Initial).Open(shown.Theme.Host.Format)).Using(store =>
            from first in store.Now
            let answered = new TaskCompletionSource<Option<TAnswer>>(TaskCreationOptions.RunContinuationsAsynchronously)
            from dialog in use(Stepped(held => Reshown(held with {
                Questions = held.Questions.Add(_panes.Questioned(question, first, answered, held.Mount)),
            }, held.State, question.Focus.Map(static focus => (Pane: Slots.Question, Node: focus)))).Map(_ => answered), Dismissed).Uninterrupted
            from following in use(store.Changed.ReduceIO(unit, (_, next) => Posted(Stepped(held => Reshown(held with {
                Questions = held.Questions.Map(open => ReferenceEquals(open.Asked, dialog)
                    ? open with { Pane = _panes.Questioned(question, next, dialog, held.Mount).Pane } : open),
            }, held.State))).Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel).Uninterrupted
            from answer in IO.liftAsync(env => Closed ? Task.FromResult(Option<TAnswer>.None) : dialog.Task.WaitAsync(env.Token))
            select answer);

    private IO<Unit> Dismissed(object asked)
        => Posted(Stepped(held => Reshown(held with {
            Questions = held.Questions.Filter(open => !ReferenceEquals(open.Asked, asked)),
        }, held.State, held.Questions.Last.Filter(open => ReferenceEquals(open.Asked, asked)).Bind(static open => open.Returns))));

    public IO<T> Lending<T>(IO<T> work)
        => IO.lift(() => Volatile.Read(ref _applied).Mount).Bind(mount => mount.Keys.Pane.Bind(_ => mount.Returns).Match(
            Some: returns => work.Ensuring(Posted(Stepped(held => Reshown(held, held.State, returns)))),
            None: () => work));

    public IO<Unit> Tell(Toast toast) => Stepped(held => Reshown(held.Notified(toast, _declared), held.State)).Map(static _ => unit);

    public IO<ViewRenderer> Renderer(Option<Key> region = default)
        => from appearance in _host.Appearance
           from held in IO.lift(() => Volatile.Read(ref _applied))
           from theme in IO.lift(() => appearance.Solved(theme => _declared.Theme(theme) with { Motion = MotionLevel.None }))
           select new ViewRenderer(held.Mount.Measured(held.Mount.Stage, theme, Now).Next, region);

    public IO<Option<SKSize>> Preferred(Key pane, SKSize offered) => IO.lift(() => Volatile.Read(ref _applied).Mount.Preferred(pane, offered));

    private IO<Unit> Relaid(Func<SessionLayout, SessionLayout> change) => _layout.Write(new Commit<SessionLayout>(nameof(SessionLayout), layout => change(layout)));

    private Fin<(Held Next, Dispatch Dispatch)> Reshown(Held held, SessionState state, Option<(Key Pane, Key Node)> focus = default) {
        Held next = held with { State = state, Snapshot = held.Snapshot with { Hovered = state.Hovered } };
        Mount mount = state.Layout.Tool == held.State.Layout.Tool ? held.Mount
            : held.Mount with { Laid = held.Mount.Laid with { Pictures = [] } };
        Seq<PaneContent> contents = _panes.Build(_localized(mount.Theme.Host.Format.Culture), mount, next.State, next.View, next.Snapshot, next.DockEdge,
            next.Toasts, next.Questions.Last.Map(static question => question.Pane), next.Search);
        return from shown in mount.Show(contents, Now)
               let entered = from aim in focus || Entered(held, state, contents)
                             where !shown.Next.Laid.Map.Inert(aim.Pane)
                             from tree in shown.Next.Laid.Trees.Find(aim.Pane)
                             from path in tree.Index.Keys.ToSeq().Find(aim.Node.Ends)
                             select (Key)new Key.Path(path)
               let requested = state.Focused == held.State.Focused ? entered : state.Focused
               let focused = requested.IsNone && state.Focused == held.State.Focused ? (shown.Next, Dispatch: Dispatch.Empty) : shown.Next.Focus(requested, Now)
               select (next with { Mount = focused.Next }, shown.Dispatch.Combine(focused.Dispatch));
    }

    private Option<(Key Pane, Key Node)> Entered(Held held, SessionState state, Seq<PaneContent> contents) {
        Seq<Key> appeared = toSeq(contents.Map(static content => content.Pane).Except(held.Mount.Laid.Contents.Map(static content => content.Pane))).Strict();
        return held.Revision is 0L || held.State.Hidden != state.Hidden ? None
            : _declared.Panes.Filter(pane => appeared.Exists(pane.Key.Equals)).Choose(static pane => pane.Focus.Map(node => (Pane: pane.Key, Node: node))).Last
                || _declared.Tools.Find(tool => tool.Key == state.Layout.Tool && (tool.Key != held.State.Layout.Tool || appeared.Exists(Slots.Tools.Equals)))
                    .Bind(static tool => tool.Focus).Map(static node => (Pane: Slots.Tools, Node: node));
    }

    private Fin<(Held Next, Dispatch Dispatch)> Searched(Held held, Seq<Row<TState>> rows)
        => Reshown(held with { Search = Some(("", rows)) }, held.State);

    private Fin<(Held Next, Dispatch Dispatch)> Unsearched(Held held)
        => Reshown(held with { Search = None }, held.State)
            .Map(shown => (shown.Next, shown.Dispatch with { Effects = shown.Dispatch.Effects.Add(CommandState.CancelPreview(held.Snapshot)) }));

    private IO<bool> Answered(HostSignal signal)
        => signal switch {
            InputEvent.Closed closed => Responded(held => (closed.Pane == Some(Slots.Tools), closed.Pane == Some(Slots.Question), closed.Pane == Some(Slots.Search)) switch {
                (true, _, _) => Ran(held, Relaid(layout => _declared.Collapsed.IsNone ? layout
                    : layout with { Panel = layout.Panel == PanelState.Flyout ? PanelState.Collapsed : PanelState.Closed })),
                (false, true, _) => held.Questions.Last.Map(question => Ran(held, question.Dismissed)).IfNone(() => Unchanged(held)),
                (false, false, true) => Unsearched(held),
                (false, false, false) => Unchanged(held),
            }),
            InputEvent input => Responded(held => Untaken(held, input, held.Mount.Received(held.Presented, input, Now))),
            Stage stage => Stepped(held => Settled(held, held.Mount.Measured(stage, held.Mount.Theme, Now))
                .Map(settled => stage.Phase == StagePhase.Active ? settled : (settled.Next with { Holding = [], Pending = None },
                    settled.Dispatch with { Effects = settled.Dispatch.Effects + toSeq(settled.Next.Holding.Values) }))),
            HostAppearance appearance => Stepped(held => appearance.Solved(_declared.Theme)
                .Bind(theme => Settled(held, held.Mount.Measured(held.Mount.Stage, theme, Now)))),
            Option<Spot> spot => Stepped(held => Reshown(held, held.State with { Spot = spot })),
            NodaTime.Duration target => Stepped(held => target - _origin is var at && at < held.Mount.Laid.LastTick ? Unchanged(held)
                : Settled(held with { Pictures = held.Pictures.Presented(held.Snapshot.Held.IsSome, at, _declared.LivePictures.InteractiveFrameInterval) }, held.Mount.Advance(at))),
            null => IO.pure(value: false),
        };

    // --- [KEYS]

    private Fin<(Held Next, Dispatch Dispatch)> Untaken(Held held, InputEvent input, (Mount Next, Dispatch Dispatch) stepped)
        => from settled in Settled(held, stepped)
           let lifted = input is InputEvent.Released up ? Some(up.Key.Canonical) : None
           let keys = settled.Next.Holding.Released(input is InputEvent.Unfocused || held.Mount.Keys.Modifiers != stepped.Next.Keys.Modifiers, lifted)
           let next = settled.Next with { Holding = keys.Holding, Pending = input is InputEvent.Pressed or InputEvent.Unfocused ? None : settled.Next.Pending }
           from answered in input is InputEvent.Pressed pressed && !stepped.Dispatch.Taken
               ? Chorded(next, held.Pending, pressed).IfNone(() => Unchanged(next)) : Unchanged(next)
           select (answered.Next, (settled.Dispatch with {
               Effects = settled.Dispatch.Effects + keys.Released,
               Taken = settled.Dispatch.Taken || lifted.Exists(held.Holding.ContainsKey),
           }).Combine(answered.Dispatch));

    private Option<Fin<(Held Next, Dispatch Dispatch)>> Chorded(Held held, Option<PendingChord<Binding>> pending, InputEvent.Pressed pressed)
        => (pressed.Key.Canonical is ConsoleKey.Escape ? Cancelled(held)
            : PendingChord<Binding>.Struck(pending, held.Holding, struck => Bindings(held, struck), pressed, held.Mount.Theme.Host, Now,
                held.Mount.Keys.Entering.IsSome, static target => target.Released).Map(hit => {
                    Held next = held with { Pending = hit.Pending, Holding = hit.Holding };
                    return hit.Fired.Match(Some: target => target.Struck(next), None: () => Unchanged(next));
                })).Map(static struck => struck.Map(static done => (done.Next, done.Dispatch with { Taken = true })));

    private Option<Fin<(Held Next, Dispatch Dispatch)>> Cancelled(Held held)
        => (held.Search.IsSome, held.Questions.Last) switch {
            (true, _) => Some(Unsearched(held)),
            (false, { IsSome: true } question) => question.Map(open => Ran(held, open.Dismissed)),
            (false, _) => held.Snapshot.Targets.Head.Bind(head => _declared.Cancel(head, held.View,
                    held.State.Hidden ? Some(Show(static state => state with { Hidden = false })) : None))
                .Map(effect => Ran(held, effect))
                || _declared.Visible(held.Snapshot, held.View).Panes.Rev().Find(pane => pane.Open.IsSome && SessionPanes<TState>.Opened(held.Snapshot, pane))
                    .Bind(static pane => pane.Open).Map(open => Ran(held,
                        open.Member.In(held.Snapshot).Write(EditPhase.Commit, value: false) >> _refresh.Map(static _ => unit)))
                || (held.State.Layout.Panel == PanelState.Flyout ? Some(Ran(held, Relaid(static layout => layout with { Panel = PanelState.Collapsed }))) : None)
                || (held.Mount.Keys.Pane.IsSome && !held.Mount.Stage.Window ? Some(Settled(held, held.Mount.Focus(None, Now))) : None),
        };

    private Seq<(Binding Target, Shortcut Keys)> Bindings(Held held, Func<Shortcut, bool> struck) {
        Snapshot<TState> snapshot = held.Snapshot;
        Interface<TState> localized = _localized(held.Mount.Theme.Host.Format.Culture);
        (Seq<Tool<TState>> tools, Option<Tool<TState>> current, Seq<Pane<TState>> panes) = localized.Visible(snapshot, held.View);
        Seq<(Binding Target, Shortcut Keys, bool Kept)> declared =
            Toolbar<TState>.Shown(localized.Commands, snapshot, descendants: true).Choose(row => Bound(row.Key, row.Keys, keys => Acted(snapshot, row, keys)))
            + tools.Choose(tool => Bound(tool.Key, tool.Keys, _ => new Binding(next => Ran(next, Relaid(layout => localized.Opened(layout, tool.Key))))))
            + current.Bind(tool => Bound(tool.SearchField, tool.Search.Keys, _ =>
                new Binding(next => Reshown(next, next.State, (Pane: Slots.Tools, Node: tool.SearchField))))).ToSeq()
            + panes.Choose(pane => Bound(pane.Key, pane.Keys || pane.Open.Bind(static open => open.Keys), keys => pane.Open.Match(
                Some: open => CommandState.Targets(snapshot).ForAll(open.Shown) ? Acted(snapshot, open, keys) : None,
                None: () => pane.Focus.Map(node => new Binding(next => Reshown(next, next.State, (Pane: pane.Key, Node: node)))))));
        return _declared.Hide.Filter(struck).Map(keys => (Target: new Binding(next => Reshown(next, next.State with { Hidden = !next.State.Hidden })), Keys: keys)).ToSeq()
            + _declared.Search.Filter(struck).Map(keys => (Target: new Binding(next => Searched(next, localized.Rows(next.View))), Keys: keys)).ToSeq()
            + toSeq(declared.OrderByDescending(static row => row.Kept)).Map(static row => (row.Target, row.Keys));

        Option<(Binding Target, Shortcut Keys, bool Kept)> Bound(Option<Key> key, Option<Shortcut> authored, Func<Shortcut, Option<Binding>> bind)
            => from row in key.Bind(held.State.Layout.Keys.Find).Map(static keys => (Keys: keys, Kept: true)) || authored.Map(static keys => (Keys: keys, Kept: false))
               where struck(row.Keys)
               from target in bind(row.Keys)
               select (target, row.Keys, row.Kept);
    }

    private Option<Binding> Acted(Snapshot<TState> snapshot, Row<TState> row, Shortcut keys)
        => row switch {
            Command<TState> command => CommandState.Resolve(command, snapshot) switch {
                CommandState<TState>.Offered { Choices: var choices } => Some(new Binding(next => Searched(next, choices))),
                CommandState<TState>.Executable { Run: var run } => Some(new Binding(next => Ran(next, run))),
                CommandState<TState>.Refused => None,
            },
            Field<TState, bool> flag => flag.Member.In(snapshot) switch { { Settable: false } or { Refused.IsSome: true } => None,
                var bound => keys switch {
                    Shortcut.Held => Some(new Binding(next => Ran(next, bound.Write(EditPhase.Commit, value: true))) {
                        Released = Some(bound.Write(EditPhase.Commit, value: false)),
                    }),
                    Shortcut.Pressed => Some(new Binding(next => Ran(next, bound.Write(EditPhase.Commit, !bound.Value.IfNone(noneValue: false))))),
                },
            },
            Group<TState> group => Some(new Binding(next => Searched(next, group.Children))),
            Field<TState> or Display<TState> => None,
        };

    // --- [TURNS]

    private IO<bool> Responded(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step)
        => Stepped(held => step(held).Map(next => {
            Seq<IO<Unit>> actions = next.Dispatch.Effects;
            object owner = held.Questions.Last.Map(static question => question.Asked).IfNone(this);
            return actions.IsEmpty ? next : (next.Next, next.Dispatch with {
                Effects = [_host.Dispatch(owner, actions.IterM(identity))],
            });
        }));

    private IO<bool> Stepped(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step)
        => from turn in IO.lift(() => new Turn(step))
           from ran in _host.Invoke(IO.lift(() => Queued(turn)).Bind(_ => Drained))
           from followed in Followed(ran)
           select ran.Exists(result => ReferenceEquals(result.Turn, turn) && result.Taken);

    private IO<Unit> Posted<T>(IO<T> step) => _host.Invoke(step).Map(static _ => unit).Catch(static _ => unitIO).As();

    private bool Queued(Turn turn) {
        _turns.Enqueue(turn);
        if (!Closed) return true;
        Dropped();
        return false;
    }

    private void Dropped() {
        Seq<Action> releases = [];
        while (_turns.TryDequeue(out Turn? turn)) releases += turn.Dropped.ToSeq();
        Disposables.DisposeAll(releases);
    }

    private IO<Seq<TurnResult>> Drained
        => IO.lift(() => !Interlocked.Exchange(ref _turning, value: true)).Bind(owned => owned
            ? Monad.recur(Seq<TurnResult>(), Advanced).As().Ensuring(_ => Rested()).Holding(_insideTurn, value: true)
            : IO.pure(Seq<TurnResult>())).Uninterrupted;

    private K<IO, Next<Seq<TurnResult>, Seq<TurnResult>>> Advanced(Seq<TurnResult> ran)
        => !Closed && _turns.TryDequeue(out Turn? turn)
            ? Taken(turn).Map(result => Next.Loop<Seq<TurnResult>, Seq<TurnResult>>(ran.Add(result)))
            : IO.pure(Next.Done<Seq<TurnResult>, Seq<TurnResult>>(ran));

    private IO<Unit> Rested() {
        _turning = false;
        return Closed ? Released() : unitIO;
    }

    private IO<TurnResult> Taken(Turn turn)
        => (from done in IO.lift(() => Committed(turn.Step))
            from outcome in Outward(done.Prior, done.Next, done.Dispatch, done.Pictures).RunEvery().Try().runFin.As()
            select new TurnResult(turn, outcome) { Taken = done.Dispatch.Taken, Effects = done.Dispatch.Effects })
            .Catch(error => IO.pure(new TurnResult(turn, error))).As();

    private Fin<(Held Prior, Held Next, Dispatch Dispatch, LivePictures.Plan Pictures)> Committed(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step) {
        Held prior = _applied;
        return step(prior).Bind(next => Refreshed(prior, next)).Bind(shown => Planned(prior, shown.Next, shown.Dispatch)).Map(planned => {
            Mount mount = planned.Next.Mount;
            bool animates = planned.Next.Schedule is FrameSchedule.Frame;
            Held next = planned.Next with {
                Revision = prior.Revision + 1L,
                Presented = ReferenceEquals(mount, prior.Mount) && prior.Presented.Animates == animates ? prior.Presented
                    : mount.Presenting(prior.Mount, prior.Presented, planned.Dispatch.Damaged, animates),
            };
            _outlines = _outlines.Union(Outlined(mount.Laid));
            Volatile.Write(ref _applied, next);
            return (prior, next, planned.Dispatch, planned.Pictures);
        });
    }

    private Seq<IO<Unit>> Outward(Held prior, Held next, Dispatch dispatch, LivePictures.Plan pictures)
        => (ReferenceEquals(next.Presented, _shown) ? [] : Seq(_host.Present(next.Presented).Bind(_ => IO.lift(() => Kept(next)))))
            + _pictures.Enact(pictures, Rendered)
            + Seq(IO.lift(Armed))
            + dispatch.Requests.Map(request => _host.Request(Answerable(request)))
            + dispatch.Lifted.Map(lifted => lifted.Bind(_host.Request))
            + (prior.State == next.State ? [] : Seq(_changes.Publish(next.State)));

    private HostRequest Answerable(HostRequest request) {
        return request switch {
            HostRequest.Paste paste => paste with { Answer = transfer => Answered(mount => mount.Pasted(paste.Number, transfer)) },
            HostRequest.Browse browse => browse with { Answer = path => Answered(mount => mount.Browsed(browse.Field, path)) },
            HostRequest.Drag or HostRequest.Copy or HostRequest.Announce or HostRequest.Haptic => request,
        };

        IO<Unit> Answered(Func<Mount, Mount> step) => Responded(held => Settled(held, held.Mount.Answered(step, Now))).Map(static _ => unit);
    }

    private Unit Kept(Held shown) {
        HashSet<ResourceCache<HitShape, Outline>> drawn = Outlined(shown.Mount.Laid);
        HashSet<ResourceCache<HitShape, Outline>> prior = _outlines;
        (_outlines, _shown) = (drawn, shown.Presented);
        Disposables.DisposeAll(toSeq(prior.Except(drawn)).Map<Action>(static cache => cache.Dispose));
        return unit;
    }

    private IO<Unit> Followed(Seq<TurnResult> ran) {
        Seq<IO<Unit>> effects = Closed ? [] : ran.Bind(static result => result.Effects).Strict();
        return ((effects.IsEmpty ? [] : Seq(_host.Invoke(effects.IterM(identity)))) + ran.Map(static result => IO.lift(result.Outcome))).RunEvery();
    }

    private IO<Unit> Rendered(LivePictures.Well well, EnvIO scope) {
        return IO.liftVAsync(() => well.Picture.Render(well.Pixels, image => Shown(image, finished: false)).RunAsync(scope)).Try().Run().As()
            .Ensuring(_pictures.Settled(scope))
            .Bind(result => Shown(result, finished: true))
            .Ensuring(IO.lift(scope.Dispose)).Fork().Map(static _ => unit);

        IO<Unit> Shown(Fin<ImageSource> result, bool finished)
            => IO.lift(() => Queued(new Turn(held => Unchanged(held with { Pictures = _pictures.Received(held.Pictures, well, scope, result, finished) })) {
                Dropped = Some<Action>(() => result.Iter(static image => image.Dispose())),
            })).Bind(queued => queued ? Posted(Drained.Bind(Followed)) : unitIO).Uninterrupted;
    }

    private Fin<(Held Next, Dispatch Dispatch)> Refreshed(Held prior, (Held Next, Dispatch Dispatch) stepped) {
        Option<Key> hover = Hovered(stepped.Next);
        Held next = stepped.Next.State.Hovered == hover ? stepped.Next : stepped.Next with { State = stepped.Next.State with { Hovered = hover } };
        bool changed = next.Mount.Unfit != prior.Mount.Unfit;
        CultureInfo culture = next.Mount.Theme.Host.Format.Culture;
        Held notified = changed ? _localized(culture).Panes.Choose(pane =>
            from reason in next.Mount.Unfit.Find(pane.Key)
            where pane.Open.IsNone && prior.Mount.Unfit.Find(pane.Key).ForAll(previous => previous != reason)
            select new Toast(Fault.Of(reason, pane.Name).Message)).Fold(next, (held, toast) => held.Notified(toast, _declared)) : next;
        return (changed || next.Mount.Stage != prior.Mount.Stage || next.State.Hovered != prior.State.Hovered
            || !culture.Equals(prior.Mount.Theme.Host.Format.Culture) ? Reshown(notified, next.State) : Unchanged(next))
            .Map(shown => (shown.Next, stepped.Dispatch.Combine(shown.Dispatch)))
            .MapFail(error => Discarded(error, next.Mount.Laid, prior.Mount.Laid));
    }

    private static Option<Key> Hovered(Held held)
        => held.Mount.Pointers.Hover.Head.Match(Some: path => Named(held.Mount, path),
            None: () => held.Mount.Pointers.Capture.IsSome || held.State.Hidden || held.Mount.Stage.Phase != StagePhase.Active ? None : held.SceneHover);

    private Fin<(Held Next, Dispatch Dispatch, LivePictures.Plan Pictures)> Planned(Held prior, Held held, Dispatch output) {
        Mount mount = held.Mount;
        LivePictures.State resolved = _pictures.Reconciled(held.Pictures, mount, prior.State.Layout.Tool != held.State.Layout.Tool);
        HashMap<Seq<Key>, Fin<ImageSource>> images = resolved.Displayed;
        Fin<(Mount Next, Dispatch Dispatch)> prepared = images == mount.Laid.Pictures ? (mount, Dispatch.Empty)
            : (mount with { Laid = mount.Laid with { Pictures = images } }).Show(mount.Laid.Contents, Now);
        return prepared.Map(shown => {
            Dispatch dispatch = output.Combine(shown.Dispatch);
            LivePictures.Plan plan = _pictures.Planned(prior.Pictures, held.Pictures, resolved, shown.Next,
                held.Snapshot.Held.IsSome, held.Snapshot.Held == prior.Snapshot.Held, held.Snapshot.Held);
            return (held with {
                Mount = shown.Next,
                Pictures = plan.Next,
                Schedule = plan.Waits ? new FrameSchedule.Frame() : ReferenceEquals(shown.Next, prior.Mount) ? prior.Schedule : dispatch.Schedule,
            }, dispatch, plan);
        }).MapFail(error => Discarded(error, mount.Laid, prior.Mount.Laid,
            toSeq((held.Pictures.Leases + resolved.Leases).Except(prior.Pictures.Leases)).Map<Action>(static lease => lease.Dispose)));
    }

    private static HashSet<ResourceCache<HitShape, Outline>> Outlined(StageLayout laid) => toHashSet(laid.Trees.Values.ToSeq().Map(static tree => tree.Outlines));

    private static Error Discarded(Error error, StageLayout source, StageLayout keeping, Seq<Action> releases = default)
        => Try.lift(() => Disposables.DisposeAll(toSeq(Outlined(source).Except(Outlined(keeping))).Map<Action>(static cache => cache.Dispose) + releases))
            .Run().Match(Succ: _ => error, Fail: failed => error + failed);

    private Unit Armed() {
        Option<NodaTime.Duration> next = _applied.Schedule is FrameSchedule.At at ? Some(at.Due) : None;
        TimeSpan due = next.Map(at => TimeSpan.FromMilliseconds(double.Ceiling(double.Max(0d, (at - Now).TotalMilliseconds)))).IfNone(Timeout.InfiniteTimeSpan);
        _deadline = next == _deadline || _timer.Change(due, Timeout.InfiniteTimeSpan) ? next : _deadline;
        return unit;
    }

    private void Elapsed()
        => ignore(Posted(IO.lift(() => { _deadline = None; }).Bind(_ => Stepped(held => Settled(held, held.Mount.Advance(Now))))).RunSafe());

    // --- [CLEANUP]

    private IO<Unit> Closing
        => IO.lift(() => Interlocked.Exchange(ref _closed, value: true)).Bind(closed => closed ? unitIO
            : _host.Invoke(Drained).Map(unit).Ensuring(outcome => outcome.IsFail ? Released() : unitIO));

    public IO<Unit> Close()
        => (Closing >> IO.liftAsync(env => _ended.Task.WaitAsync(env.Token)).Bind(static ended => IO.lift(ended))).Uninterrupted;

    public async ValueTask DisposeAsync()
        => _ = await (_insideTurn.Value ? Closing : Close()).RunAsync().ConfigureAwait(false);

    private IO<Unit> Released() {
        if (Interlocked.Exchange(ref _released, value: true)) return unitIO;
        Held held = _applied;
        return (Seq(IO.lift(_timer.Dispose), IO.lift(Dropped))
            + _subscriptions.Value.Rev()
            + held.Questions.Map(static question => question.Dismissed)
            + held.Mount.Released
            + toSeq(held.Holding.Values)
            + Seq(_host.Present(Presentation.Empty))
            + toSeq(_outlines).Map(static cache => IO.lift(cache.Dispose))
            + Seq(IO.lift(() => _pictures.Close(held.Pictures)), IO.lift(_changes.Complete), _close)).RunEvery()
            .Ensuring(outcome => IO.lift(() => _ended.TrySetResult(outcome)));
    }
}
