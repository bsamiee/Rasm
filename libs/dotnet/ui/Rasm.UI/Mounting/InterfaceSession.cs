using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Motion;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Mounting;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class InterfaceSession<TState> : IDisposable where TState : notnull {

    // --- [STATE]

    private static readonly Key s_tools = new Key.Named("tools");
    private static readonly Key s_notices = new Key.Named("notices");
    private static readonly Key s_question = new Key.Named("question");
    private static readonly Key s_search = new Key.Named("search");

    private sealed record Held(Mount Mount, SessionState State, Snapshot<TState> Snapshot) {
        internal Seq<(Key Key, Toast Toast)> Toasts { get; init; }
        internal Option<PaneContent> Question { get; init; }
        internal Option<string> Query { get; init; }
    }

    private readonly IPaneHost _host;
    private readonly StateSource<SessionLayout> _layout;
    private readonly Interface<TState> _declared;
    private readonly Messages _messages;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly Option<SynchronizationContext> _context;
    private readonly ITimer _timer;
    private readonly Conduit<SessionState, SessionState> _changes = Conduit.make<SessionState>();
    private readonly Atom<Seq<ForkIO<Unit>>> _following = Atom(Seq<ForkIO<Unit>>());
    private readonly Lock _gate = new();
    private Held _held;

    private InterfaceSession(IPaneHost host, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock, Option<SynchronizationContext> context, Held held) {
        (_host, _layout, _declared, _clock, _context, _held, _epoch) = (host, layout, declared, clock, context, held, clock.GetTimestamp());
        _messages = declared.Messages | Messages.Of(typeof(Mount).Assembly);
        _timer = clock.CreateTimer(_ => Elapsed(), state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    public IO<SessionState> Shown => IO.lift(() => Volatile.Read(ref _held).State);

    public Source<SessionState> Changed => _changes.Source;

    public IO<Mount> Mounted => IO.lift(() => Volatile.Read(ref _held).Mount);

    private NodaTime.Duration Now => _clock.GetElapsedTime(_epoch).ToDuration();

    // --- [LIFETIME]

    public static IO<InterfaceSession<TState>> Open(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        => from checkd in IO.lift(() => declared.Checked)
           from stage in host.Stage
           from appearance in host.Appearance
           from theme in IO.lift(() => checkd.Theme(Theme.Of(appearance)).Solved(appearance))
           from snapshot in store.Now
           from kept in layout.Read
           from context in IO.syncContext
           let session = new InterfaceSession<TState>(host, layout, checkd, clock, context, new Held(
               Mount.Over(stage, theme, host.Shaping),
               new SessionState(kept.Head.IfNone(() => new SessionLayout(checkd.Tools.Head.Map(static tool => (Key)new Key.Named(tool.Name)).IfNone(s_tools)))),
               snapshot))
           from shown in session.Stepped(held => session.Reshown(held, held.State))
           from listened in host.Listen(session.Answered)
           from snapshots in store.Changed.ReduceIO(unit, (_, next) => session.Posted(session.Stepped(held => session.Reshown(held with { Snapshot = next }, held.State))).Map(static _ => Reduced.Continue(unit))).Fork()
           from layouts in layout.Changed.ReduceIO(unit, (_, _) => session.Posted(layout.Read.Bind(read => session.Stepped(held => session.Reshown(held, held.State with { Layout = read.Head.IfNone(held.State.Layout) }))))
               .Map(static _ => Reduced.Continue(unit))).Fork()
           from _ in session._following.SwapIO(_ => Seq(snapshots, layouts))
           select session;

    public void Dispose()
        => ignore((
            from following in _following.ValueIO
            from cancelled in following.MapM(static fork => fork.Cancel)
            from stopped in IO.lift(() => _timer.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan))
            from closed in IO.lift(() => Volatile.Read(ref _held).Mount.Panes.Map(static PaneChange (pane) => new PaneChange.Closed(pane.Pane)))
            from applied in _host.Apply(closed)
            from halted in _host.Run(frames: false)
            from completed in _changes.Complete()
            from released in IO.lift(fun(_timer.Dispose))
            select unit).RunSafe());

    // --- [STEPS]

    public IO<Unit> Show(Func<SessionState, SessionState> change) => Stepped(held => Reshown(held, change(held.State))).Map(static _ => unit);

    public IO<Option<TAnswer>> Ask<TAnswer>(Question<TAnswer> question) where TAnswer : notnull
        => from store in Store<TAnswer>.Open(StateSource.Held(question.Initial))
           let answered = new TaskCompletionSource<Option<TAnswer>>(TaskCreationOptions.RunContinuationsAsynchronously)
           from first in store.Now
           from shown in Stepped(held => Reshown(held with { Question = Some(Questioned(question, first, answered, held.State.Layout)) }, held.State))
           from following in store.Changed.ReduceIO(unit, (_, next) => Posted(Stepped(held => Reshown(held with { Question = Some(Questioned(question, next, answered, held.State.Layout)) }, held.State)))
               .Map(static _ => Reduced.Continue(unit))).Fork()
           from answer in IO.liftAsync(env => answered.Task.WaitAsync(env.Token))
           from cancelled in following.Cancel
           from closed in Stepped(held => Reshown(held with { Question = None }, held.State))
           from disposed in IO.lift(fun(store.Dispose))
           select answer;

    public IO<Unit> Tell(Toast toast)
        => Stepped(held => Reshown(held with { Toasts = held.Toasts.Add((new Key.Ordinal((uint)held.Toasts.Count), toast)) }, held.State)).Map(static _ => unit);

    public IO<SKImage> Picture(float scale, Option<SKImage> behind = default)
        => from mount in Mounted
           from picture in Capture.Image(new SKImageInfo((int)float.Ceiling(mount.Stage.Bounds.Width * scale), (int)float.Ceiling(mount.Stage.Bounds.Height * scale)))
               .Run(new Composition(mount.Stage.Bounds.Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity))) { Behind = behind }, scale)
           select picture;

    private PaneContent Questioned<TAnswer>(Question<TAnswer> question, Snapshot<TAnswer> snapshot, TaskCompletionSource<Option<TAnswer>> answered, SessionLayout layout) where TAnswer : notnull
        => new(s_question, new Place.Modal(), Tier.Modal, new View.Stack(PhysicalAxis.Vertical,
            new View.Text(question.Title) { Role = TypeRole.Title },
            new Form<TAnswer>(snapshot, question.Groups) { Layout = layout, Relaid = Relaid },
            new Strip<TAnswer>(Seq(
                Row<TAnswer>.Run(_messages.Write(_held.Mount.Theme.Host.Format.Culture, "Cancel"), _ => Fin<IO<Unit>>.Succ(IO.lift(() => ignore(answered.TrySetResult(None))))),
                Row<TAnswer>.Run(question.Accept.IfNone(() => _messages.Write(_held.Mount.Theme.Host.Format.Culture, "OK")), state => Fin<IO<Unit>>.Succ(snapshot.Refused.Keys.ToSeq().Head.Match(
                    Some: refused => Show(held => held with { Focused = Some(refused) }),
                    None: () => IO.lift(() => ignore(answered.TrySetResult(Some(state))))))) with { Emphasis = question.Emphasis }), snapshot) { Axis = PhysicalAxis.Horizontal }) {
            Spoken = Accessible.Derived with { Label = question.Title },
        }) {
            Entrance = Some<Entrance>(new Entrance.Fade()),
        };

    private IO<Unit> Relaid(Func<SessionLayout, SessionLayout> change) => _layout.Write(new Commit<SessionLayout>(nameof(SessionLayout), layout => change(layout)));

    // --- [SIGNALS]

    private IO<bool> Answered(HostSignal signal)
        => signal switch {
            HostSignal.Received received => Stepped(held => Untaken(held, received.Event, held.Mount.Receive(received.Pane, received.Event, Now))),
            HostSignal.Staged staged => Stepped(held => Hovered(held, held.Mount.Measured(staged.Stage, held.Mount.Theme, Now))).Map(static _ => false),
            HostSignal.Appeared appeared => from theme in IO.lift(() => _declared.Theme(Theme.Of(appeared.Appearance)).Solved(appeared.Appearance))
                                            from stepped in Stepped(held => Hovered(held, held.Mount.Measured(held.Mount.Stage, theme, Now)))
                                            select false,
            HostSignal.Pointed pointed => Show(held => held with { Spot = pointed.Spot }).Map(static _ => false),
            HostSignal.Ticked ticked => Stepped(held => Hovered(held, held.Mount.Advance(ticked.Target))).Map(static _ => false),
            HostSignal.Closed closed => (closed.Pane == s_tools, closed.Pane == s_question) switch {
                (true, _) => Relaid(static layout => layout with { Panel = PanelState.Collapsed }).Map(static _ => false),
                (false, true) => Stepped(held => Reshown(held with { Question = None }, held.State)).Map(static _ => false),
                (false, false) => IO.pure(false),
            },
            HostSignal.Animating animating => Stepped(held => Hovered(held, held.Mount.Animating(animating.Pane, animating.Nodes, Now))).Map(static _ => false),
        };

    private Fin<(Held Next, Output Output)> Untaken(Held held, InputEvent input, (Mount Next, Output Output) stepped)
        => input switch {
            InputEvent.Pressed pressed when !stepped.Output.Taken => Chorded(held, pressed).Match(
                Some: effect => Hovered(held, (stepped.Next, stepped.Output.Combine(Output.Empty with { Effects = [effect], Taken = true }))),
                None: () => Hovered(held, stepped)),
            InputEvent => Hovered(held, stepped),
        };

    private Option<IO<Unit>> Chorded(Held held, InputEvent.Pressed pressed) {
        Func<Shortcut, bool> struck = shortcut => shortcut is Shortcut.Pressed && shortcut.Key.Equals(pressed.Key) && shortcut.Modifiers == pressed.Modifiers;
        return _declared.Hide.Filter(struck).Map(_ => Show(static state => state with { Hidden = !state.Hidden }))
            | _declared.Search.Filter(struck).Map(_ => Stepped(next => Reshown(next with { Query = Some(string.Empty) }, next.State)).Map(static _ => unit))
            | _declared.Commands.Choose(row => (row.Name.Map(static name => (Key)new Key.Named(name)).Bind(held.State.Layout.Keys.Find) | row.Keys).Filter(struck).Map(_ => row)).Head.Bind(row => Ran(held.Snapshot, row))
            | (pressed.Key is ConsoleKey.Escape) switch {
                true => _declared.Panes.Rev().Find(pane => pane.Open.IsSome && Opened(held.Snapshot, pane)).Bind(static pane => pane.Open)
                    .Map(open => open.Member.In(held.Snapshot).Write(EditPhase.Commit, false)),
                false => None,
            };
    }

    private static Option<IO<Unit>> Ran(Snapshot<TState> snapshot, Row<TState> row)
        => from state in snapshot.Targets.Head
           from effect in row switch {
               Effect<TState> run => run.Run(state).ToOption(),
               Change<TState> change => Some(snapshot.Edited(Property.Of<TState, TState>(static held => held, static (_, written) => written), new Edit<TState>(EditPhase.Commit, change.Apply))),
               Row<TState> => None,
           }
           select effect;

    // --- [PANES]

    private Fin<(Held Next, Output Output)> Reshown(Held held, SessionState state)
        => from shown in held.Mount.Show(Panes(held, state), Now)
           let refocused = (state.Focused == held.State.Focused) switch {
               true => shown,
               false => Refocused(shown, state.Focused),
           }
           select (held with { Mount = refocused.Next, State = state }, refocused.Output);

    private (Mount Next, Output Output) Refocused((Mount Next, Output Output) shown, Option<Key> focused) {
        (Mount Next, Output Output) moved = shown.Next.Focus(focused, Now);
        return (moved.Next, shown.Output.Combine(moved.Output));
    }

    private Seq<PaneContent> Panes(Held held, SessionState state)
        => state.Hidden switch {
            true => [],
            false => Tools(held.Snapshot, state)
                + _declared.Panes.Filter(pane => held.Snapshot.Targets.Head.Exists(pane.Shown) && Opened(held.Snapshot, pane)).Map(pane => new PaneContent(
                    new Key.Named(pane.Name),
                    state.Layout.Moved.Find(new Key.Named(pane.Name)).Bind(at => pane.Place switch {
                        Place.Floating { Movable: true } floating => Some<Place>(floating with { At = at }),
                        Place => None,
                    }).IfNone(pane.Place),
                    pane.Tier.IfNone(Tier.Card),
                    new Form<TState>(held.Snapshot, pane.Groups.IsEmpty ? Group<TState>.Derived : pane.Groups) { Layout = state.Layout, Relaid = Relaid }) {
                    Width = pane.Width,
                    Entrance = pane.Entrance,
                    Captured = pane.Captured,
                })
                + (held.Toasts.IsEmpty switch {
                    true => [],
                    false => Seq(new PaneContent(s_notices, _declared.NoticesAt, Tier.Card,
                        new Notices(held.Toasts, key => Stepped(next => Reshown(next with { Toasts = next.Toasts.Filter(toast => toast.Key != key) }, next.State)).Map(static _ => unit)))),
                })
                + held.Question.ToSeq()
                + held.Query.Map(query => new PaneContent(s_search, new Place.Modal(), Tier.Menu, new Menu<TState>(_declared.Commands, held.Snapshot) {
                    Query = Some(new Bound<string>(s_search, nameof(Interface<TState>.Search), Some(query), edit => Stepped(next => Reshown(next with {
                        Query = (edit.Phase == EditPhase.Cancel) switch {
                            true => None,
                            false => next.Query.Bind(text => edit.Change(text).ToOption()),
                        },
                    }, next.State)).Map(static _ => unit))),
                })).ToSeq(),
        };

    private Seq<PaneContent> Tools(Snapshot<TState> snapshot, SessionState state)
        => (_declared.Tools.IsEmpty, state.Layout.Panel == PanelState.Collapsed) switch {
            (true, _) => [],
            (false, true) => Seq(new PaneContent(s_tools, new Place.Beside(), Tier.Strip, new View.Stack(PhysicalAxis.Vertical,
                new EdgeHandle(Bounded(nameof(SessionLayout.Panel), state.Layout.Panel, static (layout, panel) => layout with { Panel = panel }), Side.Near),
                new Strip<TState>(_declared.Tools.Map(tool => (Row<TState>)(Row<TState>.Run(tool.Name, _ => Fin<IO<Unit>>.Succ(Relaid(layout => layout with { Tool = new Key.Named(tool.Name), Panel = PanelState.Docked })))
                    with { Icon = tool.Icon, Help = tool.Help })), snapshot)))),
            (false, false) => Seq(new PaneContent(s_tools, _declared.ToolsAt, Tier.Panel,
                new ToolPanel<TState>(_declared, snapshot, Bounded(nameof(SessionLayout.Tool), state.Layout.Tool, static (layout, tool) => layout with { Tool = tool })))),
        };

    private Bound<T> Bounded<T>(string name, T value, Func<SessionLayout, T, SessionLayout> written) where T : notnull
        => new(new Key.Named(name), name, Some(value), edit => (edit.Phase == EditPhase.Commit) switch {
            true => Relaid(layout => edit.Change(value).Map(next => written(layout, next)).IfFail(layout)),
            false => unitIO,
        });

    private static bool Opened(Snapshot<TState> snapshot, Pane<TState> pane) => pane.Open.ForAll(open => snapshot.Targets.Head.Bind(open.Member.Read).IfNone(false));

    // --- [RUN]

    private static Fin<(Held Next, Output Output)> Hovered(Held held, (Mount Next, Output Output) stepped)
        => (held with {
            Mount = stepped.Next,
            State = (stepped.Next.Hovered == held.Mount.Hovered) switch {
                true => held.State,
                false => held.State with {
                    Hovered = stepped.Next.Hovered.Bind(static key => key switch {
                        Key.Path { Segments: var segments } => segments.Filter(static segment => segment is Key.Named).Last,
                        Key.Named or Key.Ordinal or Key.Handle => Some(key),
                    }),
                },
            },
        }, stepped.Output);

    private IO<bool> Stepped(Func<Held, Fin<(Held Next, Output Output)>> step)
        => from stepped in IO.lift(() => Locked(step))
           from applied in _host.Apply(stepped.Output.Changes)
           from ran in stepped.Output.Effects.MapM(static effect => effect)
           from framed in _host.Run(stepped.Output.Wake is Wake.Frame)
           from armed in IO.lift(() => _timer.Change(stepped.Output.Wake switch {
               Wake.At at => NodaTime.Duration.Max(at.Due - Now, NodaTime.Duration.Zero).ToTimeSpan(),
               Wake.Frame or Wake.Event => Timeout.InfiniteTimeSpan,
           }, Timeout.InfiniteTimeSpan))
           from posted in _changes.Post(stepped.Next.State)
           select stepped.Output.Taken;

    private Fin<(Held Next, Output Output)> Locked(Func<Held, Fin<(Held Next, Output Output)>> step) {
        lock (_gate) {
            Fin<(Held Next, Output Output)> stepped = step(_held);
            stepped.Iter(held => Volatile.Write(ref _held, held.Next));
            return stepped;
        }
    }

    private IO<Unit> Posted(IO<bool> step)
        => IO.lift(() => _context.Match(
            Some: context => {
                using EnvIO environment = EnvIO.New(token: CancellationToken.None, syncContext: context);
                return ignore(step.Map(static _ => unit).Post().RunSafe(environment));
            },
            None: () => ignore(step.RunSafe())));

    private void Elapsed() => ignore(Posted(Stepped(held => Hovered(held, held.Mount.Advance(Now)))).RunSafe());
}
