using System.Globalization;
using Microsoft.VisualStudio.Threading;
using Rasm.Traversals;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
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

public sealed partial class InterfaceSession<TState> : IDisposable where TState : notnull {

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
        internal LivePictures.State Pictures { get; init; } = new();
        internal FrameSchedule Schedule { get; init; } = new FrameSchedule.Event();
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

    private readonly LivePictures _pictures;
    private volatile bool _disposed;
    private readonly IPaneHost _host;
    private readonly IO<bool> _refresh;
    private readonly StateSource<SessionLayout> _layout;
    private readonly Interface<TState> _declared;
    private readonly Messages _messages;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly NodaTime.Duration _origin;
    private readonly Option<(SynchronizationContext Context, JoinableTaskContext Threading)> _context;
    private readonly ITimer _timer;
    private readonly Conduit<SessionState, SessionState> _changes = Conduit.make(Buffer<SessionState>.Newest(1));
    private readonly Atom<Seq<IO<Unit>>> _subscriptions = Atom(Seq<IO<Unit>>());
    private readonly Lock _gate = new();
    private Option<NodaTime.Duration> _deadline;
    private Held _held;

    private InterfaceSession(IPaneHost host, IO<Snapshot<TState>> snapshot, StateSource<SessionLayout> layout, Interface<TState> declared,
        TimeProvider clock, Option<(SynchronizationContext Context, JoinableTaskContext Threading)> context, Held held) {
        (_host, _layout, _declared, _clock, _context, _held, _epoch) = (host, layout, declared, clock, context, held, clock.GetTimestamp());
        _origin = clock.GetElapsedTime(0L, _epoch).ToDuration();
        _refresh = snapshot.Bind(next => Stepped(current => {
            Snapshot<TState> shown = next with { Hovered = current.State.Hovered };
            return shown == current.Snapshot ? Unchanged(current) : Reshown(current with { Snapshot = shown }, current.State);
        }));
        _pictures = new LivePictures(declared.LivePictures);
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
        => (from context in IO.lift(static () => Optional(SynchronizationContext.Current).Map(static held => (Context: held, Thread: Thread.CurrentThread)))
            from stage in host.Stage
            from appearance in host.Appearance
            from snapshot in store.Now
            from theme in IO.lift(() => declared.Theme(Theme.Of(appearance)).Solved(appearance))
            from kept in layout.Read
            select new InterfaceSession<TState>(host, store.Now, layout, declared, clock,
                context.Map(static held => (held.Context, new JoinableTaskContext(held.Thread, held.Context))), new Held(
                    Mount.Over(stage, theme, appearance.Shaping),
                    new SessionState(kept.Head.IfNone(() => new SessionLayout(declared.Start.IfNone(Key.Slot.Tools)))),
                    snapshot)))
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
        Held held;
        lock (_gate) {
            if (_disposed) return;
            _disposed = true;
            held = _held;
        }

        _timer.Dispose();
        Seq<IO<Unit>> releasing = held.Questions.Map(static question => question.Dismissed)
            + held.Mount.Released
            + toSeq(held.Holding.Values).Map(static holding => holding.Released);
        (_subscriptions.Value.Rev() + releasing
            + Seq(_host.Apply(held.Mount.Panes.Map(static PaneChange (pane) => new PaneChange.Closed(pane.Pane))), _host.Run(frames: false)))
            .Iter(static effect => ignore(effect.RunSafe()));
        _context.Iter(static held => held.Threading.Dispose());
        toSeq(held.Mount.Laid.Trees.Values).Iter(static tree => tree.Outlines.Dispose());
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

    private Fin<(Held Next, Dispatch Dispatch)> Presented(Held held, NodaTime.Duration at)
        => at < held.Mount.Laid.LastTick ? Unchanged(held) : Settled(held with {
            Pictures = held.Pictures.Presented(held.Snapshot.Held.IsSome, at, _declared.LivePictures.InteractiveFrameInterval),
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
        LivePictures.State resolved = _pictures.Reconciled(held.Pictures, mount, prior.State.Layout.Tool != held.State.Layout.Tool);
        HashMap<Seq<Key>, Fin<ImageSource>> images = resolved.Displayed;
        Fin<(Mount Next, Dispatch Dispatch)> prepared = images == mount.Laid.Pictures ? (mount, Dispatch.Empty)
            : (mount with { Laid = mount.Laid with { Pictures = images } }).Show(mount.Laid.Contents, Now);
        return prepared.Map(shown => {
            Dispatch dispatch = output.Combine(shown.Dispatch);
            (LivePictures.State pictures, Seq<IO<Unit>> effects, bool waits) = _pictures.Scheduled(prior.Pictures, held.Pictures, resolved, shown.Next,
                held.Snapshot.Held.IsSome, held.Snapshot.Held == prior.Snapshot.Held, held.Snapshot.Held,
                () => _context.Match(Some: static seat => EnvIO.New(token: CancellationToken.None, syncContext: seat.Context),
                    None: static () => EnvIO.New(token: CancellationToken.None)), Started);
            return (held with {
                Mount = shown.Next,
                Pictures = pictures,
                Schedule = waits ? new FrameSchedule.Frame() : ReferenceEquals(shown.Next, prior.Mount) ? prior.Schedule : dispatch.Schedule,
            }, dispatch with { Effects = effects + dispatch.Effects });
        })
            .MapFail(error => {
                toSeq((held.Pictures.Leases + resolved.Leases).Except(prior.Pictures.Leases)).Iter(static lease => lease.Dispose());
                return error;
            });
    }

    private IO<Unit> Started(LivePictures.Well well, EnvIO scope)
        => IO.liftVAsync(() => well.Picture.Render(well.Pixels).RunAsync(scope)).Try().Run().As()
            .Bind(result => {
                ImageSource? unclaimed = result.IsSucc ? result.ThrowIfFail() : null;
                return Posted(Stepped(held => {
                    _ = Interlocked.Exchange(ref unclaimed, value: null);
                    return Unchanged(held with { Pictures = _pictures.Completed(held.Pictures, well, scope, result, _disposed) });
                })).Ensuring(IO.lift(() => Interlocked.Exchange(ref unclaimed, value: null)?.Dispose()));
            })
            .Ensuring(IO.lift(scope.Dispose)).Fork().Map(static _ => unit);

    private Fin<(SessionState Prior, Held Next, Dispatch Dispatch)> Locked(Func<Held, Fin<(Held Next, Dispatch Dispatch)>> step) {
        lock (_gate) {
            Held prior = _held;
            Fin<(Held Next, Dispatch Dispatch)> stepped = step(prior);
            stepped.Iter(held => Volatile.Write(ref _held, held.Next));
            return stepped.Map(held => (prior.State, held.Next, held.Dispatch));
        }
    }

    private IO<Unit> Posted(IO<bool> step)
        => IO.liftVAsync(env => _context.Filter(static seat => !seat.Threading.IsOnMainThread).Match(
            Some: seat => OnContextAsync(seat.Context, seat.Threading.Factory, env, step),
            None: () => step.RunSafeAsync(env))).Map(unit);

    private static async ValueTask<Fin<bool>> OnContextAsync(SynchronizationContext context, JoinableTaskFactory threading, EnvIO env, IO<bool> step) {
        await threading.SwitchToMainThreadAsync(env.Token);
        using EnvIO environment = EnvIO.New(env.Resources, env.Token, env.Source, context);
        return await step.RunSafeAsync(environment).ConfigureAwait(false);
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
