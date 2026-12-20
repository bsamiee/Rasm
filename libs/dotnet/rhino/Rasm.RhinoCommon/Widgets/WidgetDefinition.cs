using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino;
using Rhino.Display;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets;

public sealed record WidgetDefinition<TState>(Func<WidgetState<TState>, Widget> Of) where TState : notnull {
    public Seq<Command<TState>> Commands { get; init; }
    public bool TracksViewport { get; init; }
    public WidgetNeeds Requirements { get; init; }
    public Option<(TimingCurve Leave, Func<TState, TState, Widget> Draw)> Echo { get; init; }
    public Option<Func<WidgetState<TState>, Transform, RhinoViewport, Widget>> Transforming { get; init; }
    public TimeProvider? Clock { get; init; }

    public WidgetDefinition(Seq<Handle<TState>> handles) : this(state => Monoid.combine(handles.Map(handle => handle.In(state)))) { }

    // --- [SHOWING]

    public IO<ShownWidget> Show(WidgetSource<TState> source)
        => source switch {
            WidgetSource<TState>.State state => Shown(state),
            WidgetSource<TState>.Following following => WidgetHost.Follow(this, following),
            WidgetSource<TState>.Each each => WidgetHost.Follow(this, each),
        };

    internal IO<ShownWidget> Shown(WidgetSource<TState>.State source)
        => (from document in IO.lift(() => source.Host.Active)
            from store in Store.Scoped(source.Source, RhinoQuantities.Of(document))
            from shown in Shown(source, document, store)
            select shown).OnMainThread;

