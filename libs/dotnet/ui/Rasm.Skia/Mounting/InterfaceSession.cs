using System.Globalization;
using Microsoft.VisualStudio.Threading;
using Rasm.Traversals;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Mounting;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class InterfaceSession<TState> : IDisposable where TState : notnull {

    // --- [STATE]

    private static readonly Seq<(Key Key, Seq<Key> Segments)> s_properties = toSeq(Property.Derived<TState>()
        .Map(static property => (property.Key, new Key.Path([property.Key]).Segments))
        .Filter(static property => !property.Segments.IsEmpty).OrderByDescending(static property => property.Segments.Count)).Strict();

    private sealed record Held(Mount Mount, SessionState State, Snapshot<TState> Snapshot, long Revision) {
        internal Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Toasts { get; init; }
        internal Seq<(object Asked, PaneContent Pane, IO<Unit> Dismissed, Option<(Key Pane, Key Node)> Returns)> Questions { get; init; }
        internal Option<(string Query, Seq<Row<TState>> Rows)> Search { get; init; }
        internal Option<UnitPoint> DockEdge { get; init; }
        internal Option<Key> SceneHover { get; init; }
        internal SessionView View => new(Mount.Stage, State.Layout.Panel, State.Layout.Tool, State.Hidden) {
            Spot = State.Spot,
            Hover = from key in State.Hovered
                    from path in Mount.Pointers.Hover.Head
                    from frame in Mount.Laid.Map.Staged(path)
                    select (key, frame),
        };
        internal HashMap<KeyName, (KeyModifiers Modifiers, IO<Unit> Released)> Holding { get; init; }
        internal Option<PendingChord<Binding>> Pending { get; init; }
        internal LivePictures.State Pictures { get; init; } = new();
        internal FrameSchedule Schedule { get; init; } = new FrameSchedule.Event();
        private uint Told { get; init; }

        internal Held Notified(Toast toast, Messages messages)
            => this with {
                Toasts = Toasts.Add((new Key.Ordinal(Told), toast, toast.In(messages, Mount.Theme.Host.Format.Culture).Lifetime(Mount.Waits))),
                Told = Told + 1,
            };
    }

    private sealed record Binding(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> Struck) {
        internal Option<IO<Unit>> Released { get; init; }
    }

    private readonly LivePictures _pictures;
    private readonly SessionPanes<TState> _panes;
    private readonly IPaneHost _host;
    private readonly IO<bool> _refresh;
    private readonly StateSource<SessionLayout> _layout;
    private readonly Interface<TState> _declared;
    private readonly Func<CultureInfo, Interface<TState>> _localized;
    private readonly Messages _messages;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly NodaTime.Duration _origin;
    private readonly Option<(SynchronizationContext Context, JoinableTaskContext Threading)> _context;
    private readonly ITimer _timer;
    private readonly Conduit<SessionState, SessionState> _changes = Conduit.make(Buffer<SessionState>.Newest(1));
    private readonly Atom<Seq<IO<Unit>>> _subscriptions = Atom(Seq<IO<Unit>>());
    private readonly TurnGate<Func<Held, Fin<(Held Next, Dispatch Dispatch)>>> _turns = new();
    private readonly Lock _stateGate = new();
    private Option<NodaTime.Duration> _deadline;
    private Option<bool> _hostRunning;
    private Held _applied;

    private InterfaceSession(IPaneHost host, IO<Snapshot<TState>> snapshot, StateSource<SessionLayout> layout, Interface<TState> declared,
        TimeProvider clock, Option<(SynchronizationContext Context, JoinableTaskContext Threading)> context, Held held) {
        (_host, _layout, _declared, _clock, _context, _applied, _epoch) = (host, layout, declared, clock, context, held, clock.GetTimestamp());
        _origin = clock.GetElapsedTime(0L, _epoch).ToDuration();
        _refresh = snapshot.Bind(next => Stepped(current => {
            Snapshot<TState> shown = next with { Hovered = current.State.Hovered };
            return shown == current.Snapshot ? Unchanged(current) : Reshown(current with { Snapshot = shown }, current.State);
        }));
        _pictures = new LivePictures(declared.LivePictures);
        _messages = declared.Messages | Messages.Of(typeof(Mount).Assembly);
        _localized = memo<CultureInfo, Interface<TState>>(declared.In);
        _panes = new SessionPanes<TState>(
            _messages,
            Relaid,
            Show,
            key => Stepped(next => Reshown(next with { Toasts = next.Toasts.Filter(toast => toast.Key != key) }, next.State)).Map(static _ => unit),
            edit => Stepped(next => next.Search.Match(
                Some: open => edit.Phase == EditPhase.Cancel ? Unsearched(next)
                    : edit.Change(open.Query).Bind(query => Reshown(next with { Search = Some(open with { Query = query }) }, next.State)),
                None: () => Unchanged(next))).Map(static _ => unit),
            Stepped(next => Reshown(next with { Search = None }, next.State)).Map(static _ => unit));
        _timer = clock.CreateTimer(_ => Elapsed(), state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    public IO<SessionState> Shown => IO.lift(() => Volatile.Read(ref _applied).State);

    public IO<(SessionView View, SolvedTheme Theme, Option<Key> Hovered)> Observed
        => IO.lift(() => Volatile.Read(ref _applied)).Map(static held => (held.View, held.Mount.Theme, held.State.Hovered));

    public Source<SessionState> Changed => _changes.Source;

    public IO<Mount> Mounted => IO.lift(() => Volatile.Read(ref _applied).Mount);

    private NodaTime.Duration Now => _clock.GetElapsedTime(_epoch).ToDuration();

    // --- [LIFETIME]

    internal static IO<InterfaceSession<TState>> Opened(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        => (from context in IO.lift(static () => Optional(SynchronizationContext.Current).Map(static held => (Context: held, Thread: Thread.CurrentThread)))
            from stage in host.Stage
            from appearance in host.Appearance
            from snapshot in store.Now
            from theme in IO.lift(() => declared.Theme(Theme.Of(appearance)).Solved(appearance))
            from kept in layout.Read
            select new InterfaceSession<TState>(host, store.Now, layout, declared, clock,
                context.Map(static held => (held.Context, new JoinableTaskContext(held.Thread, held.Context))), new Held(
                    Mount.Over(stage, theme, appearance.Shaping),
                    new SessionState(kept.Head.IfNone(() => declared.InitialLayout)),
                    snapshot,
                    0L)))
            .Transferring(
                session => from shown in session.Stepped(held => session.Reshown(held, held.State))
                           from listened in session.Subscribe(host.Listen(session.Answered), _ => host.Listen(static _ => IO.pure(value: false)))
                           from snapshots in session.Subscribe(store.Changed.ReduceIO(unit, (_, _) =>
                               session.Posted(session._refresh).Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel)
                           from layouts in session.Subscribe(layout.Changed.ReduceIO(unit, (_, _) =>
                               session.Posted(layout.Read.Bind(read => session.Stepped(held =>
                                   session.Reshown(held, held.State with { Layout = read.Head.IfNone(held.State.Layout) }))))
                                   .Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel)
                           select session,
                static session => IO.lift(session.Dispose));

    private IO<Unit> Subscribe<T>(IO<T> acquire, Func<T, IO<Unit>> release)
        => acquire.Transferring(held => {
            IO<Unit> cleanup = release(held);
            return _subscriptions.SwapIO(current => current.Add(cleanup)).Map(unit);
        }, held => release(held));

    public void Dispose() {
        Option<Seq<Action>> closed = _turns.Close();
        if (closed.IsNone) return;
        Held held;
        lock (_stateGate) {
            _deadline = None;
            held = _applied;
            _timer.Dispose();
        }

        closed.Iter(static dropped => dropped.Iter(static release => release()));
        Seq<IO<Unit>> releasing = held.Questions.Map(static question => question.Dismissed)
            + held.Mount.Released
            + toSeq(held.Holding.Values).Map(static holding => holding.Released);
        Seq<PaneChange> closes = held.Mount.Panes.Map(static PaneChange (pane) => new PaneChange.Closed(pane.Pane));
        (_subscriptions.Value.Rev() + releasing
            + (closes.IsEmpty ? Seq<IO<Unit>>() : Seq(_host.Apply(closes)))
            + Seq(_host.Run(frames: false)))
            .Iter(static effect => ignore(effect.RunSafe()));
        _context.Iter(static seat => seat.Threading.Dispose());
        DisposeUnsharedOutlines(held.Mount.Laid.Trees, []);
        _pictures.Close(held.Pictures);
        ignore(_changes.Complete().RunSafe());
    }

    // --- [STEPS]

    public IO<Unit> Show(Func<SessionState, SessionState> change) => Stepped(held => Reshown(held, change(held.State))).Map(static _ => unit);

    public IO<Unit> PointScene(Option<Key> key)
        => Stepped(held => Unchanged(held with { SceneHover = key })).Map(static _ => unit);

    public IO<Option<TAnswer>> Ask<TAnswer>(Question<TAnswer> question) where TAnswer : notnull
        => (from mount in Mounted
            from store in use(Store.Open(StateSource.Held(question.Initial), mount.Theme.Host.Format)).Uninterrupted
            from first in store.Now
            let answered = new TaskCompletionSource<Option<TAnswer>>(TaskCreationOptions.RunContinuationsAsynchronously)
            from dialog in use(Stepped(held => Reshown(held with {
                Questions = held.Questions.Add(_panes.Questioned(question, first, answered, held.State.Layout, held.Mount)),
            }, held.State, question.Focus.Map(static focus => (Pane: Key.Slot.Question, Node: focus)))).Map(_ => answered), asked => Posted(Stepped(held => Reshown(held with {
                Questions = held.Questions.Filter(open => !ReferenceEquals(open.Asked, asked)),
            }, held.State, held.Questions.Last.Filter(open => ReferenceEquals(open.Asked, asked)).Bind(static open => open.Returns))))).Uninterrupted
            from following in use(store.Changed.ReduceIO(unit, (_, next) => Posted(Stepped(held => Reshown(held with {
                Questions = held.Questions.Map(open => ReferenceEquals(open.Asked, dialog)
                    ? open with { Pane = _panes.Questioned(question, next, dialog, held.State.Layout, held.Mount).Pane } : open),
            }, held.State))).Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel).Uninterrupted
            from answer in IO.liftAsync(env => dialog.Task.WaitAsync(env.Token))
            select answer).Bracket();

    public IO<Unit> Tell(Toast toast) => Stepped(held => Reshown(held.Notified(toast, _messages), held.State)).Map(static _ => unit);

    public IO<SKImage> Picture(Option<Key> region, float scale, Option<SKImage> behind = default)
        => from appearance in _host.Appearance
           from held in IO.lift(() => Volatile.Read(ref _applied))
           let mount = held.Mount
           from theme in IO.lift(() => (_declared.Theme(Theme.Of(appearance)) with { Motion = MotionLevel.None }).Solved(appearance))
           let still = mount.Measured(mount.Stage, theme, Now).Next
           let window = still.Stage.Detached(region)
           let area = region.Bind(key => still.Stage.Regions.Find(item => item.Key == key)).Map(static item => item.Frame).IfNone(still.Stage.Bounds)
           let panes = still.Panes.Filter(pane => still.Stage.Detached(pane.Region) == window && pane.Clip.IntersectsWith(area))
           from picture in (Composition.Mounted(area.Size, panes, area.Location) with { Behind = behind })
               .Image(new SKImageInfo(0, 0), scale)
               .Ensuring(IO.lift(() => DisposeUnsharedOutlines(still.Laid.Trees, mount.Laid.Trees)))
           select picture;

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
                || _declared.Tools.Find(tool => tool.Key == state.Layout.Tool && (tool.Key != held.State.Layout.Tool || appeared.Exists(Key.Slot.Tools.Equals)))
                    .Bind(static tool => tool.Focus).Map(static node => (Pane: Key.Slot.Tools, Node: node));
    }

    private Fin<(Held Next, Dispatch Dispatch)> Searched(Held held, Seq<Row<TState>> rows)
        => Reshown(held with { Search = Some(("", rows)) }, held.State);

    private Fin<(Held Next, Dispatch Dispatch)> Unsearched(Held held)
        => Reshown(held with { Search = None }, held.State)
            .Map(shown => (shown.Next, shown.Dispatch with { Effects = shown.Dispatch.Effects.Add(CommandState.CancelPreview(held.Snapshot)) }));

    // --- [SIGNALS]

    private IO<bool> Answered(HostSignal signal)
        => signal switch {
            HostSignal.Received received => Responded(held => Untaken(held, received.Event, held.Mount.Receive(received.Pane, received.Event, Now))),
            HostSignal.Staged staged => Stepped(held =>
                from settled in Settled(held, held.Mount.Measured(staged.Stage, held.Mount.Theme, Now))
                let released = staged.Stage.Activity == Activity.Active ? (settled.Next, Dispatch: Dispatch.Empty)
                    : Unheld(settled.Next with { Pending = None }, static _ => true)
                select (released.Next, settled.Dispatch.Combine(released.Dispatch))).Map(static _ => false),
            HostSignal.Appeared appeared => Stepped(held =>
                _declared.Theme(Theme.Of(appeared.Appearance)).Solved(appeared.Appearance)
                    .Bind(theme => Settled(held, held.Mount.Measured(held.Mount.Stage, theme, Now)))).Map(static _ => false),
            HostSignal.Pointed pointed => Show(state => state with { Spot = pointed.Spot }).Map(static _ => false),
            HostSignal.Ticked ticked => Stepped(held => ticked.Target - _origin is var at && at < held.Mount.Laid.LastTick ? Unchanged(held)
                : Settled(held with { Pictures = held.Pictures.Presented(held.Snapshot.Held.IsSome, at, _declared.LivePictures.InteractiveFrameInterval) }, held.Mount.Advance(at)))
                .Map(static _ => false),
            HostSignal.Closed closed => Responded(held => (closed.Pane == Key.Slot.Tools, closed.Pane == Key.Slot.Question, closed.Pane == Key.Slot.Search) switch {
                (true, _, _) when _declared.Collapses => Ran(held, Relaid(static layout => layout with { Panel = PanelState.Closed })),
                (true, _, _) => Ran(held, Relaid(identity)),
                (false, true, _) => held.Questions.Last.Map(question => Ran(held, question.Dismissed)).IfNone(() => Unchanged(held)),
                (false, false, true) => Unsearched(held),
                (false, false, false) => Unchanged(held),
            }).Map(static _ => false),
            HostSignal.Animating animating => Stepped(held => Settled(held, held.Mount.Animating(animating.Pane, animating.Nodes, Now))).Map(static _ => false),
        };

    // --- [KEYS]

    private Fin<(Held Next, Dispatch Dispatch)> Untaken(Held held, InputEvent input, (Mount Next, Dispatch Dispatch) stepped)
        => from settled in Settled(held, stepped)
           let modifiers = held.Mount.Theme.Host.Modifiers.Normalize(input.Modifiers)
           let released = Unheld(settled.Next, prior => input is InputEvent.Unfocused || prior != modifiers)
           from answered in (input, stepped.Dispatch.Taken) switch {
               (InputEvent.Pressed pressed, false) => Chorded(released.Next, pressed, modifiers).IfNone(() => Unchanged(released.Next with { Pending = None })),
               (InputEvent.Released lifted, false) => released.Next.Holding.Find(lifted.CanonicalKey)
                   .Map(holding => Ran(released.Next with { Holding = released.Next.Holding.Remove(lifted.CanonicalKey) }, holding.Released))
                   .IfNone(() => Unchanged(released.Next)),
               (InputEvent.Pressed, true) => Unchanged(released.Next with { Pending = None }),
               (InputEvent.Released, true)
                   or (InputEvent.Pointer or InputEvent.Hover or InputEvent.Scroll or InputEvent.Magnify or InputEvent.Rotate or InputEvent.TextInput
                       or InputEvent.Unfocused or InputEvent.FocusRequested or InputEvent.SelectText or InputEvent.ScrollPosition or InputEvent.Assign
                       or InputEvent.Drop or InputEvent.Perform or InputEvent.Pasted or InputEvent.Picked, _) => Unchanged(released.Next),
           }
           select (answered.Next, settled.Dispatch.Combine(released.Dispatch).Combine(answered.Dispatch));

    private Option<Fin<(Held Next, Dispatch Dispatch)>> Chorded(Held held, InputEvent.Pressed pressed, KeyModifiers modifiers) {
        KeyName key = pressed.CanonicalKey;
        return (key is ConsoleKey.Escape ? Cancelled(held with { Pending = None }) : Matched())
            .Map(static struck => struck.Map(static done => (done.Next, done.Dispatch with { Taken = true })));

        bool Struck(Shortcut keys) => keys.Struck(key, modifiers, held.Mount.Theme.Host.Modifiers);

        Option<Fin<(Held Next, Dispatch Dispatch)>> Matched() {
            (Option<(Binding Target, Shortcut Keys)> fired, Option<PendingChord<Binding>> pending) = PendingChord<Binding>.Struck(
                held.Pending, Bindings(held, keys => (held.Mount.Keys.Entering.IsNone || !keys.Rests) && Struck(keys)), Struck, Now, held.Mount.Waits.Chord);
            return fired.Map(row => row.Keys switch {
                Shortcut.Held when pressed.Repeated || held.Holding.ContainsKey(key) => Unchanged(held),
                Shortcut.Held or Shortcut.Pressed => row.Target.Struck(held with {
                    Pending = None,
                    Holding = row.Target.Released.Fold(held.Holding, (holding, released) => holding.AddOrUpdate(key, (modifiers, released))),
                }),
            }) || pending.Map(next => Unchanged(held with { Pending = Some(next) }));
        }
    }

    private Option<Fin<(Held Next, Dispatch Dispatch)>> Cancelled(Held held)
        => (held.Search.IsSome, held.Questions.Last) switch {
            (true, _) => Some(Unsearched(held)),
            (false, { IsSome: true } question) => question.Map(open => Ran(held, open.Dismissed)),
            (false, _) => held.Snapshot.Targets.Head.Bind(head => _declared.Cancel(head, held.View,
                    held.State.Hidden ? Some(Show(static state => state with { Hidden = false })) : None))
                .Map(effect => Ran(held, effect))
                || SessionPanes<TState>.Visible(_declared, held.State, held.View, held.Snapshot).Rev().Find(pane => pane.Open.IsSome && SessionPanes<TState>.Opened(held.Snapshot, pane))
                    .Bind(static pane => pane.Open).Map(open => Ran(held,
                        open.Member.In(held.Snapshot).Write(EditPhase.Commit, value: false) >> _refresh.Map(static _ => unit))),
        };

    private Seq<(Binding Target, Shortcut Keys)> Bindings(Held held, Func<Shortcut, bool> struck) {
        Snapshot<TState> snapshot = held.Snapshot;
        Interface<TState> localized = _localized(held.Mount.Theme.Host.Format.Culture);
        Seq<(Binding Target, Shortcut Keys, bool Kept)> declared =
            Visible(localized.Commands).Choose(row => Bound(row.Key, row.Keys, keys => Acted(snapshot, row, keys)))
            + localized.Shown(snapshot).Choose(tool => Bound(tool.Key, tool.Keys, _ => new Binding(next => Ran(next, Relaid(layout => layout with {
                Tool = tool.Key,
                Panel = layout.Panel == PanelState.Undocked ? layout.Panel : PanelState.Docked,
            })))))
            + SessionPanes<TState>.Visible(localized, held.State, held.View, snapshot).Choose(pane => Bound(pane.Key, pane.Keys || pane.Open.Bind(static open => open.Keys), keys => pane.Open.Match(
                Some: open => Acted(snapshot, open, keys),
                None: () => pane.Focus.Map(node => new Binding(next => Reshown(next, next.State, (Pane: pane.Key, Node: node)))))));
        return _declared.Hide.Filter(struck).Map(keys => (Target: new Binding(next => Reshown(next, next.State with { Hidden = !next.State.Hidden })), Keys: keys)).ToSeq()
            + _declared.Search.Filter(struck).Map(keys => (Target: new Binding(next => Searched(next, localized.Rows(next.View))), Keys: keys)).ToSeq()
            + toSeq(declared.OrderByDescending(static row => row.Kept)).Map(static row => (row.Target, row.Keys));

        Seq<Row<TState>> Visible(Seq<Row<TState>> rows)
            => Strip<TState>.Shown(rows, snapshot).Bind(row => row.Cons(Visible(row.Children)));

        Option<(Binding Target, Shortcut Keys, bool Kept)> Bound(Option<Key> key, Option<Shortcut> authored, Func<Shortcut, Option<Binding>> bind)
            => from row in key.Bind(held.State.Layout.Keys.Find).Map(static keys => (Keys: keys, Kept: true)) || authored.Map(static keys => (Keys: keys, Kept: false))
               where struck(row.Keys)
               from target in bind(row.Keys)
               select (target, row.Keys, row.Kept);
    }

    private Option<Binding> Acted(Snapshot<TState> snapshot, Row<TState> row, Shortcut keys)
        => !CommandState.Targets(snapshot).ForAll(row.Shown) ? None : row switch {
            Command<TState> command => CommandState.Resolve(command, snapshot) switch {
                CommandState<TState>.Offered { Choices: var choices } => Some(new Binding(next => Searched(next, choices))),
                CommandState<TState>.Executable { Run: var run } => Some(new Binding(next => Ran(next, run))),
                CommandState<TState>.Refused => None,
            },
            Field<TState, bool> flag => flag.Member.In(snapshot) switch {
                { Settable: false } => None,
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

    private static (Held Next, Dispatch Dispatch) Unheld(Held held, Func<KeyModifiers, bool> ends) {
        HashMap<KeyName, (KeyModifiers Modifiers, IO<Unit> Released)> released = held.Holding.Filter(holding => ends(holding.Modifiers));
        return (held with { Holding = held.Holding.RemoveRange(released.Keys) }, Dispatch.Empty with { Effects = toSeq(released.Values).Map(static holding => holding.Released) });
    }

    private static Fin<(Held Next, Dispatch Dispatch)> Ran(Held held, IO<Unit> effect) => (held, Dispatch.Empty with { Effects = [effect], Taken = true });

    private static Fin<(Held Next, Dispatch Dispatch)> Unchanged(Held held) => (held, Dispatch.Empty);

    // --- [RUN]

    private static Option<Key> Hovered(Held held) {
        Mount mount = held.Mount;
        return mount.Pointers.Hover.Head.Match(Some: path => {
            Seq<Key> segments = new Key.Path(path).Segments;
            return mount.Laid.Map.Owners(path).Choose(owner => owner.Part is Part.Choose choose
                ? choose.Tiles(owner.Layout).Find(tile => path.StartsWith(tile.Layout.Path)).Map(static tile => tile.Key)
                : None).Head
                || mount.Laid.Map.Node(path).Bind(static layout => layout.View.Case<View.Mark>()).Bind(static mark => mark.Key)
                || s_properties.Find(property => segments.Window(property.Segments.Count).Any(run => run.SequenceEqual(property.Segments))).Map(static property => property.Key)
                || path.Rev().Find(static key => key is Key.Named or Key.Path);
        }, None: () => mount.Pointers.Capture.IsSome || held.State.Hidden || mount.Stage.Activity != Activity.Active ? None : held.SceneHover);
    }

    private static Fin<(Held Next, Dispatch Dispatch)> Settled(Held held, (Mount Next, Dispatch Dispatch) stepped)
        => (held with {
            Mount = stepped.Next,
            DockEdge = stepped.Next.Stage.Panel.Map(static panel => panel.Edge) || held.DockEdge,
        }, stepped.Dispatch);

    private IO<bool> Responded(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step)
        => Stepped(held => step(held).Map(next => {
            Seq<IO<Unit>> actions = next.Dispatch.Effects;
            object owner = held.Questions.Last.Map(static question => question.Asked).IfNone(this);
            return actions.IsEmpty ? next : (next.Next, next.Dispatch with {
                Effects = [_host.Dispatch(owner, actions.IterM(identity))],
            });
        }));

    private IO<bool> Stepped(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step, Option<Action> onDrop = default, Option<Action> onEnqueued = default)
        => IO.liftVAsync(async env => {
            Option<(Fin<bool> Taken, Seq<IO<Unit>> Effects)> turn = await _turns.RunAsync(step, onDrop, onEnqueued, ApplyAsync, env.Token).ConfigureAwait(false);
            (Fin<bool> taken, Seq<IO<Unit>> effects) = turn.IfNone((false, []));
            if (!_turns.IsDisposed && !effects.IsEmpty) {
                Fin<Unit> completed = await effects.IterM(identity).RunSafeAsync(env).ConfigureAwait(false);
                return taken.Bind(answer => completed.Map(_ => answer)).ThrowIfFail();
            }

            return taken.ThrowIfFail();

            async ValueTask<(Fin<bool> Taken, Seq<IO<Unit>> Effects)> ApplyAsync() {
                Fin<(bool Taken, Seq<IO<Unit>> Effects)> primary = await IO.liftVAsync(inner => ExecuteTurnAsync(step, onDrop, inner))
                    .RunSafeAsync(env).ConfigureAwait(false);
                Seq<IO<Unit>> pending = primary.Map(static done => done.Effects).IfFail(Seq<IO<Unit>>());
                while (_turns.DequeueReentrant() is { IsSome: true } queued) {
                    (Func<Held, Fin<(Held Next, Dispatch Dispatch)>> next, Option<Action> drop) = queued.ValueUnsafe();
                    Fin<(bool Taken, Seq<IO<Unit>> Effects)> reentered = await IO.liftVAsync(inner => ExecuteTurnAsync(next, drop, inner)).RunSafeAsync(env).ConfigureAwait(false);
                    pending += reentered.Map(static done => done.Effects).IfFail(Seq<IO<Unit>>());
                }

                return (primary.Map(static done => done.Taken), pending);
            }
        });

    private async ValueTask<(bool Taken, Seq<IO<Unit>> Effects)> ExecuteTurnAsync(
        Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step, Option<Action> onDrop, EnvIO env) {
        Held prior;
        lock (_stateGate) {
            if (_turns.IsDisposed) {
                onDrop.Iter(static release => release());
                return (false, []);
            }

            prior = _applied;
        }

        Fin<(Held Next, Dispatch Dispatch, LivePictures.Plan Pictures)> planned = _turns.RunReentrant(() => step(prior)
            .Bind(next => _turns.IsDisposed ? Unchanged(prior) : Refreshed(prior, next))
            .Bind(shown => Planned(prior, shown.Next, shown.Dispatch)));
        (Held nextHeld, Dispatch dispatch, LivePictures.Plan picturePlan) = planned.ThrowIfFail();
        Held committed = nextHeld with { Revision = prior.Revision + 1L };
        Fin<Unit> applied = dispatch.Changes.IsEmpty ? unit
            : await OnHost(IO.lift(() => _host.Apply(dispatch.Changes)).Flatten()).RunSafeAsync(env).ConfigureAwait(false);
        if (applied is Fin<Unit>.Fail(var failure)) {
            Option<PaneApplyRestored> receipt = failure is { Count: 1, Head: PaneApplyRestored restored } ? Some(restored) : None;
            bool hostRestored = receipt.Exists(marker => ReferenceEquals(marker.Host, _host));
            Error cause = receipt.Map(static marker => marker.Cause).IfNone(failure);
            Fin<Unit> recovery = await RecoverFailedApplyAsync(
                prior, committed, dispatch, picturePlan, restorePrior: !_turns.IsDisposed, hostRestored, env).ConfigureAwait(false);
            throw recovery.Match(Succ: _ => cause, Fail: cleanup => cause + cleanup).ToErrorException();
        }

        bool disposedDuringApply;
        bool updateRun;
        bool nextFrames = committed.Schedule is FrameSchedule.Frame;
        lock (_stateGate) {
            disposedDuringApply = _turns.IsDisposed;
            if (!disposedDuringApply) {
                Volatile.Write(ref _applied, committed);
                updateRun = _hostRunning != Some(nextFrames);
            } else {
                updateRun = false;
            }
        }

        if (disposedDuringApply) {
            Fin<Unit> recovery = await RecoverFailedApplyAsync(
                prior, committed, dispatch, picturePlan, restorePrior: false, hostRestored: false, env).ConfigureAwait(false);
            _ = recovery.ThrowIfFail();
            return (false, []);
        }

        DisposeUnsharedOutlines(prior.Mount.Laid.Trees, committed.Mount.Laid.Trees);
        Seq<IO<Unit>> pictureEffects = _pictures.Enact(picturePlan, (well, job) =>
            IO.liftVAsync(() => well.Picture.Render(well.Pixels).RunAsync(job.Scope)).Try().Run().As()
                .Ensuring(IO.lift(() => _pictures.MarkSettled(job.Token)))
                .Bind(result => {
                    ImageSource? unclaimed = result.IsSucc ? result.ThrowIfFail() : null;
                    int queued = 0;
                    Action release = () => Interlocked.Exchange(ref unclaimed, value: null)?.Dispose();
                    return Posted(Stepped(held => {
                        _ = Interlocked.Exchange(ref unclaimed, value: null);
                        return Unchanged(held with { Pictures = _pictures.Completed(held.Pictures, well, job, result, _turns.IsDisposed) });
                    }, Some(release), Some(() => Volatile.Write(ref queued, 1))))
                        .Ensuring(IO.lift(() => {
                            if (Volatile.Read(ref queued) is 0) release();
                        }));
                })
                .Ensuring(IO.lift(job.Scope.Dispose)).Fork().Map(static _ => unit));
        if (!pictureEffects.IsEmpty)
            _ = await pictureEffects.IterM(identity).RunAsync(env).ConfigureAwait(false);
        _ = Armed();
        if (!dispatch.Lifted.IsEmpty) {
            Seq<PaneChange> lifted = await dispatch.Lifted.MapM(static lift => lift).RunAsync(env).ConfigureAwait(false);
            if (!lifted.IsEmpty)
                _ = await OnHost(_host.Apply(lifted)).RunAsync(env).ConfigureAwait(false);
        }

        if (updateRun) {
            _ = await OnHost(_host.Run(nextFrames)).RunAsync(env).ConfigureAwait(false);
            lock (_stateGate) _hostRunning = Some(nextFrames);
        }

        if (prior.State != committed.State)
            _ = await _changes.Post(committed.State).RunAsync(env).ConfigureAwait(false);
        return (dispatch.Taken, dispatch.Effects);
    }

    private IO<Unit> OnHost(IO<Unit> action) {
        return IO.liftVAsync(env => _context.Filter(static seat => !seat.Threading.IsOnMainThread).Match(
            Some: seat => OnContextAsync(seat.Threading.Factory, () => AppliedAsync(env), env.Token),
            None: () => AppliedAsync(env)));

        ValueTask<Unit> AppliedAsync(EnvIO env) => _turns.RunReentrant(() => action.RunAsync(env));
    }

    private async ValueTask<Fin<Unit>> RecoverFailedApplyAsync(
        Held prior, Held failed, Dispatch dispatch, LivePictures.Plan picturePlan, bool restorePrior, bool hostRestored, EnvIO env) {
        Seq<PaneChange> recovery = hostRestored && restorePrior ? [] : Recovery();
        using EnvIO cleanup = EnvIO.New(env.Resources, CancellationToken.None, env.Source, env.SyncContext);
        return await recovery.FoldM(Option<Error>.None, (errors, change) =>
                OnHost(IO.lift(() => _host.Apply([change])).Flatten()).Map(_ => errors)
                    .Catch(error => IO.pure(Redundant(change, error) ? errors : Some(errors.Fold(error, static (next, earlier) => earlier + next)))))
            .Bind(static errors => errors.Match(Some: IO.fail<Unit>, None: static () => unitIO))
            .Ensuring(IO.lift(() => picturePlan.Abandon(prior.Pictures)))
            .Ensuring(IO.lift(() => DisposeUnsharedOutlines(failed.Mount.Laid.Trees, prior.Mount.Laid.Trees)))
            .RunSafeAsync(cleanup).ConfigureAwait(false);

        Seq<PaneChange> Recovery() {
            HashSet<Key> opened = toHashSet(dispatch.Changes.Choose(static change => change is PaneChange.Opened entry ? Some(entry.Pane) : None));
            HashSet<Key> retiring = restorePrior ? opened : opened.Union(toHashSet(prior.Mount.Panes.Map(static pane => pane.Pane)));
            Seq<PaneChange> closed = toSeq(retiring).Map(static PaneChange (pane) => new PaneChange.Closed(pane));
            return (closed + (restorePrior ? Restored(opened) : [])).Strict();
        }

        static bool Redundant(PaneChange change, Error error)
            => error is { Count: 1, Head: Fault<SkiaReason> fault } && change switch {
                PaneChange.Closed => fault.HasReason(SkiaReason.Missing),
                PaneChange.Opened => fault.HasReason(SkiaReason.Repeated),
                PaneChange.Moved or PaneChange.Backed or PaneChange.Touchable or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken
                    or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused or PaneChange.Lifted or PaneChange.Copied
                    or PaneChange.Pasting or PaneChange.Browsing => false,
            };

        Seq<PaneChange> Restored(HashSet<Key> opened) {
            HashSet<Key> reopened = opened.Union(toHashSet(dispatch.Changes.Choose(static change => change is PaneChange.Closed entry ? Some(entry.Pane) : None)));
            Mount held = prior.Mount;
            (Seq<PaneChange> spoken, Seq<PaneChange> shown) = Dispatch.Empty.Emitted(Mount.Over(held.Stage, held.Theme, held.Laid.Shaping), held, prior.Schedule).Changes
                .Filter(change => change switch {
                    PaneChange.Opened entry => reopened.Contains(entry.Pane),
                    PaneChange.Moved or PaneChange.Backed or PaneChange.Touchable or PaneChange.Painted or PaneChange.Placed or PaneChange.Spoken => true,
                    PaneChange.Closed or PaneChange.Pointing or PaneChange.Entering or PaneChange.Focused
                        or PaneChange.Lifted or PaneChange.Copied or PaneChange.Pasting or PaneChange.Browsing => false,
                }).Partition(static change => change is PaneChange.Spoken);
            return shown + Seq<PaneChange>(new PaneChange.Entering(held.Keys.Entering))
                + toSeq(spoken.OfType<PaneChange.Spoken>().Select(static PaneChange (change) => change with { Notices = [] }))
                + Seq<PaneChange>(new PaneChange.Pointing(held.Pointers.Cursor), new PaneChange.Focused(held.Keys.Pane));
        }
    }

    private Fin<(Held Next, Dispatch Dispatch)> Refreshed(Held prior, (Held Next, Dispatch Dispatch) stepped) {
        Option<Key> hover = Hovered(stepped.Next);
        Held next = stepped.Next.State.Hovered == hover ? stepped.Next : stepped.Next with { State = stepped.Next.State with { Hovered = hover } };
        bool changed = next.Mount.Unfit != prior.Mount.Unfit;
        CultureInfo culture = next.Mount.Theme.Host.Format.Culture;
        Held notified = changed ? _localized(culture).Panes.Choose(pane =>
            from reason in next.Mount.Unfit.Find(pane.Key)
            where pane.Open.IsNone && prior.Mount.Unfit.Find(pane.Key).ForAll(previous => previous != reason)
            select new Toast(Fault.Of(reason, pane.Name).Message)).Fold(next, (held, toast) => held.Notified(toast, _messages)) : next;
        return (changed || next.Mount.Stage != prior.Mount.Stage || next.State.Hovered != prior.State.Hovered
            || !culture.Equals(prior.Mount.Theme.Host.Format.Culture) ? Reshown(notified, next.State) : Unchanged(next))
            .Map(shown => (shown.Next, stepped.Dispatch.Combine(shown.Dispatch)))
            .MapFail(error => {
                DisposeUnsharedOutlines(next.Mount.Laid.Trees, prior.Mount.Laid.Trees);
                return error;
            });
    }

    private Fin<(Held Next, Dispatch Dispatch, LivePictures.Plan Pictures)> Planned(Held prior, Held held, Dispatch output) {
        Mount mount = held.Mount;
        LivePictures.State resolved = _pictures.Reconciled(held.Pictures, mount, prior.State.Layout.Tool != held.State.Layout.Tool);
        HashMap<Seq<Key>, Fin<ImageSource>> images = resolved.Displayed;
        Fin<(Mount Next, Dispatch Dispatch)> prepared = images == mount.Laid.Pictures ? (mount, Dispatch.Empty)
            : (mount with { Laid = mount.Laid with { Pictures = images } }).Show(mount.Laid.Contents, Now);
        return prepared.Map(shown => {
            Dispatch dispatch = output.Combine(shown.Dispatch);
            LivePictures.Plan plan = _pictures.Planned(prior.Pictures, held.Pictures, resolved, shown.Next,
                held.Snapshot.Held.IsSome, held.Snapshot.Held == prior.Snapshot.Held, held.Snapshot.Held,
                () => _context.Match(Some: static seat => EnvIO.New(token: CancellationToken.None, syncContext: seat.Context),
                    None: static () => EnvIO.New(token: CancellationToken.None)));
            return (held with {
                Mount = shown.Next,
                Pictures = plan.Next,
                Schedule = plan.Waits ? new FrameSchedule.Frame() : ReferenceEquals(shown.Next, prior.Mount) ? prior.Schedule : dispatch.Schedule,
            }, dispatch, plan);
        })
            .MapFail(error => {
                DisposeUnsharedOutlines(mount.Laid.Trees, prior.Mount.Laid.Trees);
                toSeq((held.Pictures.Leases + resolved.Leases).Except(prior.Pictures.Leases)).Iter(static lease => lease.Dispose());
                return error;
            });
    }

    private static void DisposeUnsharedOutlines(HashMap<Key, PaneTree> source, HashMap<Key, PaneTree> keeping) {
        if (source.IsEmpty) return;
        HashSet<ResourceCache<OutlineKey, Outline>> retained = toHashSet(keeping.Values.ToSeq().Map(static tree => tree.Outlines));
        source.Values.ToSeq().Map(static tree => tree.Outlines).Filter(cache => !retained.Contains(cache)).Distinct().Iter(static cache => cache.Dispose());
    }

    private IO<Unit> Posted(IO<bool> step)
        => IO.liftVAsync(env => _context.Filter(static seat => !seat.Threading.IsOnMainThread).Match(
            Some: seat => OnContextAsync(seat.Threading.Factory, async () => {
                using EnvIO environment = EnvIO.New(env.Resources, env.Token, env.Source, seat.Context);
                return await step.RunSafeAsync(environment).ConfigureAwait(false);
            }, env.Token),
            None: () => step.RunSafeAsync(env))).Map(unit);

    private static async ValueTask<TResult> OnContextAsync<TResult>(JoinableTaskFactory threading, Func<ValueTask<TResult>> run, CancellationToken token) {
        await threading.SwitchToMainThreadAsync(token);
        return await run().ConfigureAwait(false);
    }

    private Unit Armed() {
        lock (_stateGate) {
            if (_turns.IsDisposed) return unit;
            Option<NodaTime.Duration> next = _applied.Schedule is FrameSchedule.At at ? Some(at.Due) : None;
            if (next != _deadline) {
                TimeSpan due = next.Map(at => TimeSpan.FromMilliseconds(double.Ceiling(double.Max(0d, (at - Now).TotalMilliseconds))))
                    .IfNone(Timeout.InfiniteTimeSpan);
                if (_timer.Change(due, Timeout.InfiniteTimeSpan)) _deadline = next;
            }
        }

        return unit;
    }

    private void Elapsed() {
        lock (_stateGate) {
            if (_turns.IsDisposed) return;
            _deadline = None;
        }

        ignore(Posted(Stepped(held => Settled(held, held.Mount.Advance(Now)))).RunSafe());
    }
}
