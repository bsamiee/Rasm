using System.Globalization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Traversals;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Controls;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Rendering;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SkipIComparable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class PanelState {
    public static readonly PanelState Docked = new(nameof(Docked));
    public static readonly PanelState Undocked = new(nameof(Undocked));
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

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class InterfaceSession<TState> : IDisposable where TState : notnull {

    // --- [STATE]

    private static readonly Seq<(Key Key, Seq<Key> Segments)> s_properties = toSeq(Property.Derived<TState>()
        .Map(static property => (property.Key, new Key.Path([property.Key]).Segments))
        .Filter(static property => !property.Segments.IsEmpty).OrderByDescending(static property => property.Segments.Count)).Strict();

    private sealed record Held(Mount Mount, SessionState State, Snapshot<TState> Snapshot) {
        internal Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Toasts { get; init; }
        internal Seq<(object Asked, PaneContent Pane, IO<Unit> Dismissed)> Questions { get; init; }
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
        internal Option<(Shortcut.Pressed Next, Binding Binding, NodaTime.Duration Due)> Pending { get; init; }
        internal HashMap<Seq<Key>, Well> Wells { get; init; }
        internal Seq<Lifetime<ImageSource>> Retiring { get; init; }
        internal FrameSchedule Schedule { get; init; } = new FrameSchedule.Event();
        internal int Starts { get; init; }
        internal bool Slow { get; init; }
        internal Option<NodaTime.Duration> LastFrame { get; init; }
        private uint Told { get; init; }

        internal Held Notified(Toast toast)
            => this with {
                Toasts = Toasts.Add((new Key.Ordinal(Told), toast, toast.Lifetime(Mount.Waits))),
                Told = Told + 1,
            };
    }

    private sealed record Binding(Shortcut Keys, Func<Held, Fin<(Held Next, Dispatch Dispatch)>> Struck) {
        internal Option<IO<Unit>> Released { get; init; }
    }

    private sealed record Well(ItemPicture.Live Picture, SKSizeI Pixels, SKRect Frame, SKRect Clip) {
        internal (object Identity, SKSizeI Pixels) Key => (Picture.Identity, Pixels);
        internal Option<((object Identity, SKSizeI Pixels) Key, EnvIO Scope)> Running { get; init; }
        internal Option<((object Identity, SKSizeI Pixels) Key, Fin<Lifetime<ImageSource>> Result)> Shown { get; init; }
        internal bool Current => Shown.Exists(shown => shown.Key.Equals(Key));
        internal Option<Lifetime<ImageSource>> Image => Shown.Bind(static shown => shown.Result.ToOption());
    }

    private readonly LivePicturePolicy _policy;
    private readonly IScopedCache<(object Identity, SKSizeI Pixels), ImageSource> _pictures;
    private volatile bool _disposed;
    private readonly IPaneHost _host;
    private readonly IO<bool> _refresh;
    private readonly StateSource<SessionLayout> _layout;
    private readonly Interface<TState> _declared;
    private readonly Messages _messages;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly NodaTime.Duration _origin;
    private readonly Option<(SynchronizationContext Context, int Thread)> _context;
    private readonly ITimer _timer;
    private readonly Conduit<SessionState, SessionState> _changes = Conduit.make(Buffer<SessionState>.Newest(1));
    private readonly Atom<Seq<ForkIO<Unit>>> _following = Atom(Seq<ForkIO<Unit>>());
    private readonly Lock _gate = new();
    private Option<NodaTime.Duration> _deadline;
    private Held _held;

    private InterfaceSession(IPaneHost host, IO<Snapshot<TState>> snapshot, StateSource<SessionLayout> layout, Interface<TState> declared,
        TimeProvider clock, Option<(SynchronizationContext Context, int Thread)> context, Held held) {
        (_host, _layout, _declared, _clock, _context, _held, _epoch) = (host, layout, declared, clock, context, held, clock.GetTimestamp());
        _origin = clock.GetElapsedTime(0L, _epoch).ToDuration();
        _refresh = snapshot.Bind(next => Stepped(current => {
            Snapshot<TState> shown = next with { Hovered = current.State.Hovered };
            return shown == current.Snapshot ? Unchanged(current) : Reshown(current with { Snapshot = shown }, current.State);
        }));
        _policy = declared.LivePictures;
        _pictures = new ConcurrentLruBuilder<(object Identity, SKSizeI Pixels), ImageSource>()
            .WithCapacity(_policy.CacheCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();
        _messages = declared.Messages | Messages.Of(typeof(Mount).Assembly);
        _timer = clock.CreateTimer(_ => Elapsed(), state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    public IO<SessionState> Shown => IO.lift(() => Volatile.Read(ref _held).State);

    public IO<(SessionView View, SolvedTheme Theme, Option<Key> Hovered)> Observed
        => IO.lift(() => Volatile.Read(ref _held)).Map(static held => (held.View, held.Mount.Theme, held.State.Hovered));

    public Source<SessionState> Changed => _changes.Source;

    public IO<Mount> Mounted => IO.lift(() => Volatile.Read(ref _held).Mount);

    private NodaTime.Duration Now => _clock.GetElapsedTime(_epoch).ToDuration();

    // --- [LIFETIME]

    internal static IO<InterfaceSession<TState>> Opened(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        => from stage in host.Stage
           from appearance in host.Appearance
           from snapshot in store.Now
           from theme in IO.lift(() => declared.Theme(Theme.Of(appearance)).Solved(appearance))
           from kept in layout.Read
           from context in IO.syncContext
           from thread in IO.lift(static () => Environment.CurrentManagedThreadId)
           let session = new InterfaceSession<TState>(host, store.Now, layout, declared, clock, context.Map(held => (held, thread)), new Held(
               Mount.Over(stage, theme, appearance.Shaping),
               new SessionState(kept.Head.IfNone(() => new SessionLayout(declared.Start.IfNone(Key.Slot.Tools)))),
               snapshot))
           from shown in session.Stepped(held => session.Reshown(held, held.State))
           from listened in host.Listen(session.Answered)
           from snapshots in store.Changed.ReduceIO(unit, (_, _) => session.Posted(session._refresh).Map(static _ => Reduced.Continue(unit))).Fork()
           from layouts in layout.Changed.ReduceIO(unit, (_, _) =>
               session.Posted(layout.Read.Bind(read => session.Stepped(held => session.Reshown(held, held.State with { Layout = read.Head.IfNone(held.State.Layout) }))))
               .Map(static _ => Reduced.Continue(unit))).Fork()
           from _ in session._following.SwapIO(_ => Seq(snapshots, layouts))
           select session;

    public void Dispose() {
        Held held;
        lock (_gate) {
            if (_disposed) return;
            _disposed = true;
            held = _held;
        }

        _timer.Dispose();
        Seq<Well> wells = toSeq(held.Wells.Values);
        wells.Choose(static well => well.Running).Iter(static running => running.Scope.Source.Cancel());
        Seq<IO<Unit>> releasing = held.Questions.Map(static question => question.Dismissed)
            + held.Mount.Released
            + toSeq(held.Holding.Values).Map(static holding => holding.Released);
        (_following.Value.Map(static fork => fork.Cancel) + releasing
            + Seq(_host.Apply(held.Mount.Panes.Map(static PaneChange (pane) => new PaneChange.Closed(pane.Pane))), _host.Run(frames: false)))
            .Iter(static effect => ignore(effect.RunSafe()));
        toSeq(held.Mount.Laid.Trees.Values).Iter(static tree => tree.Outlines.Dispose());
        (held.Retiring + wells.Choose(static well => well.Image)).Iter(static image => image.Dispose());
        ignore(_changes.Complete().RunSafe());
        _pictures.Clear();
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
                Questions = held.Questions.Add(Questioned(question, first, answered, held)),
            }, held.State)).Map(_ => answered), asked => Posted(Stepped(held => Reshown(held with {
                Questions = held.Questions.Filter(open => !ReferenceEquals(open.Asked, asked)),
            }, held.State)))).Uninterrupted
            from following in use(store.Changed.ReduceIO(unit, (_, next) => Posted(Stepped(held => Reshown(held with {
                Questions = held.Questions.Map(open => ReferenceEquals(open.Asked, dialog) ? Questioned(question, next, dialog, held) : open),
            }, held.State))).Map(static _ => Reduced.Continue(unit))).Fork(), static fork => fork.Cancel).Uninterrupted
            from answer in IO.liftAsync(env => dialog.Task.WaitAsync(env.Token))
            select answer).Bracket();

    public IO<Unit> Tell(Toast toast) => Stepped(held => Reshown(held.Notified(toast), held.State)).Map(static _ => unit);

    public IO<SKImage> Picture(Option<Key> region, float scale, Option<SKImage> behind = default)
        => from appearance in _host.Appearance
           from held in IO.lift(() => Volatile.Read(ref _held))
           let mount = held.Mount
           from theme in IO.lift(() => (_declared.Theme(Theme.Of(appearance)) with { Motion = MotionLevel.None }).Solved(appearance))
           let still = mount.Measured(mount.Stage, theme, Now).Next
           let window = still.Stage.Detached(region)
           let area = region.Bind(key => still.Stage.Regions.Find(held => held.Key == key)).Map(static held => held.Frame).IfNone(still.Stage.Bounds)
           let panes = still.Panes.Filter(pane => still.Stage.Detached(pane.Region) == window && pane.Clip.IntersectsWith(area))
           from picture in (Composition.Mounted(area.Size, panes, area.Location) with { Behind = behind }).Image(new SKImageInfo(0, 0), scale)
           select picture;

    private (object Asked, PaneContent Pane, IO<Unit> Dismissed) Questioned<TAnswer>(Question<TAnswer> question,
        Snapshot<TAnswer> snapshot, TaskCompletionSource<Option<TAnswer>> answered, Held held) where TAnswer : notnull {
        IO<Unit> dismissed = IO.lift(() => ignore(answered.TrySetResult(None)));
        CultureInfo culture = held.Mount.Theme.Host.Format.Culture;
        Row<TAnswer> cancel = Row.Run<TAnswer>(_messages.Write(culture, "Cancel"), _ => dismissed);
        Row<TAnswer> accept = Row.Run<TAnswer>(question.Accept.IfNone(() => _messages.Write(culture, "OK")),
            state => snapshot.Refused.Keys.ToSeq().Head.Match(
                Some: refused => Show(shown => shown with { Focused = Some(refused) }),
                None: () => IO.lift(() => ignore(answered.TrySetResult(Some(state)))))) with { Emphasis = question.Emphasis };
        return (answered, new PaneContent(Key.Slot.Question, new Place.Modal(), Tier.Modal, new View.Flex(PhysicalAxis.Vertical,
            [
                new View.Text(question.Title) { Role = TypeRole.Title },
                .. question.Groups.IsEmpty ? [] : Seq(new View.Scroll(PhysicalAxis.Vertical,
                    new Form<TAnswer>(snapshot, question.Groups) { Layout = held.State.Layout, Relaid = Relaid }).Grown()),
                new View.Flex(PhysicalAxis.Horizontal, Form.Button(cancel, snapshot), Form.Button(accept, snapshot)) {
                    Align = UnitPoint.TopTrailing, Wraps = true,
                }.Stretched(PhysicalAxis.Horizontal),
            ]) {
            Style = new(Tier.Modal.Role),
            Spoken = Accessible.Derived with { Label = question.Title },
        }) {
            Entrance = Some<Entrance>(new Entrance.Fade()),
        }, dismissed);
    }

    private IO<Unit> Relaid(Func<SessionLayout, SessionLayout> change) => _layout.Write(new Commit<SessionLayout>(nameof(SessionLayout), layout => change(layout)));

    // --- [SIGNALS]

    private IO<bool> Answered(HostSignal signal)
        => signal switch {
            HostSignal.Received received => Responded(held => Untaken(held, received.Event, held.Mount.Receive(received.Pane, received.Event, Now))),
            HostSignal.Staged staged => Stepped(held =>
                from settled in Settled(held, held.Mount.Measured(staged.Stage, held.Mount.Theme, Now))
                let released = Unheld(staged.Stage.Activity == Activity.Active ? settled.Next
                    : settled.Next with { Pending = None }, (_, _) => staged.Stage.Activity != Activity.Active)
                select (released.Next, settled.Dispatch.Combine(released.Dispatch))).Map(static _ => false),
            HostSignal.Appeared appeared => Stepped(held =>
                _declared.Theme(Theme.Of(appeared.Appearance)).Solved(appeared.Appearance)
                    .Bind(theme => Settled(held, held.Mount.Measured(held.Mount.Stage, theme, Now)))).Map(static _ => false),
            HostSignal.Pointed pointed => Show(state => state with { Spot = pointed.Spot }).Map(static _ => false),
            HostSignal.Ticked ticked => Stepped(held => Presented(held, ticked.Target - _origin)).Map(static _ => false),
            HostSignal.Closed closed => Responded(held => (closed.Pane == Key.Slot.Tools, closed.Pane == Key.Slot.Question, closed.Pane == Key.Slot.Search) switch {
                (true, _, _) when _declared.Collapses => Ran(held, Relaid(static layout => layout with { Panel = PanelState.Closed })),
                (true, _, _) => Ran(held, Relaid(identity)),
                (false, true, _) => held.Questions.Last.Map(question => Ran(held, question.Dismissed)).IfNone(() => Unchanged(held)),
                (false, false, true) => Reshown(held with { Search = None }, held.State),
                (false, false, false) => Unchanged(held),
            }).Map(static _ => false),
            HostSignal.Animating animating => Stepped(held => Settled(held, held.Mount.Animating(animating.Pane, animating.Nodes, Now))).Map(static _ => false),
        };

    private static Fin<(Held Next, Dispatch Dispatch)> Presented(Held held, NodaTime.Duration at)
        => at < held.Mount.Laid.LastTick ? Unchanged(held) : Settled(held with {
            Starts = 0,
            Slow = held.Snapshot.Held.IsSome && held.LastFrame.Exists(prior => (at - prior).TotalSeconds > 1d / 30d),
            LastFrame = held.Snapshot.Held.IsSome ? Some(at) : None,
        }, held.Mount.Advance(at));

    // --- [KEYS]

    private Fin<(Held Next, Dispatch Dispatch)> Untaken(Held held, InputEvent input, (Mount Next, Dispatch Dispatch) stepped)
        => from settled in Settled(held, stepped)
           let released = Unheld(settled.Next, (_, modifiers) => input is InputEvent.Unfocused || modifiers != input.Modifiers)
           from answered in (input, stepped.Dispatch.Taken) switch {
               (InputEvent.Pressed pressed, false) => Chorded(released.Next, pressed).IfNone(() => Unchanged(released.Next with { Pending = None })),
               (InputEvent.Released lifted, false) => released.Next.Holding.Find(Shortcut.Canonical(lifted.Key))
                   .Map(holding => Ran(released.Next with { Holding = released.Next.Holding.Remove(Shortcut.Canonical(lifted.Key)) }, holding.Released))
                   .IfNone(() => Unchanged(released.Next)),
               (InputEvent.Pressed, true) => Unchanged(released.Next with { Pending = None }),
               (InputEvent.Released, true)
                   or (InputEvent.Pointer or InputEvent.Hover or InputEvent.Scroll or InputEvent.Magnify or InputEvent.Rotate or InputEvent.Composed or InputEvent.Inserted
                       or InputEvent.Unfocused or InputEvent.FocusRequested or InputEvent.SelectText or InputEvent.ScrollPosition or InputEvent.Assign
                       or InputEvent.Drop or InputEvent.Perform or InputEvent.Pasted or InputEvent.Picked, _) => Unchanged(released.Next),
           }
           select (answered.Next, settled.Dispatch.Combine(released.Dispatch).Combine(answered.Dispatch));

    private Option<Fin<(Held Next, Dispatch Dispatch)>> Chorded(Held held, InputEvent.Pressed pressed)
        => (Shortcut.Canonical(pressed.Key) is ConsoleKey.Escape
            ? Cancelled(held with { Pending = None })
            : held.Pending.Filter(pending => pending.Due > Now && pending.Next.Struck(pressed.Key, pressed.Modifiers))
                .Map(pending => pending.Binding.Struck(held with { Pending = None }))
            || Bindings(held, keys => (held.Mount.Keys.Entering.IsNone || !keys.Rests) && keys.Struck(pressed.Key, pressed.Modifiers)).Head
                .Map(binding => binding.Keys switch {
                    Shortcut.Pressed { Then: var then } => then.Match(
                        Some: next => Unchanged(held with { Pending = Some((next, binding, Now + held.Mount.Waits.Chord)) }),
                        None: () => binding.Struck(held with { Pending = None })),
                    Shortcut.Held when pressed.Repeated || held.Holding.ContainsKey(Shortcut.Canonical(pressed.Key)) => Unchanged(held),
                    Shortcut.Held => binding.Struck(held with {
                        Pending = None,
                        Holding = binding.Released.Fold(held.Holding, (holding, released) => holding.AddOrUpdate(Shortcut.Canonical(pressed.Key), (pressed.Modifiers, released))),
                    }),
                })
            )
            .Map(static struck => struck.Map(static done => (done.Next, done.Dispatch with { Taken = true })));

    private Option<Fin<(Held Next, Dispatch Dispatch)>> Cancelled(Held held)
        => (held.Search.IsSome, held.Questions.Last) switch {
            (true, _) => Some(Reshown(held with { Search = None }, held.State)),
            (false, { IsSome: true } question) => question.Map(open => Ran(held, open.Dismissed)),
            (false, _) => held.Snapshot.Targets.Head.Bind(head => _declared.Cancel(head, held.View,
                    held.State.Hidden ? Some(Show(static state => state with { Hidden = false })) : None))
                .Map(effect => Ran(held, effect))
                || _declared.Panes.Rev().Find(pane => pane.Open.IsSome && Visible(held, pane) && Opened(held.Snapshot, pane))
                    .Bind(static pane => pane.Open).Map(open => Ran(held,
                        open.Member.In(held.Snapshot).Write(EditPhase.Commit, value: false) >> _refresh.Map(static _ => unit))),
        };

    private Seq<Binding> Bindings(Held held, Func<Shortcut, bool> struck)
        => _declared.Hide.Filter(struck).Map(keys => new Binding(keys, next => Reshown(next, next.State with { Hidden = !next.State.Hidden }))).ToSeq()
            + _declared.Search.Filter(struck).Map(keys => new Binding(keys, next => Searched(next, _declared.Rows(next.View)))).ToSeq()
            + toSeq(Interface<TState>.Within(_declared.Commands)
                    .Choose(row => (row.Key.Bind(held.State.Layout.Keys.Find).Map(static keys => (Keys: keys, Kept: true)) | row.Keys.Map(static keys => (Keys: keys, Kept: false)))
                        .Filter(bound => struck(bound.Keys))
                        .Map(bound => (Row: row, bound.Keys, bound.Kept)))
                    .OrderByDescending(static bound => bound.Kept))
                .Choose(bound => Acted(held.Snapshot, bound.Row, bound.Keys));

    private Option<Binding> Acted(Snapshot<TState> snapshot, Row<TState> row, Shortcut keys)
        => row switch {
            Command<TState> command => Strip<TState>.Offering(command, snapshot).Match(
                Some: offered => Some(new Binding(keys, next => Searched(next, offered))),
                None: () => Strip<TState>.Run(command, snapshot).Map(run => new Binding(keys, next => Ran(next, run)))),
            Field<TState, bool> flag => flag.Member.In(snapshot) switch {
                { Settable: false } => None,
                var bound => keys switch {
                    Shortcut.Held => Some(new Binding(keys, next => Ran(next, bound.Write(EditPhase.Commit, value: true))) {
                        Released = Some(bound.Write(EditPhase.Commit, value: false)),
                    }),
                    Shortcut.Pressed => Some(new Binding(keys, next => Ran(next, bound.Write(EditPhase.Commit, !bound.Value.IfNone(noneValue: false))))),
                },
            },
            Group<TState> group => Some(new Binding(keys, next => Searched(next, group.Rows))),
            Field<TState> or Display<TState> => None,
        };

    private static (Held Next, Dispatch Dispatch) Unheld(Held held, Func<KeyName, KeyModifiers, bool> ends)
        => (held with { Holding = held.Holding.Filter((key, holding) => !ends(key, holding.Modifiers)) },
            Dispatch.Empty with { Effects = toSeq(held.Holding.Filter((key, holding) => ends(key, holding.Modifiers)).Values).Map(static holding => holding.Released) });

    private static Fin<(Held Next, Dispatch Dispatch)> Ran(Held held, IO<Unit> effect) => (held, Dispatch.Empty with { Effects = [effect], Taken = true });

    private static Fin<(Held Next, Dispatch Dispatch)> Unchanged(Held held) => (held, Dispatch.Empty);

    // --- [PANES]

    private Fin<(Held Next, Dispatch Dispatch)> Reshown(Held held, SessionState state) {
        Held next = held with { State = state, Snapshot = held.Snapshot with { Hovered = state.Hovered } };
        Mount mount = state.Layout.Tool == held.State.Layout.Tool ? held.Mount
            : held.Mount with { Laid = held.Mount.Laid with { Pictures = [] } };
        return from shown in mount.Show(Panes(next), Now)
               let focused = state.Focused == held.State.Focused ? (shown.Next, Dispatch: Dispatch.Empty) : shown.Next.Focus(state.Focused, Now)
               select (next with { Mount = focused.Next }, shown.Dispatch.Combine(focused.Dispatch));
    }

    private Fin<(Held Next, Dispatch Dispatch)> Searched(Held held, Seq<Row<TState>> rows) => Reshown(held with { Search = Some(("", rows)) }, held.State);

    private bool Visible(Held held, Pane<TState> pane)
        => (!held.State.Hidden || pane.WhileHidden) && held.Snapshot.Targets.Head.Exists(head => pane.Shown(head, held.View))
            && _declared.Shows(pane, held.Snapshot, held.State.Layout.Tool);

    private Seq<PaneContent> Panes(Held held) {
        Snapshot<TState> snapshot = Refusing(held);
        SessionLayout layout = held.State.Layout;
        Key key = layout.Query;
        Option<string> text = layout.Queries.Find(key);
        Bound<string> query = new(key, nameof(SessionLayout.Queries), text, edit =>
            edit.Phase == EditPhase.Cancel
                ? Relaid(next => next with { Queries = next.Queries.Remove(key) })
                : IO.lift(() => edit.From(text)).Bind(value => Relaid(next => next with { Queries = next.Queries.AddOrUpdate(key, value) }))) {
            Settable = true, Format = snapshot.Format,
        };
        Group<TState> Composed(Group<TState> group) => group with { Rows = group.Rows + group.Content(snapshot, held.View, held.Mount.Theme, query) };
        Seq<Pane<TState>> visible = _declared.Panes.Filter(pane => Visible(held, pane)).Strict();
        Seq<PaneContent> panes = visible.Filter(pane => Opened(snapshot, pane)).Map(pane => {
            View content = new Form<TState>(snapshot, Interface<TState>.Grouped(pane.Groups).Map(Composed)) {
                Layout = layout, Relaid = Relaid, Arrangement = pane.Arrangement, Style = pane.Style,
            };
            Place place = pane.Place is Place.Pointer pointer ? pointer with { Anchor = held.State.Spot } : pane.Place;
            return Kept(new PaneContent(pane.Key, place, pane.Tier.IfNone(Tier.Card),
                held.State.Hidden ? content.WithState(StyleState.Inactive) : content) {
                Width = pane.Width, Height = pane.Height, Entrance = pane.Entrance, Captured = pane.Captured,
            }, layout);
        });
        return held.State.Hidden ? panes : Received(snapshot,
            Tools(snapshot, held, visible, query, Composed) + panes
            + (held.Toasts.IsEmpty ? Seq<PaneContent>() : Seq(new PaneContent(Key.Slot.Notices, _declared.NoticesAt, Tier.Card,
                new Notices(held.Toasts, key => Stepped(next => Reshown(next with { Toasts = next.Toasts.Filter(toast => toast.Key != key) }, next.State)).Map(static _ => unit)))))
            + held.Questions.Last.Map(static question => question.Pane).ToSeq()
            + held.Search.Map(search => new PaneContent(Key.Slot.Search, new Place.Modal(), Tier.Menu, new Menu<TState>(Closing(search.Rows), Closing(snapshot, search.Rows)) {
                Query = Some(new Bound<string>(Key.Slot.Search, nameof(Interface<>.Search), Some(search.Query), edit => Stepped(next =>
                    next.Search.Match(
                        Some: open => edit.Phase == EditPhase.Cancel ? Reshown(next with { Search = None }, next.State)
                            : edit.Change(open.Query).Bind(query => Reshown(next with { Search = Some(open with { Query = query }) }, next.State)),
                        None: () => Unchanged(next))).Map(static _ => unit)) { Settable = true }),
                Preview = key => Recording(layout, search.Rows, key),
            })).ToSeq());
    }

    private Snapshot<TState> Refusing(Held held)
        => held.Snapshot with {
            Refused = held.Snapshot.Refused.AddOrUpdateRange(_declared.Panes.Choose(pane =>
                from open in pane.Open
                from unfit in held.Mount.Unfit.Find(pane.Key)
                select (open.Property.Key, (Error)Fault.Of(unfit, pane.Key)))),
        };

    private Seq<PaneContent> Tools(Snapshot<TState> snapshot, Held held, Seq<Pane<TState>> visible, Bound<string> query, Func<Group<TState>, Group<TState>> compose) {
        SessionLayout layout = held.State.Layout;
        ToolPanel<TState> panel = new(_declared with {
            Tools = _declared.Tools.Map(tool => tool.Key == layout.Tool ? tool with { Groups = tool.Groups.Map(compose).Strict() } : tool),
        }, snapshot, Bounded(new Key.Named(nameof(SessionLayout.Tool)), Some(layout.Tool), static (next, tool) => next with { Tool = tool })) {
            Session = held.View,
            Query = Some(query),
            Layout = Some(Bounded(new Key.Named(nameof(SessionState.Layout)), Some(layout), static (_, next) => next)),
        };
        Seq<Row<TState>> switches = visible.Choose(static pane => pane.Open.Map(Row<TState> (open) => open with { Name = pane.Name }));
        Seq<PaneContent> actions = switches.IsEmpty ? [] : [new PaneContent(Key.Slot.Switches, new Place.Beside(), Tier.Strip, new Strip<TState>(switches, snapshot))];
        UnitPoint edge = (held.Mount.Stage.Panel.Map(static panel => panel.Edge) || held.DockEdge)
            .IfNone(() => snapshot.Format.Culture.TextInfo.IsRightToLeft ? UnitPoint.Leading : UnitPoint.Trailing);
        Side side = edge == UnitPoint.Top ? Side.Top : edge == UnitPoint.Bottom ? Side.Bottom
            : edge == UnitPoint.Leading ? Side.Near : Side.Far;
        Seq<PaneContent> Edge(PanelState panel)
            => _declared.Collapses
                ? [new PaneContent(Key.Slot.Edge, new Place.Floating(edge) { Region = Region.Active }, Tier.Strip,
                    new EdgeHandle(Bounded(new Key.Named(nameof(SessionLayout.Panel)), Some(panel), static (next, value) => next with { Panel = value }), side))]
                : [];
        Seq<PaneContent> Panel(Place place, Seq<PaneContent> edge) => _declared.Tools.IsEmpty ? actions : Kept(new PaneContent(Key.Slot.Tools, place, Tier.Panel, panel), layout).Cons(edge + actions);
        return layout.Panel.Switch(
            (Declared: _declared, Actions: actions, Edge: (Func<PanelState, Seq<PaneContent>>)Edge, Panel: (Func<Place, Seq<PaneContent>, Seq<PaneContent>>)Panel),
            docked: static held => held.Panel(held.Declared.ToolsAt, held.Edge(PanelState.Docked)),
            undocked: static held => held.Panel(new Place.Floating(UnitPoint.Center) { Movable = true }, []),
            collapsed: static held => (held.Declared.Tools.IsEmpty, held.Declared.Collapses) switch {
                (true, _) => held.Actions,
                (false, true) => held.Edge(PanelState.Collapsed) + held.Actions,
                (false, false) => held.Panel(held.Declared.ToolsAt, []),
            },
            closed: static _ => []);
    }

    private Seq<PaneContent> Received(Snapshot<TState> snapshot, Seq<PaneContent> contents)
        => _declared.Dropped
            .Map(dropped => Drop.Of<Transfer.Files>((files, _, _) => Strip<TState>.Ran(new Operation<TState>(state => dropped(state, files.Entries)), snapshot)
                .Bind(static run => run.ToFin(Fault.Of(PresentationReason.Missing, typeof(TState))))))
            .Fold(contents, static (held, drop) => held.Map(content => content
                with { Content = content.Content with { Behavior = content.Content.Behavior with { Drop = drop } } }));

    private PaneContent Kept(PaneContent content, SessionLayout layout)
        => content.Place switch {
            Place.Floating { Movable: true } floating => content with {
                Place = layout.Moved.Find(content.Pane).Map(at => (Place)(floating with { At = at })).IfNone(floating),
                Width = layout.Sized.Find(content.Pane).Bind(static width => Metric.Points.Validated(width).ToOption())
                    .Map(static width => (Sizing)new Sizing.Fixed(width)).IfNone(content.Width),
                Relaid = Relaid,
            },
            Place.Floating or Place.Panel or Place.Beside or Place.Pointer or Place.Modal => content,
        };

    private Bound<T> Bounded<T>(Key key, Option<T> value, Func<SessionLayout, T, SessionLayout> written) where T : notnull
        => new(key, key.Identifier, value, edit => (edit.Phase == EditPhase.Commit) switch {
            true => IO.lift(() => edit.From(value)).Bind(next => Relaid(layout => written(layout, next))),
            false => unitIO,
        }) {
            Settable = true,
        };

    private Option<View> Recording(SessionLayout layout, Seq<Row<TState>> rows, Key key)
        => from row in Interface<TState>.Within(rows).Find(row => row is Command<TState> && row.Key == key)
           let chord = layout.Keys.Find(key) | row.Keys
           select (View)new ShortcutField(Bounded(key, chord, (next, recorded) => next with { Keys = next.Keys.AddOrUpdate(key, recorded) }) with {
               Name = row.Name.IfNone(key.Identifier),
               Help = row.Help,
           });

    private IO<Unit> Unsearched => Stepped(next => Reshown(next with { Search = None }, next.State)).Map(static _ => unit);

    private Snapshot<TState> Closing(Snapshot<TState> snapshot, Seq<Row<TState>> rows) {
        HashSet<Key> kept = toHashSet(Interface<TState>.Within(rows).Choose(static row => row switch {
            Field<TState, bool> or Command<TState> or Display<TState> or Group<TState> => Option<Key>.None,
            Field<TState> field => Some(field.Property.Key),
        }));
        return snapshot with {
            Edited = (property, edit) => snapshot.Edited(property, edit).Bind(_ => when(edit.Phase == EditPhase.Commit && !kept.Contains(property.Key), Unsearched).As()),
        };
    }

    private Seq<TRow> Closing<TRow>(Seq<TRow> rows) where TRow : Row<TState>
        => rows.Map(row => (TRow)((Row<TState>)row switch {
            Operation<TState> operation => operation with { Effect = state => operation.Effect(state).Map(run => run.Bind(_ => Unsearched)) },
            Group<TState> group => group with { Rows = Closing(group.Rows), Actions = Closing(group.Actions) },
            Field<TState> or Command<TState> or Display<TState> => (Row<TState>)row,
        }));

    private static bool Opened(Snapshot<TState> snapshot, Pane<TState> pane) => pane.Open.ForAll(open => snapshot.Targets.Head.Bind(open.Member.Read).IfNone(noneValue: false));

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

    private IO<bool> Stepped(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step)
        => IO.lift(() => Locked(held => step(held).Bind(next => _disposed ? Unchanged(held) : Refreshed(held, next))))
            .Bind(stepped => _disposed ? IO.pure(value: false) :
                from applied in _host.Apply(stepped.Dispatch.Changes)
                from lifted in stepped.Dispatch.Lifted.MapM(static lift => lift)
                from carried in _host.Apply(lifted)
                from framed in _host.Run(stepped.Next.Schedule is FrameSchedule.Frame)
                from armed in IO.lift(Armed)
                from posted in stepped.Prior == stepped.Next.State ? unitIO : _changes.Post(stepped.Next.State)
                from ran in stepped.Dispatch.Effects.IterM(identity)
                select stepped.Dispatch.Taken);

    private Fin<(Held Next, Dispatch Dispatch)> Refreshed(Held prior, (Held Next, Dispatch Dispatch) stepped) {
        Option<Key> hover = Hovered(stepped.Next);
        Held next = stepped.Next.State.Hovered == hover ? stepped.Next : stepped.Next with { State = stepped.Next.State with { Hovered = hover } };
        bool changed = next.Mount.Unfit != prior.Mount.Unfit;
        Held notified = changed ? _declared.Panes.Choose(pane =>
            from reason in next.Mount.Unfit.Find(pane.Key)
            where pane.Open.IsNone && prior.Mount.Unfit.Find(pane.Key).ForAll(previous => previous != reason)
            select new Toast(Fault.Of(reason, pane.Name).Message)).Fold(next, static (held, toast) => held.Notified(toast)) : next;
        return (changed || next.Mount.Stage != prior.Mount.Stage || next.State.Hovered != prior.State.Hovered ? Reshown(notified, next.State) : Unchanged(next))
            .Bind(shown => Pictured(prior, shown.Next, stepped.Dispatch.Combine(shown.Dispatch)));
    }

    private Fin<(Held Next, Dispatch Dispatch)> Pictured(Held prior, Held held, Dispatch output) {
        Mount mount = held.Mount;
        bool switched = prior.State.Layout.Tool != held.State.Layout.Tool;
        HashMap<Seq<Key>, Well> laid = toHashMap(mount.Laid.Pictured(_policy).Map(at => {
            Well well = new(at.Picture, at.Size, at.Frame, at.Clip);
            Well next = switched ? well : held.Wells.Find(at.Path).Map(old => well with { Running = old.Running, Shown = old.Shown }).IfNone(well);
            return (at.Path, next.Current || !_pictures.ScopedTryGet(next.Key, out Lifetime<ImageSource>? image)
                ? next : next with { Shown = Some((next.Key, Fin.Succ(image))) });
        }));
        HashMap<Seq<Key>, Fin<ImageSource>> pictures = toHashMap(toSeq(laid.AsIterable()).Choose(entry =>
            entry.Value.Shown.Map(shown => (entry.Key, shown.Result.Map(static lifetime => lifetime.Value)))));
        Held ready = held with { Wells = laid };
        return (pictures == mount.Laid.Pictures ? Unchanged(ready) :
            (mount with { Laid = mount.Laid with { Pictures = pictures } }).Show(mount.Laid.Contents, Now)
                .Map(shown => (Next: ready with { Mount = shown.Next }, shown.Dispatch)))
            .Map(shown => Scheduled(prior, held, shown.Next, output.Combine(shown.Dispatch)))
            .MapFail(error => {
                toSeq(laid.AsIterable()).Choose(entry => entry.Value.Image.Filter(image =>
                    !prior.Wells.Find(entry.Key).Bind(static well => well.Image).Exists(was => ReferenceEquals(was, image)))).Iter(static image => image.Dispose());
                return error;
            });
    }

    private (Held Next, Dispatch Dispatch) Scheduled(Held prior, Held incoming, Held held, Dispatch output) {
        Mount mount = held.Mount;
        HitMap map = mount.Laid.Map;
        bool dragging = held.Snapshot.Held.IsSome;
        bool visible = mount.Stage.Activity != Activity.Hidden && !mount.Laid.Frames.IsEmpty;
        bool slow = dragging && held.Slow && prior.Snapshot.Held == held.Snapshot.Held;
        int starts = dragging && held.Snapshot.Held == prior.Snapshot.Held ? held.Starts : 0;
        float margin = mount.Theme.Points(_policy.PrefetchMargin);
        Option<SKPoint> pointer = mount.Pointers.Pointer.Bind(at => Pointers.Staged(map, at.Pane, at.At));
        Option<Seq<Key>> capture = mount.Pointers.Capture.Map(static part => part.Owner);
        Option<Seq<Key>> field = held.Snapshot.Held.Map(static key => new Key.Path([key]).Segments);
        Seq<(Seq<Key> Path, Well Well)> wells = toSeq(held.Wells.AsIterable()).Map(static entry => (entry.Key, entry.Value)).Strict();
        Seq<((object Identity, SKSizeI Pixels) Key, EnvIO Scope)> active = wells.Choose(static entry => entry.Well.Running).Strict();
        HashSet<(object Identity, SKSizeI Pixels)> running = toHashSet(active.Map(static job => job.Key));
        int room = visible ? int.Max(0, _policy.Concurrency - active.Count) : 0;
        int budget = dragging ? int.Min(room, int.Max(0, _policy.DragBudget - starts)) : room;
        Seq<(Seq<Key> Path, Well Well)> pending = room is 0 ? [] : toSeq(wells
            .Filter(entry => !entry.Well.Current && entry.Well.Running.IsNone && !running.Contains(entry.Well.Key)
                && entry.Well.Frame.IntersectsWith(SKRect.Inflate(entry.Well.Clip, margin, margin)) && Allowed(entry.Path))
            .Select(entry => (Entry: entry, Rank: Rank(entry.Path, entry.Well), Distance: Distance(entry.Well.Frame)))
            .OrderBy(static job => job.Rank).ThenBy(static job => job.Distance)
            .ThenBy(static job => job.Entry.Well.Frame.Top).ThenBy(static job => job.Entry.Well.Frame.Left)
            .Select(static job => job.Entry).DistinctBy(static job => job.Well.Key).Take(budget == int.MaxValue ? budget : budget + 1)).Strict();
        Seq<(Seq<Key> Path, Well Well, EnvIO Scope)> started = pending.Take(budget).Map(entry => (entry.Path, entry.Well,
            _context.Match(Some: static seat => EnvIO.New(token: CancellationToken.None, syncContext: seat.Context),
                None: static () => EnvIO.New(token: CancellationToken.None)))).Strict();
        Seq<IO<Unit>> cancelled = toSeq(incoming.Wells.Values).Choose(static well => well.Running)
            .Filter(job => !active.Exists(other => ReferenceEquals(job.Scope, other.Scope)))
            .Map(static job => IO.lift(job.Scope.Source.Cancel));
        Seq<Lifetime<ImageSource>> retired = prior.Retiring + toSeq(prior.Wells.AsIterable()).Choose(entry =>
            entry.Value.Image.Filter(image => !held.Wells.Find(entry.Key).Bind(static well => well.Image).Exists(next => ReferenceEquals(image, next))));
        HashSet<ImageSource> drawn = retired.IsEmpty ? [] : toHashSet(mount.Panes.Bind(static pane => pane.Painting.Roots)
            .Bind(static root => root.Preorder).Choose(static layout => layout.View.Case<View.Image>().Map(static image => image.Source)));
        FrameSchedule schedule = dragging && room > 0 && pending.Count > budget && _policy.DragBudget > 0
            ? new FrameSchedule.Frame() : ReferenceEquals(mount, prior.Mount) ? prior.Schedule : output.Schedule;
        return (held with {
            Schedule = schedule,
            Wells = held.Wells.AddOrUpdateRange(started.Map(job => (job.Path, job.Well with { Running = Some((job.Well.Key, job.Scope)) }))),
            Retiring = retired.Filter(image => drawn.Contains(image.Value)).Strict(),
            Starts = starts + started.Count,
            Slow = slow,
            LastFrame = dragging ? held.LastFrame : None,
        }, output with {
            Effects = cancelled + retired.Filter(image => !drawn.Contains(image.Value)).Map(static image => IO.lift(image.Dispose))
                + started.Map(job => Started(job.Path, job.Well, job.Scope)) + output.Effects,
        });

        bool Allowed(Seq<Key> path)
            => !dragging || !path.Inits.Rev().Choose(map.Node)
                .Filter(static node => node.View.Style.Role == Some(StyleRole.Field) || node.View.Spoken.Role == Some(AccessRole.Slider))
                .Exists(node => slow || capture.Exists(owner => owner.StartsWith(node.Path) || path.StartsWith(owner))
                    || field.Exists(key => !key.IsEmpty && new Key.Path(path).Segments.Window(key.Count).Any(run => run.SequenceEqual(key))));

        int Rank(Seq<Key> path, Well well)
            => (well.Frame.IntersectsWith(well.Clip), pointer) switch {
                (false, _) => 3,
                (true, var at) when at.Exists(point => well.Frame.Contains(point) && well.Clip.Contains(point)) => 0,
                (true, _) when capture.Exists(owner => owner.Head == path.Head) => 1,
                _ => 2,
            };

        float Distance(SKRect frame) => pointer.Map(at => SKPoint.Distance(at, new SKPoint(frame.MidX, frame.MidY))).IfNone(0f);
    }

    private IO<Unit> Started(Seq<Key> path, Well well, EnvIO scope)
        => IO.liftVAsync(() => well.Picture.Render(well.Pixels).RunAsync(scope)).Try().Run().As()
            .Bind(result => Posted(Stepped(held => Landed(held, path, scope, result))))
            .Ensuring(IO.lift(scope.Dispose)).Fork().Map(static _ => unit);

    private Fin<(Held Next, Dispatch Dispatch)> Landed(Held held, Seq<Key> path, EnvIO scope, Fin<ImageSource> result) {
        Option<((object Identity, SKSizeI Pixels) Key, EnvIO Scope)> running = held.Wells.Find(path)
            .Bind(static well => well.Running).Filter(job => !_disposed && ReferenceEquals(job.Scope, scope));
        return running.Match(
            Some: job => {
                Fin<Lifetime<ImageSource>> answer = result.Bind(image => Try.lift(() => _pictures.ScopedGetOrAdd(job.Key,
                    static (_, source) => new Scoped<ImageSource>(source), image)).Run().MapFail(error => image.Using(_ => error)));
                Well well = held.Wells[path];
                bool current = well.Key.Equals(job.Key);
                answer.ToOption().Filter(_ => !current).Iter(static lease => lease.Dispose());
                return Unchanged(held with {
                    Wells = held.Wells.SetItem(path, well with {
                        Running = None,
                        Shown = current ? Some((job.Key, answer)) : well.Shown,
                    }),
                });
            },
            None: () => {
                result.Iter(static image => image.Dispose());
                return Unchanged(held);
            });
    }

    private Fin<(SessionState Prior, Held Next, Dispatch Dispatch)> Locked(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step) {
        lock (_gate) {
            Held prior = _held;
            Fin<(Held Next, Dispatch Dispatch)> stepped = step(prior);
            stepped.Iter(held => Volatile.Write(ref _held, held.Next));
            return stepped.Map(held => (prior.State, held.Next, held.Dispatch));
        }
    }

    private IO<Unit> Posted(IO<bool> step)
        => IO.liftVAsync(env => _context.Filter(static seat => !ReferenceEquals(seat.Context, SynchronizationContext.Current) && seat.Thread != Environment.CurrentManagedThreadId).Match(
            Some: seat => OnContextAsync(seat.Context, env, step),
            None: () => step.RunSafeAsync(env))).Map(unit);

    private static async ValueTask<Fin<bool>> OnContextAsync(SynchronizationContext context, EnvIO env, IO<bool> step) {
        using EnvIO environment = EnvIO.New(env.Resources, env.Token, syncContext: context);
        ValueTask<Fin<bool>> started = await IO.lift(() => step.RunSafeAsync(environment)).Post().RunAsync(environment).ConfigureAwait(false);
        return await started.ConfigureAwait(false);
    }

    private Unit Armed() {
        lock (_gate) {
            Option<NodaTime.Duration> next = _held.Schedule is FrameSchedule.At at ? Some(at.Due) : None;
            if (!_disposed && next != _deadline) {
                TimeSpan due = next.Map(at => TimeSpan.FromMilliseconds(double.Ceiling(double.Max(0d, (at - Now).TotalMilliseconds))))
                    .IfNone(Timeout.InfiniteTimeSpan);
                if (_timer.Change(due, Timeout.InfiniteTimeSpan)) _deadline = next;
            }
        }

        return unit;
    }

    private void Elapsed() {
        lock (_gate) _deadline = None;
        ignore(Posted(Stepped(held => Settled(held, held.Mount.Advance(Now)))).RunSafe());
    }
}