    internal IO<ShownWidget> Shown(WidgetSource<TState>.State stated, RhinoDoc document, Store<TState> store)
        => (from started in IO.lift(() => Optional(Clock).Map(static clock => (Clock: clock, Stamp: clock.GetTimestamp())))
            from preparation in Scopes.Acquired(IO.lift(static () => new WidgetPreparation()), static held => IO.lift(held.Dispose).OnMainThread)
            let source = stated with { Together = store.Together }
            from refresh in atomIO(unitIO)
            from pictures in atomIO(Seq<CameraPicture>())
            from readiness in atomIO(HashMap<CameraPicture.FrameKey, bool>())
            from history in IO.lift(static () => new WidgetHistory())
            from drawing in atomIO((Channels: HashMap<Key, object>(), Menus: Widget.Empty.Menus, Pointer: PointerObservation.None))
            from shaping in Scopes.Acquired(IO.lift(static () => new Shaping()))
            from hosting in atomIO(Option<SolvedTheme>.None)
            from window in IO.lift(() => Optional<Eto.Forms.Window>(RhinoEtoApp.MainWindowForDocument(document))).OnMainThread
            let appearance = RhinoAppearance.Solved(document, shaping).Bind(theme => hosting.SwapIO(_ => theme)).Map(unit)
            from themed in RhinoAppearance.Applied(window.Map<Eto.Forms.Control>(static control => control), appearance)
            from tracked in history.Watch(document)
            from refreshed in WidgetHost.Refresh(refresh.ValueIO.Bind(static held => held))
            from transient in atomIO(Widget.Empty)
            from motion in atomIO(Option<Transform>.None)
            from inspection in (from key in source.InspectionKey
                                where key is not Eto.Forms.Keys.None
                                from control in window
                                select Inspect(control, document, key, source)).Traverse(static work => work).As()
            from echoed in Echo.Traverse(echo => Witness(store, transient, document, echo.Leave, echo.Draw)).As()
            from moving in (source.Host is WidgetHost.Overlay overlay && Transforming.IsSome ? overlay.Owner : None)
                .Map(owner => Following(document, owner, motion)).IfNone(unitIO)
            let defined = from prior in drawing.ValueIO
                          from playback in source.Playback
                          let now = playback || started.Map(static held => NodaTime.Duration.FromTimeSpan(held.Clock.GetElapsedTime(held.Stamp)))
                          let animation = new WidgetMotion(playback.IsSome ? default : prior.Channels, now, playback.IsSome)
                          from held in Defined(source, document, store, history, shaping, hosting, animation, preparation, refreshed, motion.Value, transient.Value)
                          from published in drawing.SwapIO(_ => (Channels: held.State.Transitions.Channels, Menus: held.Widget.Menus, Pointer: held.State.PointerObserved))
                          from advanced in when(held.State.Transitions.Moving, refreshed).As()
                          select held
            from hosted in source.Host.Mount(source, document, defined, pictures, readiness, preparation.Sweep, Requirements,
                store.Now.Bind(snapshot => IO.lift(snapshot.Targets.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))))))
            from wired in refresh.SwapIO(_ => hosted.Refreshed)
            from sampled in CameraPicture.Shown(pictures, readiness, document)
            from watched in (HostEvent.Of(store.Changed).Signal()
                    + HostEvent.Of(transient).Signal()
                    + HostEvent.Of(motion).Signal()
                    + DocumentEvents.PropertiesChanged.In(document).Signal()
                    + DocumentEvents.UnitsChanged.In(document).Signal()
                    + DocumentEvents.DimensionStylesChanged.In(document).Signal()
                    + (TracksViewport ? Viewports.Changed(document).Signal() : HostEvent.Empty<Unit>())
                    + RhinoAppearance.Changed
                    + HostEvent.Of(source.Hovered).Distinct(static _ => unit, static hovered => hovered).Signal()
                    + HostEvent.Of(source.Captured).Distinct(static _ => unit, static captured => captured).Signal()
                    + HostEvent.Of(source.Pointer).Choose(at => drawing.Value.Pointer switch {
                        PointerObservation.None => None,
                        PointerObservation.Viewport => Some(at.Map(static point => (point.Viewport, Client: Point2d.Unset))),
                        PointerObservation.Position => Some(at),
                    }).Distinct(static _ => unit, static at => at).Signal()
                    + HostEvent.Of(source.Inspecting).Signal()
                    + HostEvent.Of(source.Theme).Signal()
                    + HostEvent.Of(readiness).Signal()
                    + HostEvent.Of(hosting).Signal()
                    + HostEvent.Of(source.Controls).Signal()
                    + HostEvent.Of(source.Session).Signal())
                .Within(_ => refreshed)
            from drafted in source.Drafted.Traverse(draft => Drafts(draft, store)).As()
            from pointed in TracksViewport || source.Host is WidgetHost.Overlay or WidgetHost.Drawn || source.InspectionKey.IsSome
                ? Pointer.Events.In(document).Within(mouse => Observed(source, mouse) >> (source.Host is WidgetHost.Overlay && mouse.Kind is MouseEventKind.Down
                    ? drawing.Value.Menus.Filter(menu => mouse.Sample.ForAll(at => at.Viewport != menu.View || !menu.Bounds.Contains(at.Client)))
                        .Traverse(static menu => MainLoop.Post(menu.Close.Ran([], Point3d.Unset))).As().Map(unit)
                    : unitIO))
                : unitIO
            from pressed in Answered(document, source.Source, store)
            from published in refreshed
            select hosted.Shown with {
                Pictures = sampled,
                Refreshed = store.Refresh() >> hosted.Refreshed,
                Together = store.Together
            }).OnMainThread;

    private IO<(Widget Widget, WidgetState<TState> State)> Defined(
        WidgetSource<TState>.State source,
        RhinoDoc document,
        Store<TState> store,
        WidgetHistory history,
        Shaping shaping,
        Atom<Option<SolvedTheme>> hosting,
        WidgetMotion transitions,
        WidgetPreparation preparation,
        IO<Unit> refreshed,
        Option<Transform> motion,
        Widget echo)
        => from current in store.Now
           from snapshot in transitions.Keyframed
               ? from targets in source.Source.Read
                 from locked in source.Source.Locked
                 select current with { Targets = targets, Locked = locked, Held = None, Refused = default }
               : IO.pure(current)
           from units in DocumentUnits.Read(document)
           from state in IO.lift(() => new WidgetState<TState>(snapshot, source.Source.Write, document, units,
               source.Theme.Value | hosting.Value, source.Hovered.Value, source.Session.Value, history, shaping) {
               Inspecting = source.Inspecting.Value, Pointer = source.Pointer.Value, Captured = snapshot.Held.Bind(_ => source.Captured.Value), Transitions = transitions,
           })
           from moving in (from transform in motion
                           from draw in Transforming
                           from overlay in source.Host is WidgetHost.Overlay host ? Some(host) : None
                           where !snapshot.Targets.IsEmpty
                           select Moving(document, overlay, viewport => draw(state, transform, viewport)))
               .Traverse(static work => work).As()
           let widget = source.Project(moving.IfNone(() => (snapshot.Targets.IsEmpty ? Widget.Empty : Of(state)) + echo))
           from resolved in preparation.Prepare(widget, units.Tolerances, refreshed)
           select (Pressed(resolved, source.Held), state);

    private static IO<Unit> Observed(WidgetSource<TState>.State source, MouseEvent mouse)
        => mouse.Kind switch {
            MouseEventKind.Leave => source.Pointer.SwapIO(last => last.Filter(point => mouse.Sample.Exists(at => point.Viewport != at.Viewport))).Map(unit),
            MouseEventKind.Move or MouseEventKind.Down or MouseEventKind.Up or MouseEventKind.DoubleClick or MouseEventKind.Enter or MouseEventKind.Hover =>
                source.Pointer.SwapMaybeIO(last => Some(mouse.Sample.Map(static at => (at.Viewport, Client: new Point2d(at.Client.X, at.Client.Y))))
                    .Filter(current => current != last)).Map(unit),
            MouseEventKind.EndMove or MouseEventKind.EndDown or MouseEventKind.EndUp => unitIO,
        };

    private static Widget Pressed(Widget widget, Option<Key> key)
        => (from held in key
            let sheet = WidgetStyleSheet.Base.Combine(widget.StyleSheet)
            select widget with {
                Parts = widget.Parts.Map(part => part.Group.IfNone(part).Keyed != Some(held) ? part : part with {
                    Style = part.Style.Combine(sheet.For(part).States.Find(WidgetStyleState.Pressed).IfNone(WidgetStyle.Empty)) with { Reveal = WidgetReveal.Always },
                }).Strict(),
            }).IfNone(widget);

    // --- [MOTION]

    private static IO<Unit> Inspect(Eto.Forms.Window control, RhinoDoc document, Eto.Forms.Keys key, WidgetSource<TState>.State source) {
        bool InView() => source.ObservedHover.Value.IsSome && Accepts(document);
        bool ModifiersHeld() => Eto.Forms.Keyboard.Modifiers == key && InView();
        HostEvent<bool> pressed = (HostEvent.Of<Eto.Forms.KeyMonitorEventArgs>(handler => control.PreviewKeyDown += handler, handler => control.PreviewKeyDown -= handler)
                + HostEvent.Of<Eto.Forms.KeyMonitorEventArgs>(handler => control.PreviewKeyUp += handler, handler => control.PreviewKeyUp -= handler))
            .Choose(args => args.KeyEventType switch {
                Eto.Forms.KeyEventType.KeyDown when args.KeyData == key && InView() => Some(value: true),
                Eto.Forms.KeyEventType.KeyUp when args.Key == (key & Eto.Forms.Keys.KeyMask) => Some(value: false),
                _ => None,
            });
        HostEvent<bool> hovered = HostEvent.Of(source.ObservedHover).Choose(static hover => Conversions.Present(hover.IsNone, value: false));
        HostEvent<bool> keys = key switch {
            _ when (key & Eto.Forms.Keys.KeyMask) is Eto.Forms.Keys.None => HeldKeys.Changed.Choose(_ => Some(ModifiersHeld()))
                + HostEvent.Of(source.ObservedHover).Choose(_ => Some(ModifiersHeld())),
            _ => pressed + hovered,
        };
        HostEvent<bool> away = (HostEvent.Of<EventArgs>(handler => control.LostFocus += handler, handler => control.LostFocus -= handler).Signal() + HeldKeys.Escaped)
            .Choose(static _ => Some(value: false));
        return (keys + away).Distinct(static _ => unit, static held => held).Within(held => source.Inspecting.SwapIO(_ => held).Map(unit));
    }

    private static IO<Unit> Following(RhinoDoc document, Guid owner, Atom<Option<Transform>> motion)
        => Draws(document).Choose(_ => Some(document.Objects.FindId(owner) is { HasDynamicTransform: true } item && item.GetDynamicTransform(out Transform moved)
                ? moved : Transform.Identity))
            .Distinct(static _ => unit, static frame => frame)
            .PerTurn().Within(frames => motion.SwapIO(_ => frames.Last.Filter(static frame => !frame.IsIdentity)).Map(unit));

    private static HostEvent<DrawEventArgs> Draws(RhinoDoc document)
        => HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PostDrawObjects += handler, static handler => DisplayPipeline.PostDrawObjects -= handler)
            .Choose(args => Conversions.Present(args.Viewport.ParentView?.Document?.RuntimeSerialNumber == document.RuntimeSerialNumber, args));

    private static IO<Widget> Moving(RhinoDoc document, WidgetHost.Overlay host, Func<RhinoViewport, Widget> draw)
        => WidgetHost.Resolve(host, document).Map(views => Monoid.combine(views.Map(view => draw(view.Viewport).In(view.Viewport)))).Bracket();

    private static IO<Unit> Witness(Store<TState> store, Atom<Widget> visible, RhinoDoc document, TimingCurve leave, Func<TState, TState, Widget> draw)
        => from first in store.Now
           from settled in IO.lift(() => Ref(first.Targets.Head))
           from watched in (HostEvent.Of(store.Changed).Choose(static snapshot => Some(Some(snapshot)))
                   + Draws(document).Choose(static _ => Some(Option<Snapshot<TState>>.None)))
               .Within(change => change.Match(
                   Some: snapshot => snapshot.Held.IsSome ? visible.SwapIO(static _ => Widget.Empty).Map(unit)
                       : from before in settled.Exchange(_ => snapshot.Targets.Head)
                         let picture = from prior in before
                                       from current in snapshot.Targets.Head
                                       let drawn = draw(prior, current)
                                       where !drawn.Parts.IsEmpty
                                       select drawn.Styled(new WidgetStyle { Leave = leave })
                         from replaced in visible.SwapMaybeIO(_ => picture)
                         select unit,
                   None: () => visible.SwapMaybeIO(static current => Conversions.Present(!current.Parts.IsEmpty, Widget.Empty)).Map(unit)))
           select watched;

    // --- [DRAFTS]

    private static IO<Unit> Drafts(Func<Option<TState>, IO<Unit>> drafted, Store<TState> store)
        => from drafting in IO.lift(static () => Ref(false))
           from cleared in Scopes.Released(IO.lift(() => drafting.Value).Bind(held => held ? drafted(None) : unitIO))
           from followed in HostEvent.Of(store.Changed).Within(snapshot =>
               from prior in drafting.Exchange(_ => snapshot.Held.IsSome)
               from sent in (prior, snapshot.Held.IsSome) switch {
                   (_, true) => drafted(snapshot.Targets.Head),
                   (true, false) => drafted(None),
                   (false, false) => unitIO,
               }
               select unit)
           select unit;

    // --- [COMMANDS]

    private static unsafe bool Accepts(RhinoDoc document)
        => RhinoDoc.ActiveDoc?.RuntimeSerialNumber == document.RuntimeSerialNumber
            && (!Native.Available || Native.Value<rhino_input_state_flags>(document, state => HostNative.rhino_input_state_read(document.RuntimeSerialNumber, state))
            .ToOption().Exists(static state =>
                (state & (rhino_input_state_flags.overlay_entering | rhino_input_state_flags.in_command | rhino_input_state_flags.prompt_active)) is rhino_input_state_flags.none));

    private IO<Unit> Answered(RhinoDoc document, StateSource<TState> source, Store<TState> store)
        => Commands.IsEmpty
            ? unitIO
            : atomIO(Seq<(Command<TState> Command, Shortcut.Pressed Pending)>()).Bind(armed => HeldKeys.Pressed.Within(key =>
                from held in HeldKeys.Read
                from snapshot in store.Now
                let ready = snapshot.Targets.Head.Filter(_ => snapshot.Held.IsNone && Accepts(document))
                let stroke = Stroked(ready.IsSome ? Commands : [], ready.IsSome ? armed.Value : [], key, HeldKeys.Modifiers(held))
                from kept in armed.SwapIO(_ => stroke.Armed)
                from ran in ready.Map(state => stroke.Fired
                        .Filter(command => command.Shown(state) && command.Ready(state).IsSucc)
                        .Traverse(command => command.Read(new Pressing(source, state)))
                        .As()
                        .Map(static _ => unit))
                    .IfNone(unitIO)
                select ran));

    internal static (Seq<Command<TState>> Fired, Seq<(Command<TState> Command, Shortcut.Pressed Pending)> Armed) Stroked(
        Seq<Command<TState>> commands, Seq<(Command<TState> Command, Shortcut.Pressed Pending)> armed, KeyName key, KeyModifiers modifiers) {
        Seq<(Command<TState> Command, Shortcut Keys)> struck = armed.Filter(row => row.Pending.Struck(key, modifiers))
            .Map(static row => (row.Command, Keys: (Shortcut)row.Pending)) switch {
                { IsEmpty: true } => commands.Choose(command => command.Keys.Filter(keys => keys.Struck(key, modifiers))
                    .Map(keys => (Command: command, Keys: keys))),
                var continued => continued,
            };
        return (struck.Filter(static row => row.Keys is not Shortcut.Pressed { Then.IsSome: true }).Map(static row => row.Command),
            struck.Choose(static row => row.Keys is Shortcut.Pressed { Then: var then } ? then.Map(rest => (row.Command, rest)) : None));
    }

    private sealed record Pressing(StateSource<TState> Source, TState State) : CommandReader<TState, IO<Unit>> {
        public override IO<Unit> Read(Update<TState> change) => Source.Write(new Commit<TState>(change.Name.IfNone(typeof(TState).Name), change.Apply));

        public override IO<Unit> Read(Operation<TState> effect) => IO.lift(effect.Effect(State)).Bind(static run => run);

        public override IO<Unit> Read<T>(Offer<TState, T> offer)
            => offer.Offered(State).Head.Map(item => Source.Write(new Commit<TState>(offer.Name.IfNone(typeof(TState).Name), state => offer.Apply(state, item)))).IfNone(unitIO);
    }
}
