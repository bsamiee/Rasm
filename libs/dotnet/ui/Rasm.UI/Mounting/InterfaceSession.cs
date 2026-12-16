using Rasm.Traversals;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Mounting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PanelState {
    public static readonly PanelState Docked = new();
    public static readonly PanelState Undocked = new();
    public static readonly PanelState Collapsed = new();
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
}

public sealed record SessionState(SessionLayout Layout) {
    public bool Hidden { get; init; }
    public Option<Key> Hovered { get; init; }
    public Option<Key> Focused { get; init; }
    public Option<Spot> Spot { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class InterfaceSession {
    public static IO<InterfaceSession<TState>> Open<TState>(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        where TState : notnull => InterfaceSession<TState>.Opened(host, store, layout, declared, clock);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class InterfaceSession<TState> : IDisposable where TState : notnull {

    // --- [STATE]

    private static readonly Key s_tools = new Key.Named("tools");
    private static readonly Key s_notices = new Key.Named("notices");
    private static readonly Key s_question = new Key.Named("question");
    private static readonly Key s_search = new Key.Named("search");
    private static readonly Key s_switches = new Key.Named("switches");
    private static readonly Shortcut s_unbound = new Shortcut.Pressed(ConsoleKey.NoName) { Modifiers = KeyModifiers.None };
    private static readonly Seq<(Key Key, Seq<Key> Segments)> s_properties = Property.Derived<TState>().Map(static property => (property.Key, new Key.Path([property.Key]).Segments)).Filter(static property => !property.Segments.IsEmpty).Strict();

    private sealed record Held(Mount Mount, SessionState State, Snapshot<TState> Snapshot) {
        internal Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Toasts { get; init; }
        internal uint Told { get; init; }
        internal Option<(PaneContent Pane, IO<Unit> Dismissed)> Question { get; init; }
        internal Option<(string Query, Seq<Row<TState>> Rows)> Search { get; init; }
        internal bool Typing { get; init; }
        internal HashMap<KeyName, (KeyModifiers Modifiers, IO<Unit> Released)> Holding { get; init; }
        internal Option<(Shortcut.Pressed Next, Binding Binding, NodaTime.Duration Due)> Pending { get; init; }
        internal HashMap<Seq<Key>, Well> Wells { get; init; }
        internal HashMap<object, Fin<ImageSource>> Answers { get; init; }
        internal Func<ItemPicture.Live, Option<Fin<ImageSource>>> Pictured { get; init; } = static _ => None;
    }

    private sealed record Binding(Shortcut Keys, Func<Held, Fin<(Held Next, Output Output)>> Struck) {
        internal Option<IO<Unit>> Released { get; init; }
    }

    private sealed record Well(ItemPicture.Live Picture, SKSizeI Size, Option<SKRect> Seen) {
        internal Option<(object Identity, SKSizeI Size, Fin<ImageSource> Image)> Shown { get; init; }
        internal Option<EnvIO> Lease { get; init; }

        internal bool Current => Shown.Exists(shown => shown.Size == Size && shown.Identity.Equals(Picture.Identity));

        internal Well Laid(ItemPicture.Live picture, SKSizeI size, Option<SKRect> seen)
            => (seen.IsSome && size == Size && picture.Identity.Equals(Picture.Identity)) switch {
                true => this with { Picture = picture, Seen = seen },
                false => new Well(picture, size, seen) { Shown = Shown },
            };
    }

    private readonly IPaneHost _host;
    private readonly StateSource<SessionLayout> _layout;
    private readonly Interface<TState> _declared;
    private readonly Messages _messages;
    private readonly TimeProvider _clock;
    private readonly long _epoch;
    private readonly Option<SynchronizationContext> _context;
    private readonly ITimer _timer;
    private readonly Conduit<SessionState, SessionState> _changes = Conduit.make(Buffer<SessionState>.Newest(1));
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

    internal static IO<InterfaceSession<TState>> Opened(IPaneHost host, Store<TState> store, StateSource<SessionLayout> layout, Interface<TState> declared, TimeProvider clock)
        => from checkd in IO.lift(() => declared.Checked)
           from stage in host.Stage
           from appearance in host.Appearance
           from theme in Solved(checkd, appearance, None)
           from snapshot in store.Now
           from kept in layout.Read
           from context in IO.syncContext
           let session = new InterfaceSession<TState>(host, layout, checkd, clock, context, new Held(
               Mount.Over(stage, theme, appearance.Shaping),
               new SessionState(kept.Head.IfNone(() => new SessionLayout(checkd.Tools.Head.Map(static tool => tool.Key).IfNone(s_tools)))),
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
            from held in IO.lift(() => Volatile.Read(ref _held))
            from released in (held.Question.Map(static question => question.Dismissed).ToSeq() + toSeq(held.Holding.Values).Map(static holding => holding.Released)).MapM(static effect => effect)
            from ended in toSeq(held.Wells.Values).Choose(static well => well.Lease).MapM(static lease => IO.lift(() => lease.Source.Cancel()))
            from applied in _host.Apply(held.Mount.Panes.Map(static PaneChange (pane) => new PaneChange.Closed(pane.Pane)))
            from halted in _host.Run(frames: false)
            from completed in _changes.Complete()
            from disposed in IO.lift(fun(_timer.Dispose))
            select unit).RunSafe());

    // --- [STEPS]

    public IO<Unit> Show(Func<SessionState, SessionState> change) => Stepped(held => Reshown(held, change(held.State))).Map(static _ => unit);

    public IO<Option<TAnswer>> Ask<TAnswer>(Question<TAnswer> question) where TAnswer : notnull
        => from mount in Mounted
           from store in Store.Open(StateSource.Held(question.Initial), mount.Theme.Host.Format)
           let answered = new TaskCompletionSource<Option<TAnswer>>(TaskCreationOptions.RunContinuationsAsynchronously)
           from first in store.Now
           from shown in Stepped(held => Reshown(held with { Question = Some(Questioned(question, first, answered, held)) }, held.State))
           from following in store.Changed.ReduceIO(unit, (_, next) => Posted(Stepped(held => Reshown(held with { Question = Some(Questioned(question, next, answered, held)) }, held.State)))
               .Map(static _ => Reduced.Continue(unit))).Fork()
           from answer in IO.liftAsync(env => answered.Task.WaitAsync(env.Token))
           from cancelled in following.Cancel
           from closed in Stepped(held => Reshown(held with { Question = None }, held.State))
           from disposed in IO.lift(fun(store.Dispose))
           select answer;

    public IO<Unit> Tell(Toast toast)
        => Stepped(held => Reshown(held with { Toasts = held.Toasts.Add((new Key.Ordinal(held.Told), toast, toast.Lifetime(held.Mount.Waits))), Told = held.Told + 1 }, held.State)).Map(static _ => unit);

    public IO<SKImage> Picture(Option<Key> region, float scale, Option<SKImage> behind = default)
        => from appearance in _host.Appearance
           from theme in Solved(_declared, appearance, MotionLevel.None)
           from mount in Mounted
           let still = mount.Measured(mount.Stage, theme, Now).Next
           let window = still.Stage.Detached(region)
           let area = region.Bind(key => still.Stage.Regions.Find(held => held.Key == key)).Map(static held => held.Frame).IfNone(still.Stage.Bounds)
           from picture in Capture.Image(new SKImageInfo(0, 0)).Run(new Composition(area.Size, still.Panes
                   .Filter(pane => still.Stage.Detached(pane.Region) == window && pane.Frame.IntersectsWith(area))
                   .Map(pane => (pane.Painting, SKRect.Create(pane.Frame.Location - area.Location, pane.Frame.Size), pane.Opacity))) { Behind = behind }, scale)
           select picture;

    private static IO<SolvedTheme> Solved(Interface<TState> declared, HostAppearance appearance, Option<MotionLevel> motion)
        => IO.lift(() => motion.Fold(declared.Theme(Theme.Of(appearance)), static (theme, level) => theme with { Motion = level }).Solved(appearance));

    private (PaneContent Pane, IO<Unit> Dismissed) Questioned<TAnswer>(Question<TAnswer> question, Snapshot<TAnswer> snapshot, TaskCompletionSource<Option<TAnswer>> answered, Held held) where TAnswer : notnull {
        IO<Unit> dismissed = IO.lift(() => ignore(answered.TrySetResult(None)));
        return (new PaneContent(s_question, new Place.Modal(), Tier.Modal, new View.Flex(PhysicalAxis.Vertical,
            new View.Text(question.Title) { Role = TypeRole.Title },
            new Form<TAnswer>(snapshot, question.Groups) { Layout = held.State.Layout, Relaid = Relaid, Pictures = held.Pictured },
            new Strip<TAnswer>(Seq<Row<TAnswer>>(
                Row.Run<TAnswer>(_messages.Write(held.Mount.Theme.Host.Format.Culture, "Cancel"), _ => dismissed),
                Row.Run<TAnswer>(question.Accept.IfNone(() => _messages.Write(held.Mount.Theme.Host.Format.Culture, "OK")), state => snapshot.Refused.Keys.ToSeq().Head.Match(
                    Some: refused => Show(shown => shown with { Focused = Some(refused) }),
                    None: () => IO.lift(() => ignore(answered.TrySetResult(Some(state)))))) with { Emphasis = question.Emphasis }), snapshot) { Axis = PhysicalAxis.Horizontal }) {
            Spoken = Accessible.Derived with { Label = question.Title },
        }) {
            Entrance = Some<Entrance>(new Entrance.Fade()),
        }, dismissed);
    }

    private IO<Unit> Relaid(Func<SessionLayout, SessionLayout> change) => _layout.Write(new Commit<SessionLayout>(nameof(SessionLayout), layout => change(layout)));

    // --- [SIGNALS]

    private IO<bool> Answered(HostSignal signal)
        => signal switch {
            HostSignal.Received received => Stepped(held => Untaken(held, received.Event, held.Mount.Receive(received.Pane, received.Event, Now))),
            HostSignal.Staged staged => Stepped(held =>
                from settled in Settled(held, held.Mount.Measured(staged.Stage, held.Mount.Theme, Now))
                let released = Unheld(settled.Next, (_, _) => staged.Stage.Activity != Activity.Active)
                select (released.Next, settled.Output.Combine(released.Output))).Map(static _ => false),
            HostSignal.Appeared appeared => from theme in Solved(_declared, appeared.Appearance, None)
                                            from stepped in Stepped(held => Settled(held, held.Mount.Measured(held.Mount.Stage, theme, Now)))
                                            select false,
            HostSignal.Pointed pointed => Show(state => state with { Spot = pointed.Spot }).Map(static _ => false),
            HostSignal.Ticked ticked => Stepped(held => Settled(held, held.Mount.Advance(ticked.Target))).Map(static _ => false),
            HostSignal.Closed closed => Stepped(held => (closed.Pane == s_tools, closed.Pane == s_question, closed.Pane == s_search) switch {
                (true, _, _) when _declared.Collapses => Ran(held, Relaid(static layout => layout with { Panel = PanelState.Collapsed })),
                (true, _, _) => Ran(held, Relaid(identity)),
                (false, true, _) => held.Question.Map(question => Ran(held, question.Dismissed)).IfNone(() => Unchanged(held)),
                (false, false, true) => Reshown(held with { Search = None }, held.State),
                (false, false, false) => Unchanged(held),
            }).Map(static _ => false),
            HostSignal.Animating animating => Stepped(held => Settled(held, held.Mount.Animating(animating.Pane, animating.Nodes, Now))).Map(static _ => false),
        };

    // --- [KEYS]

    private Fin<(Held Next, Output Output)> Untaken(Held held, InputEvent input, (Mount Next, Output Output) stepped)
        => from settled in Settled(held, stepped)
           let released = Unheld(settled.Next, (_, modifiers) => modifiers != input.Modifiers)
           from answered in (input, stepped.Output.Taken) switch {
               (InputEvent.Pressed pressed, false) => Chorded(released.Next, pressed).IfNone(() => Unchanged(released.Next)),
               (InputEvent.Released lifted, false) => released.Next.Holding.Find(Shortcut.Canonical(lifted.Key))
                   .Map(holding => Ran(released.Next with { Holding = released.Next.Holding.Remove(Shortcut.Canonical(lifted.Key)) }, holding.Released))
                   .IfNone(() => Unchanged(released.Next)),
               (InputEvent.Pressed or InputEvent.Released, true)
                   or (InputEvent.Pointer or InputEvent.Hover or InputEvent.Scroll or InputEvent.Magnify or InputEvent.Rotate or InputEvent.Composed or InputEvent.Inserted
                       or InputEvent.Unfocused or InputEvent.Drop or InputEvent.Perform or InputEvent.Pasted or InputEvent.Picked, _) => Unchanged(released.Next),
           }
           select (answered.Next, settled.Output.Combine(released.Output).Combine(answered.Output));

    private Option<Fin<(Held Next, Output Output)>> Chorded(Held held, InputEvent.Pressed pressed)
        => (held.Pending.Filter(pending => pending.Due >= Now && pending.Next.Struck(pressed.Key, pressed.Modifiers)).Map(pending => pending.Binding.Struck(held with { Pending = None }))
            || Bindings(held, keys => (!held.Typing || !keys.Rests) && keys.Struck(pressed.Key, pressed.Modifiers)).Head
                .Map(binding => binding.Keys switch {
                    Shortcut.Pressed { Then: var then } => then.Match(
                        Some: next => Unchanged(held with { Pending = Some((next, binding, Now + held.Mount.Waits.Chord)) }),
                        None: () => binding.Struck(held with { Pending = None })),
                    Shortcut.Held => binding.Struck(held with {
                        Pending = None,
                        Holding = binding.Released.Fold(held.Holding, (holding, released) => holding.AddOrUpdate(Shortcut.Canonical(pressed.Key), (pressed.Modifiers, released))),
                    }),
                })
            || (pressed.Key is ConsoleKey.Escape, held.Search.IsSome, held.Question) switch {
                (false, _, _) => None,
                (true, true, _) => Some(Reshown(held with { Search = None }, held.State)),
                (true, false, { IsSome: true } question) => question.Map(open => Ran(held, open.Dismissed)),
                (true, false, _) => _declared.Panes.Rev().Find(pane => pane.Open.IsSome && Opened(held.Snapshot, pane)).Bind(static pane => pane.Open)
                    .Map(open => Ran(held, open.Member.In(held.Snapshot).Write(EditPhase.Commit, value: false))),
            })
            .Map(static struck => struck.Map(static done => (done.Next, done.Output with { Taken = true })));

    private Seq<Binding> Bindings(Held held, Func<Shortcut, bool> struck)
        => _declared.Hide.Filter(struck).Map(keys => new Binding(keys, next => Reshown(next, next.State with { Hidden = !next.State.Hidden }))).ToSeq()
            + _declared.Search.Filter(struck).Map(keys => new Binding(keys, next => Searched(next, _declared.Rows))).ToSeq()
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
                    Shortcut.Held => Some(new Binding(keys, next => Ran(next, bound.Write(EditPhase.Commit, value: true))) { Released = Some(bound.Write(EditPhase.Commit, value: false)) }),
                    Shortcut.Pressed => Some(new Binding(keys, next => Ran(next, bound.Write(EditPhase.Commit, !bound.Value.IfNone(noneValue: false))))),
                },
            },
            Group<TState> group => Some(new Binding(keys, next => Searched(next, group.Rows))),
            Field<TState> or Display<TState> => None,
        };

    private static (Held Next, Output Output) Unheld(Held held, Func<KeyName, KeyModifiers, bool> ends)
        => (held with { Holding = held.Holding.Filter((key, holding) => !ends(key, holding.Modifiers)) },
            Output.Empty with { Effects = toSeq(held.Holding.Filter((key, holding) => ends(key, holding.Modifiers)).Values).Map(static holding => holding.Released) });

    private static Fin<(Held Next, Output Output)> Ran(Held held, IO<Unit> effect) => (held, Output.Empty with { Effects = [effect], Taken = true });

    private static Fin<(Held Next, Output Output)> Unchanged(Held held) => (held, Output.Empty);

    // --- [PANES]

    private Fin<(Held Next, Output Output)> Reshown(Held held, SessionState state)
        => from shown in held.Mount.Show(Panes(held, state), Now)
           let focused = (state.Focused == held.State.Focused) switch {
               true => (shown.Next, Output: Output.Empty),
               false => shown.Next.Focus(state.Focused, Now),
           }
           select (held with { Mount = focused.Next, State = state }, shown.Output.Combine(focused.Output));

    private Fin<(Held Next, Output Output)> Searched(Held held, Seq<Row<TState>> rows) => Reshown(held with { Search = Some(("", rows)) }, held.State);

    private Seq<PaneContent> Panes(Held held, SessionState state) {
        Held shown = held with { Snapshot = Refusing(held) };
        return state.Hidden switch {
            true => [],
            false => Received(shown.Snapshot, Tools(shown, state.Layout)
                + _declared.Panes.Filter(pane => shown.Snapshot.Targets.Head.Exists(pane.Shown) && Opened(shown.Snapshot, pane) && _declared.Shows(pane, shown.Snapshot, state.Layout.Tool)).Map(pane => Kept(new PaneContent(
                    new Key.Named(pane.Name),
                    pane.Place,
                    pane.Tier.IfNone(Tier.Card),
                    new Form<TState>(shown.Snapshot, Interface<TState>.Grouped(pane.Groups)) { Layout = state.Layout, Relaid = Relaid, Arrangement = pane.Arrangement, Pictures = shown.Pictured }) {
                    Width = pane.Width,
                    Entrance = pane.Entrance,
                    Captured = pane.Captured,
                }, state.Layout))
                + held.Toasts.IsEmpty switch {
                    true => [],
                    false => Seq(new PaneContent(s_notices, _declared.NoticesAt, Tier.Card,
                        new Notices(held.Toasts, key => Stepped(next => Reshown(next with { Toasts = next.Toasts.Filter(toast => toast.Key != key) }, next.State)).Map(static _ => unit)))),
                }
                + held.Question.Map(static question => question.Pane).ToSeq()
                + held.Search.Map(search => new PaneContent(s_search, new Place.Modal(), Tier.Menu, new Menu<TState>(Closing(search.Rows), Closing(shown.Snapshot, search.Rows)) {
                    Query = Some(new Bound<string>(s_search, nameof(Interface<>.Search), Some(search.Query), edit => Stepped(next => Reshown(next with {
                        Search = (edit.Phase == EditPhase.Cancel) switch {
                            true => None,
                            false => next.Search.Map(open => edit.Change(open.Query).Map(query => open with { Query = query }).IfFail(open)),
                        },
                    }, next.State)).Map(static _ => unit)) { Settable = true }),
                    Preview = key => Recording(state.Layout, search.Rows, key),
                })).ToSeq()),
        };
    }

    private Snapshot<TState> Refusing(Held held)
        => held.Snapshot with {
            Refused = held.Snapshot.Refused.AddOrUpdateRange(_declared.Panes.Choose(pane =>
                from open in pane.Open
                from unfit in held.Mount.Laid.Unfit.Find(new Key.Named(pane.Name))
                select (open.Property.Key, unfit))),
        };

    private Seq<PaneContent> Tools(Held shown, SessionLayout layout)
        => (_declared.Tools.IsEmpty, _declared.Collapses ? layout.Panel : PanelState.Docked) switch {
            (true, _) => Switching(shown.Snapshot, layout.Tool),
            (false, var panel) => panel.Switch(
                (Session: this, Shown: shown, Layout: layout),
                docked: static held => Seq(new PaneContent(s_tools, held.Session._declared.ToolsAt, Tier.Panel, held.Session.Paneled(held.Shown, held.Layout)))
                    + held.Session.Switching(held.Shown.Snapshot, held.Layout.Tool),
                undocked: static held => Seq(held.Session.Kept(new PaneContent(s_tools, new Place.Floating(UnitPoint.Center) { Movable = true }, Tier.Panel, held.Session.Paneled(held.Shown, held.Layout)), held.Layout))
                    + held.Session.Switching(held.Shown.Snapshot, held.Layout.Tool),
                collapsed: static held => Seq(new PaneContent(s_tools, new Place.Beside(), Tier.Strip, new View.Flex(PhysicalAxis.Vertical,
                    new EdgeHandle(held.Session.Bounded(new Key.Named(nameof(SessionLayout.Panel)), held.Layout.Panel, static (next, panel) => next with { Panel = panel }), Side.Near),
                    new Strip<TState>(held.Session._declared.Shown(held.Shown.Snapshot).Map(tool => (Row<TState>)(Row.Run<TState>(tool.Name, _ =>
                            held.Session.Relaid(next => next with { Tool = tool.Key, Panel = PanelState.Docked })) with { Icon = tool.Icon, Help = tool.Help }))
                        + held.Session.Switches(held.Shown.Snapshot, held.Layout.Tool), held.Shown.Snapshot))))),
        };

    private Seq<PaneContent> Switching(Snapshot<TState> snapshot, Key tool)
        => Switches(snapshot, tool) switch {
            { IsEmpty: true } => [],
            var switches => [new PaneContent(s_switches, new Place.Beside(), Tier.Strip, new Strip<TState>(switches, snapshot))],
        };

    private Seq<Row<TState>> Switches(Snapshot<TState> snapshot, Key tool)
        => _declared.Panes.Filter(pane => snapshot.Targets.Head.Exists(pane.Shown) && _declared.Shows(pane, snapshot, tool))
            .Choose(static pane => pane.Open.Map(Row<TState> (open) => open with { Name = pane.Name }));

    private Seq<PaneContent> Received(Snapshot<TState> snapshot, Seq<PaneContent> contents)
        => _declared.Dropped
            .Map(dropped => Drop.Of<Transfer.Files>((files, _, _) => Strip<TState>.Ran(new Operation<TState>(state => dropped(state, files.Entries)), snapshot)
                .Bind(static run => run.ToFin(Fault.Of(UIReason.Missing, typeof(TState))))))
            .Fold(contents, static (held, drop) => held.Map(content => content with { Content = content.Content with { Behavior = content.Content.Behavior with { Drop = drop } } }));

    private ToolPanel<TState> Paneled(Held shown, SessionLayout layout) {
        Key query = new Key.Named(nameof(SessionLayout.Queries)).Under(layout.Tool);
        return new(_declared, shown.Snapshot, Bounded(new Key.Named(nameof(SessionLayout.Tool)), layout.Tool, static (next, tool) => next with { Tool = tool })) {
            Query = Some(new Bound<string>(query, nameof(SessionLayout.Queries), layout.Queries.Find(query),
                edit => IO.lift(() => edit.From(layout.Queries.Find(query))).Bind(text => Relaid(next => next with { Queries = next.Queries.AddOrUpdate(query, text) }))) {
                Settable = true,
            }),
            Layout = Some(Bounded(new Key.Named(nameof(SessionState.Layout)), layout, static (_, next) => next)),
            Pictures = shown.Pictured,
        };
    }

    private PaneContent Kept(PaneContent content, SessionLayout layout)
        => content.Place switch {
            Place.Floating { Movable: true } floating => content with {
                Place = layout.Moved.Find(content.Pane).Map(at => (Place)(floating with { At = at })).IfNone(floating),
                Width = layout.Sized.Find(content.Pane).Map(static width => (Sizing)new Sizing.Fixed(new Metric.Points(width))).IfNone(content.Width),
                Relaid = Relaid,
            },
            Place.Floating or Place.Panel or Place.Beside or Place.Pointer or Place.Modal => content,
        };

    private Bound<T> Bounded<T>(Key key, T value, Func<SessionLayout, T, SessionLayout> written) where T : notnull
        => new(key, key.Identifier, Some(value), edit => (edit.Phase == EditPhase.Commit) switch {
            true => Relaid(layout => edit.Change(value).Map(next => written(layout, next)).IfFail(layout)),
            false => unitIO,
        }) {
            Settable = true,
        };

    private Option<View> Recording(SessionLayout layout, Seq<Row<TState>> rows, Key key)
        => from row in Interface<TState>.Within(rows).Find(row => row is Command<TState> && row.Key == key)
           let chord = layout.Keys.Find(key) | row.Keys
           select (View)new ShortcutField(Bounded(key, chord.IfNone(s_unbound), (next, recorded) => next with { Keys = next.Keys.AddOrUpdate(key, recorded) }) with {
               Name = row.Name.IfNone(key.Identifier),
               Value = chord,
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
        => rows.Map(row => (TRow)(((Row<TState>)row) switch {
            Operation<TState> operation => operation with { Effect = state => operation.Effect(state).Map(run => run.Bind(_ => Unsearched)) },
            Group<TState> group => group with { Rows = Closing(group.Rows), Actions = Closing(group.Actions) },
            Field<TState> or Command<TState> or Display<TState> => (Row<TState>)row,
        }));

    private static bool Opened(Snapshot<TState> snapshot, Pane<TState> pane) => pane.Open.ForAll(open => snapshot.Targets.Head.Bind(open.Member.Read).IfNone(noneValue: false));

    // --- [RUN]

    private static Fin<(Held Next, Output Output)> Settled(Held held, (Mount Next, Output Output) stepped)
        => (held with {
            Mount = stepped.Next,
            Typing = toSeq(stepped.Output.Changes.OfType<PaneChange.Entering>()).Last.Map(static entering => entering.Session.IsSome).IfNone(held.Typing),
            State = (stepped.Next.Hovered == held.Mount.Hovered) switch {
                true => held.State,
                false => held.State with {
                    Hovered = stepped.Next.Hovered.Map(static key => new Key.Path([key]).Segments).Bind(static path =>
                        toSeq(s_properties.Filter(property => path.Window(property.Segments.Count).Any(run => run.SequenceEqual(property.Segments))).MaxItemsBy(static property => property.Segments.Count))
                            .Head.Map(static property => property.Key)),
                },
            },
        }, stepped.Output);

    private IO<bool> Stepped(Func<Held, Fin<(Held Next, Output Output)>> step)
        => from stepped in IO.lift(() => Locked(held => step(held).Bind(next => Refreshed(held, next))))
           from applied in _host.Apply(stepped.Output.Changes)
           from lifted in stepped.Output.Lifted.MapM(static lift => lift)
           from carried in _host.Apply(lifted)
           from ran in stepped.Output.Effects.MapM(static effect => effect)
           from framed in _host.Run(stepped.Output.Wake is Wake.Frame)
           from armed in IO.lift(() => _timer.Change(stepped.Output.Wake switch {
               Wake.At at => NodaTime.Duration.Max(at.Due - Now, NodaTime.Duration.Zero).ToTimeSpan(),
               Wake.Frame or Wake.Event => Timeout.InfiniteTimeSpan,
           }, Timeout.InfiniteTimeSpan))
           from posted in (stepped.Prior == stepped.Next.State) switch {
               true => unitIO,
               false => _changes.Post(stepped.Next.State),
           }
           select stepped.Output.Taken;

    private Fin<(Held Next, Output Output)> Refreshed(Held prior, (Held Next, Output Output) stepped) {
        (Held leased, Seq<IO<Unit>> effects) = Leased(stepped.Next);
        Output output = stepped.Output.Combine(Output.Empty with { Effects = effects });
        return (leased.Answers == stepped.Next.Answers && toHashSet(leased.Mount.Laid.Unfit.Keys) == toHashSet(prior.Mount.Laid.Unfit.Keys)) switch {
            true => (leased, output),
            false => from shown in Reshown(leased, leased.State)
                     let again = Leased(shown.Next)
                     select (again.Next, output.Combine(shown.Output).Combine(Output.Empty with { Effects = again.Effects })),
        };
    }

    private (Held Next, Seq<IO<Unit>> Effects) Leased(Held held) {
        HashMap<Seq<Key>, Well> laid = HashMap<Seq<Key>, Well>().TryAddRange(held.Mount.Laid.Pictured.Map(at =>
            (at.Path, held.Wells.Find(at.Path).Map(well => well.Laid(at.Picture, at.Size, at.Seen)).IfNone(() => new Well(at.Picture, at.Size, at.Seen)))));
        HashMap<(object Identity, SKSizeI Size), Fin<ImageSource>> done = HashMap<(object Identity, SKSizeI Size), Fin<ImageSource>>()
            .TryAddRange((toSeq(held.Wells.Values) + toSeq(laid.Values)).Choose(static well => well.Shown).Map(static shown => ((shown.Identity, shown.Size), shown.Image)));
        HashMap<Seq<Key>, Well> shared = laid.Map(well => done.Find((well.Picture.Identity, well.Size)).Filter(_ => !well.Current)
            .Map(image => well with { Shown = Some((well.Picture.Identity, well.Size, image)), Lease = None })
            .IfNone(well));
        Seq<EnvIO> ended = toSeq(held.Wells.Values).Choose(static well => well.Lease).Filter(lease => !shared.Exists((_, well) => well.Lease.Exists(kept => ReferenceEquals(kept, lease))));
        Option<(Seq<Key> Path, Well Well, EnvIO Lease)> started = toSeq(toSeq(shared.AsIterable())
                .Filter(static entry => entry.Value.Seen.IsSome && !entry.Value.Current)
                .OrderBy(static entry => entry.Value.Shown.IsSome)
                .ThenBy(static entry => entry.Value.Seen.Map(static seen => seen.Top).IfNone(0f))
                .ThenBy(static entry => entry.Value.Seen.Map(static seen => seen.Left).IfNone(0f)))
            .Head
            .Filter(_ => !shared.Exists(static (_, well) => well.Lease.IsSome))
            .Map(entry => (entry.Key, entry.Value, _context.Match(Some: static context => EnvIO.New(syncContext: context), None: static () => EnvIO.New())));
        HashMap<Seq<Key>, Well> wells = started.Map(lease => shared.SetItem(lease.Path, lease.Well with { Lease = Some(lease.Lease) })).IfNone(shared);
        HashMap<object, Fin<ImageSource>> answers = HashMap<object, Fin<ImageSource>>()
            .TryAddRange(toSeq(wells.Values.OrderByDescending(static well => well.Current)).Choose(static well => well.Shown.Map(shown => (well.Picture.Identity, shown.Image))));
        return (held with {
                Wells = wells,
                Answers = answers,
                Pictured = (answers == held.Answers) switch {
                    true => held.Pictured,
                    false => live => answers.Find(live.Identity),
                },
            },
            ended.Map(static lease => IO.lift(() => lease.Source.Cancel())) + started.Map(lease => Started(lease.Path, lease.Well, lease.Lease)).ToSeq());
    }

    private IO<Unit> Started(Seq<Key> path, Well well, EnvIO lease)
        => IO.liftVAsync(_ => well.Picture.Render(well.Size)
                .Map(static image => Fin.Succ<ImageSource>(new ImageSource.Still(image)))
                .Catch(static error => IO.pure(Fin.Fail<ImageSource>(error))).As()
                .Bind(shown => Stepped(next => Landed(next, path, lease, shown)))
                .Post()
                .RunAsync(lease))
            .Finally(IO.lift(fun(lease.Dispose)))
            .Fork()
            .Map(static _ => unit);

    private static Fin<(Held Next, Output Output)> Landed(Held held, Seq<Key> path, EnvIO lease, Fin<ImageSource> image)
        => (held.Wells.Find(path).Filter(well => well.Lease.Exists(kept => ReferenceEquals(kept, lease)))
            .Map(well => held with { Wells = held.Wells.SetItem(path, well with { Shown = Some((well.Picture.Identity, well.Size, image)), Lease = None }) })
            .IfNone(held), Output.Empty);

    private Fin<(SessionState Prior, Held Next, Output Output)> Locked(Func<Held, Fin<(Held Next, Output Output)>> step) {
        lock (_gate) {
            Held prior = _held;
            Fin<(Held Next, Output Output)> stepped = step(prior);
            stepped.Iter(held => Volatile.Write(ref _held, held.Next));
            return stepped.Map(held => (prior.State, held.Next, held.Output));
        }
    }

    private IO<Unit> Posted(IO<bool> step)
        => IO.lift(() => _context.Match(
            Some: context => {
                using EnvIO environment = EnvIO.New(token: CancellationToken.None, syncContext: context);
                return ignore(step.Map(static _ => unit).Post().RunSafe(environment));
            },
            None: () => ignore(step.RunSafe())));

    private void Elapsed() => ignore(Posted(Stepped(held => Settled(held, held.Mount.Advance(Now)))).RunSafe());
}
