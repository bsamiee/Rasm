using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Display.Drawing;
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
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.Display;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WidgetDefinition<TState>(Func<WidgetState<TState>, Widget> Of) where TState : notnull {
    private sealed record AdoptedState(
        HashMap<Key, object> Channels,
        Seq<(Guid View, SKRect Bounds, SKRect Trigger, StateEdit Close)> Menus,
        HashMap<Guid, (int Count, ulong Epoch)> MenuEpochs,
        ulong NextEpoch,
        PointerObservation Pointer,
        Widget Echo) {
        internal AdoptedState Next(Widget widget, WidgetState<TState> state) {
            (HashMap<Guid, (int Count, ulong Epoch)> epochs, ulong next) = toSeq(widget.Menus.CountBy(static menu => menu.View))
                .Fold((Epochs: HashMap<Guid, (int Count, ulong Epoch)>(), Next: NextEpoch), (acc, row) => MenuEpochs.Find(row.Key)
                    .Filter(held => held.Count == row.Value)
                    .Match(
                        Some: existing => (acc.Epochs.Add(row.Key, existing), acc.Next),
                        None: () => (acc.Epochs.Add(row.Key, (row.Value, unchecked(acc.Next + 1ul))), unchecked(acc.Next + 1ul))));
            return new(state.Transitions.Channels, widget.Menus, epochs, next, state.PointerObserved, widget.AwaitingSamples ? Widget.Empty : state.Echo);
        }

        internal Option<(ulong Epoch, (Guid View, SKRect Bounds, SKRect Trigger, StateEdit Close) Menu)> TopMenu(Guid viewport)
            => from menu in Menus.Filter(held => held.View == viewport).Last
               from state in MenuEpochs.Find(viewport)
               select (state.Epoch, menu);
    }

    private static readonly AdoptedState s_empty = new(default, [], default, 0ul, PointerObservation.None, Widget.Empty);

    public Seq<Command<TState>> Commands { get; init; }
    public Option<Func<WidgetState<TState>, ViewportRef, Widget>> InViewport { get; init; }
    public bool TracksViewport { get; init; }
    public Option<(TimingCurve Leave, Func<TState, TState, Widget> Draw)> Echo { get; init; }
    public Option<Func<WidgetState<TState>, Transform, RhinoViewport, Widget>> Transforming { get; init; }
    public TimeProvider? Clock { get; init; }

    public WidgetDefinition(Seq<Handle<TState>> handles) : this(state => Monoid.combine(handles.Map(handle => handle.In(state)))) { }

    // --- [SHOWING]

    public IO<ShownWidget> Show(RhinoDoc doc, StateSource<TState> state)
        => Shown(new WidgetSource<TState>.State(state, new WidgetHost.Overlay { Document = Some(doc) }));

    public IO<ShownWidget> Show(WidgetSource<TState> source)
        => source switch {
            WidgetSource<TState>.State state => Shown(state),
            WidgetSource<TState>.Following following => WidgetHost.Follow(this, following),
            WidgetSource<TState>.Each each => WidgetHost.Follow(this, each),
        };

    public IO<ShownWidget> Show(WidgetSource<TState>.State source, Store<TState> store)
        => IO.lift(() => source.Host.Active).Bind(document => Shown(source, document, store)).OnMainThread;

    internal IO<ShownWidget> Shown(WidgetSource<TState>.State source)
        => (from document in IO.lift(() => source.Host.Active)
            from store in use(Editing.Store.Open(source.Source, RhinoQuantities.Of(document)))
            from shown in Shown(source, document, store)
            select shown).OnMainThread;

    private IO<ShownWidget> Shown(WidgetSource<TState>.State stated, RhinoDoc document, Store<TState> store)
        => (from started in IO.lift(() => Optional(Clock).Map(static clock => (Clock: clock, Stamp: clock.GetTimestamp())))
            from live in atomIO(value: true)
            from preparation in Scopes.Acquired(IO.lift(static () => new WidgetPreparation()), static held => IO.lift(held.Dispose).OnMainThread)
            let source = stated with { Together = store.Together }
            from refresh in atomIO(unitIO)
            from pictures in atomIO(Seq<CameraPicture>())
            from readiness in atomIO(HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>())
            from history in IO.lift(static () => new WidgetHistory())
            from drawing in atomIO(s_empty)
            from fonts in Scopes.Acquired(IO.lift(static () => new FontCollection()))
            from hosting in atomIO(Option<SolvedTheme>.None)
            from window in IO.lift(() => Optional(RhinoEtoApp.MainWindowForDocument(document))).OnMainThread
            let appearance = live.ValueIO.Bind(active => when(active,
                HostTheme.Solved(document, fonts).Bind(theme => hosting.SwapIO(_ => theme)).Map(unit)).As())
            from themed in HostTheme.Applied(window.Map<Control>(static control => control), appearance)
            from tracked in history.Watch(document)
            from refreshed in WidgetHost.Refresh(live.ValueIO.Bind(active => active ? refresh.ValueIO.Bind(static held => held) : unitIO))
            from transient in atomIO(Widget.Empty)
            from motion in atomIO(Option<Transform>.None)
            from ownedPointer in Scopes.Acquired(IO.lift(static () => Ref(Option<(Guid Viewport, Point2d Client)>.None)),
                owned => ReleasePointer(source, owned))
            from inspection in (from key in source.InspectionKey
                                where key is not Keys.None
                                from control in window
                                select Inspect(control, document, key, source, live)).Traverse(static work => work).As()
            from echoed in Echo.Traverse(echo => Witness(store, transient, () => drawing.Value.Echo, document, echo.Leave, echo.Draw, live)).As()
            from moving in (source.Host is WidgetHost.Overlay overlay && Transforming.IsSome ? overlay.Owner : None)
                .Map(owner => Following(document, owner, motion, live)).IfNone(unitIO)
            let defined = from prior in drawing.ValueIO
                          from playback in source.Playback
                          let now = playback || started.Map(static held => NodaTime.Duration.FromTimeSpan(held.Clock.GetElapsedTime(held.Stamp)))
                          let animation = new WidgetMotion(playback.IsSome ? default : prior.Channels, now, playback.IsSome)
                          from held in Defined(source, document, store, history, fonts, hosting, animation, preparation, refreshed, motion.Value, transient.Value, live)
                          select held
            let adopted = new Action<Widget, WidgetState<TState>>((widget, state) => ignore(live.ValueIO.Bind(active => when(active,
                drawing.SwapIO(prior => prior.Next(widget, state)).Map(unit)
                >> when(state.Transitions.Moving, refreshed).As()).As()).RunSafe()))
            from hosted in source.Host.Mount(source, document, defined, pictures, readiness, preparation.Sweep, Commands.IsEmpty ? WidgetNeeds.None : WidgetNeeds.Keys, store, adopted)
            from wired in refresh.SwapIO(_ => hosted.Refreshed)
            from sampled in CameraPicture.Shown(pictures, readiness, document)
            from watched in (HostEvent.Of(store.Changed).Signal()
                    + HostEvent.Of(transient).Signal()
                    + HostEvent.Of(motion).Signal()
                    + DocumentEvents.PropertiesChanged.In(document).Signal()
                    + DocumentEvents.UnitsChanged.In(document).Signal()
                    + DocumentEvents.DimensionStylesChanged.In(document).Signal()
                    + (TracksViewport || InViewport.IsSome || (Transforming.IsSome && source.Host is WidgetHost.Overlay { Owner.IsSome: true })
                        ? Viewports.Changed(document).Signal() : HostEvent.Empty<Unit>())
                    + RhinoAppearance.Changed
                    + HostEvent.Of(source.Hovered).Choose(hovered => Conversions.Present(source.Panel.Value.IsNone, hovered)).Distinct(static _ => unit, static hovered => hovered).Signal()
                    + HostEvent.Of(source.HoverView).Distinct(static _ => unit, static viewport => viewport).Signal()
                    + HostEvent.Of(source.Captured).Distinct(static _ => unit, static captured => captured).Signal()
                    + HostEvent.Of(source.Focus).Distinct(static _ => unit, static focus => focus).Signal()
                    + HostEvent.Of(source.Field).Distinct(static _ => unit, static field => field).Signal()
                    + HostEvent.Of(source.Pointer).Choose(at => drawing.Value.Pointer switch {
                        PointerObservation.None => None,
                        PointerObservation.Viewport => Some(at.Map(static point => (point.Viewport, Client: Point2d.Unset))),
                        PointerObservation.Position => Some(at),
                    }).Distinct(static _ => unit, static at => at).Signal()
                    + HostEvent.Of(source.Inspecting).Signal()
                    + HostEvent.Of(source.Panel).Signal()
                    + HostEvent.Of(readiness).Signal()
                    + HostEvent.Of(hosting).Signal())
                .Within(_ => refreshed)
            from drafted in source.Drafted.Traverse(draft => Drafts(draft, store, live)).As()
            from pointed in TracksViewport || InViewport.IsSome || source.Host is WidgetHost.Overlay or WidgetHost.Drawn || source.InspectionKey.IsSome
                ? Pointer.Events.Choose(mouse => Conversions.Present(live.Value && !document.IsClosing
                    && mouse.Kind is not (MouseEventKind.EndMove or MouseEventKind.EndDown or MouseEventKind.EndUp)
                    && mouse.Args.View?.Document?.RuntimeSerialNumber == document.RuntimeSerialNumber, mouse))
                    .Within(mouse => Observed(source, document, live, ownedPointer, mouse, drawing))
                : unitIO
            from pressed in Answered(document, source, store, hosted.Shown, live)
            from mounted in Scopes.Acquired(IO.pure(live), active => (
                active.SwapIO(static _ => false)
                >> refresh.SwapIO(static _ => unitIO)
                >> drawing.SwapIO(static _ => s_empty)).Map(unit))
            from published in refreshed
            select hosted.Shown with {
                Pictures = sampled,
                Pointed = new(source.Hovered.ValueIO, HostEvent.Of(source.Hovered).Signal().Feed),
                Refreshed = mounted.ValueIO.Bind(active => active ? store.Refresh() >> hosted.Shown.Refreshed : hosted.Shown.Presentation),
                Together = store.Together
            }).OnMainThread;

    private IO<(Widget Widget, WidgetState<TState> State)> Defined(
        WidgetSource<TState>.State source,
        RhinoDoc document,
        Store<TState> store,
        WidgetHistory history,
        FontCollection fonts,
        Atom<Option<SolvedTheme>> hosting,
        WidgetMotion transitions,
        WidgetPreparation preparation,
        IO<Unit> refreshed,
        Option<Transform> motion,
        Widget echo,
        Atom<bool> live)
        => from current in store.Now
           from snapshot in transitions.Keyframed
               ? from targets in source.Source.Read
                 from locked in source.Source.Locked
                 select current with { Targets = targets, Locked = locked, Held = None, Refused = default }
               : IO.pure(current)
           from units in DocumentUnits.Read(document)
           from presence in source.Presence
           from state in IO.lift(() => new WidgetState<TState>(snapshot,
               commit => live.ValueIO.Bind(active => when(active, source.Source.Apply(commit, snapshot.Selection)).As()),
               document, units, source.Theme | hosting.Value, source.Highlighted, source.Session, history, fonts) {
               Inspecting = source.Inspecting.Value, Pointer = source.Pointer.Value, Captured = snapshot.Held.Bind(_ => source.Captured.Value), Transitions = transitions,
               Focus = source.Focus.Value, Field = source.Field.Value,
               Presence = presence, Echo = presence.Visible && (source.Host is not WidgetHost.Overlay || motion.IsNone || Transforming.IsNone) ? echo : Widget.Empty,
           })
           from widget in snapshot.Targets.IsEmpty ? IO.pure(state.Echo) : Drawn(source, state, motion, state.Echo)
           from resolved in preparation.Prepare(widget.Scoped(), units.Tolerances, refreshed)
           let projected = presence.Project(resolved)
           select (Pressed(projected with { AwaitingSamples = projected.AwaitingSamples || resolved.AwaitingSamples }, source.Held, presence.StyleSheet), state);

    private static Widget Pressed(Widget widget, Option<Key> key, WidgetStyleSheet presence)
        => key.Map(held => widget.MapParts(part => part.Group.IfNone(part).Keyed != Some(held) ? part : part with {
            Style = part.Style.Combine(widget.SheetFor(part, presence).For(part).States.Find(WidgetStyleState.Pressed)
                        .IfNone(WidgetStyle.Empty)) with { Reveal = WidgetReveal.Always },
        })).IfNone(widget);

    private static IO<Unit> Drafts(Func<Option<(Option<HashSet<Key>> Selection, TState Value)>, IO<Unit>> drafted, Store<TState> store, Atom<bool> live) {
        IO<Unit> Sync(Ref<(bool Closed, bool Drafting)> state)
            => (from snapshot in store.Now
                let draft = snapshot.Held.Bind(_ => snapshot.Targets.Head).Map(value => (snapshot.Selection, Value: value))
                from prior in state.Exchange(held => held.Closed || !live.Value ? held : (false, draft.IsSome))
                from sent in when(!prior.Closed && live.Value && (prior.Drafting || draft.IsSome), drafted(draft)).As()
                select sent).OnMainThread;

        return from state in IO.lift(static () => Ref((Closed: false, Drafting: false)))
               from cleared in Scopes.Released(state.Exchange(static _ => (true, false))
                   .Bind(prior => when(prior.Drafting, drafted(None)).As()).OnMainThread)
               from followed in HostEvent.Of(store.Changed).Within(_ => live.ValueIO.Bind(active => when(active, Sync(state)).As()))
               select followed;
    }

    // --- [OBSERVATION]

    private static IO<Unit> ReleasePointer(WidgetSource<TState>.State source, Ref<Option<(Guid Viewport, Point2d Client)>> owned)
        => owned.Exchange(static _ => None).Bind(prior => prior.Traverse(held =>
            source.Pointer.SwapMaybeIO(last => Conversions.Present(last == Some(held), Option<(Guid Viewport, Point2d Client)>.None)).Map(unit)).As().Map(unit));

    private static IO<Unit> Observed(WidgetSource<TState>.State source, RhinoDoc document, Atom<bool> live,
        Ref<Option<(Guid Viewport, Point2d Client)>> ownedPointer, MouseEvent mouse, Atom<AdoptedState> drawing)
        => !live.Value || document.IsClosing || source.Captured.Value.IsSome || source.Field.Value.IsSome ? unitIO
            : Optional(mouse.Args.View?.ActiveViewport).Map(viewport => ObservedIn(source, document, live, ownedPointer, mouse, viewport, drawing)).IfNone(unitIO);

    private static IO<Unit> ObservedIn(WidgetSource<TState>.State source, RhinoDoc document, Atom<bool> live,
        Ref<Option<(Guid Viewport, Point2d Client)>> ownedPointer, MouseEvent mouse, RhinoViewport viewport, Atom<AdoptedState> drawing) {
        System.Drawing.Point raw = mouse.Args.ViewportPoint;
        System.Drawing.Rectangle port = viewport.Bounds;
        Guid id = viewport.Id;
        Point2d local = Viewports.ToLocal(port, new Point2d(raw.X, raw.Y));
        bool inside = port.Contains(raw)
            && (viewport.ParentView is not RhinoPageView || Viewports.Screen(viewport).ForAll(screen => ViewportFrame.Contains(viewport, screen, local)));
        Option<(Guid Viewport, Point2d Client)> sample = Conversions.Present(inside, (Viewport: id, Client: local));
        IO<Unit> updated = live.ValueIO.Bind(active => when(active, source.Pointer.SwapMaybeIO(last => {
            Option<(Guid Viewport, Point2d Client)> current = mouse.Kind is MouseEventKind.Leave || sample.IsNone
                ? last.Filter(point => point.Viewport != id) : sample;
            return Conversions.Present(current != last, current);
        }).Bind(changed => changed.Traverse(current => ownedPointer.Exchange(_ => current).Map(unit)).As().Map(unit))).As());
        static bool Outside((Guid View, SKRect Bounds, SKRect Trigger, StateEdit Close) menu, Point2d at)
            => !menu.Bounds.Contains((float)at.X, (float)at.Y) && !menu.Trigger.Contains((float)at.X, (float)at.Y);
        return updated >> when(source.Host is WidgetHost.Overlay && mouse.Kind is MouseEventKind.Down && mouse.Args.MouseButton is MouseButton.Left,
            sample.Bind(at => drawing.Value.TopMenu(at.Viewport)
                .Filter(opened => Outside(opened.Menu, at.Client))
                .Map(opened => MainLoop.Post(IO.lift(() => live.Value && !document.IsClosing && source.Captured.Value.IsNone && source.Field.Value.IsNone
                        ? drawing.Value.TopMenu(at.Viewport)
                            .Filter(current => current.Epoch == opened.Epoch && Outside(current.Menu, at.Client))
                            .Map(static current => current.Menu.Close)
                        : None)
                    .Bind(close => close.Traverse(edit => edit.Invoke([], Point3d.Unset, Some(at.Viewport))).As().Map(unit)))))
                .IfNone(unitIO)).As();
    }

    private static IO<Unit> Inspect(Window control, RhinoDoc document, Keys key, WidgetSource<TState>.State source, Atom<bool> live) {
        bool InView() => live.Value && !document.IsClosing && source.Field.Value.IsNone
            && source.HoverView.Value.Exists(source.IsHoveredIn) && WidgetShortcuts.Accepts(document);
        bool ModifiersHeld() => Keyboard.Modifiers == key && InView();
        HostEvent<bool> pressed = (HostEvent.Of<KeyMonitorEventArgs>(handler => control.PreviewKeyDown += handler, handler => control.PreviewKeyDown -= handler)
                + HostEvent.Of<KeyMonitorEventArgs>(handler => control.PreviewKeyUp += handler, handler => control.PreviewKeyUp -= handler))
            .Choose(args => args.KeyEventType switch {
                KeyEventType.KeyDown when args.KeyData == key && InView() => Some(value: true),
                KeyEventType.KeyUp when args.Key == (key & Keys.KeyMask) => Some(value: false),
                _ => None,
            });
        HostEvent<Unit> hovered = HostEvent.Of(source.Hovered).Signal() + HostEvent.Of(source.HoverView).Signal()
            + HostEvent.Of(source.Field).Signal() + Viewports.DetailChanged.Signal();
        HostEvent<bool> keys = key switch {
            _ when (key & Keys.KeyMask) is Keys.None => (HeldKeys.Changed.Signal() + hovered).Choose(_ => Some(ModifiersHeld())),
            _ => pressed + hovered.Choose(_ => Conversions.Present(!InView(), value: false)),
        };
        HostEvent<bool> away = (HostEvent.Of<EventArgs>(handler => control.LostFocus += handler, handler => control.LostFocus -= handler).Signal() + HeldKeys.Escaped)
            .Choose(static _ => Some(value: false));
        return from owned in IO.lift(static () => Ref(value: false))
               from cleared in Scopes.Released(owned.Exchange(static _ => false).Bind(held => when(held, source.Inspecting.SwapIO(static _ => false).Map(unit)).As()))
               from watched in (keys + away).Distinct(static _ => unit, static held => held).Within(held =>
                   live.ValueIO.Bind(active => when(active, (owned.Exchange(_ => held) >> source.Inspecting.SwapIO(_ => held)).Map(unit)).As()))
               select watched;
    }

    // --- [DRAWING]

    private static IO<Unit> Following(RhinoDoc document, Guid owner, Atom<Option<Transform>> motion, Atom<bool> live)
        => Scopes.Released(motion.SwapIO(static _ => None).Map(unit))
           >> Draws(document).Choose(_ => live.Value && !document.IsClosing
                   ? Some(document.Objects.FindId(owner) is { HasDynamicTransform: true } item && item.GetDynamicTransform(out Transform moved)
                       ? moved : Transform.Identity)
                   : None)
               .Distinct(static _ => unit, static frame => frame)
               .PerTurn().Within(frames => live.ValueIO.Bind(active => when(active,
                   motion.SwapIO(_ => frames.Last.Filter(static frame => !frame.IsIdentity)).Map(unit)).As()));

    private static HostEvent<DrawEventArgs> Draws(RhinoDoc document)
        => HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PostDrawObjects += handler, static handler => DisplayPipeline.PostDrawObjects -= handler)
            .Choose(args => Conversions.Present(args.Display is { } pipeline && !pipeline.IsCapturing
                && args.Viewport is { ParentView: { } view } && (args.RhinoDoc ?? view.Document) is { IsClosing: false } doc
                && doc.RuntimeSerialNumber == document.RuntimeSerialNumber, args));

    private IO<Widget> Drawn(WidgetSource<TState>.State source, WidgetState<TState> state, Option<Transform> motion, Widget echo) {
        WidgetHost host = source.Host;
        Option<Guid> hovered = source.HoverView.Value;
        WidgetState<TState> Scoped(ViewportRef viewport) => state.InViewport(viewport.Viewport.Id, hovered);
        Option<Func<ViewportRef, Widget>> transformed =
            from transform in motion
            from draw in Transforming
            where host is WidgetHost.Overlay
            select new Func<ViewportRef, Widget>(viewport => draw(Scoped(viewport), transform, viewport.Viewport));
        Option<Func<ViewportRef, Widget>> branch = transformed || InViewport.Map(draw => new Func<ViewportRef, Widget>(viewport => draw(Scoped(viewport), viewport)));
        IO<Seq<ViewportRef>> views = host switch {
            _ when state.Document.IsHeadless || state.Document.IsClosing => IO.pure(Seq<ViewportRef>()),
            WidgetHost.Overlay overlay => WidgetHost.Resolve(overlay, state.Document),
            WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips or WidgetHost.Drawn => Viewports.Resolve(state.Document, new ViewportSet.Every(ViewTypeFilter.All, Details: true)),
        };
        return (from draw in branch
                select views.Map(ports => Monoid.combine(ports.Map(port => draw(port).In(port.Viewport)))).Bracket())
            .IfNone(() => IO.pure(Widget.Empty))
            .Map(view => transformed.IsSome ? view : Of(state) + view + echo);
    }

    private static IO<Unit> Witness(Store<TState> store, Atom<Widget> visible, Func<Widget> shown, RhinoDoc document, TimingCurve leave,
        Func<TState, TState, Widget> draw, Atom<bool> live) {
        IO<Unit> React(Ref<Option<TState>> settled, Option<Snapshot<TState>> change)
            => change.Match(
                Some: snapshot => snapshot.Held.IsSome ? visible.SwapIO(static _ => Widget.Empty).Map(unit)
                    : from before in settled.Exchange(_ => snapshot.Targets.Head)
                      let picture = from prior in before
                                    from current in snapshot.Targets.Head
                                    let drawn = draw(prior, current)
                                    where drawn.HasContent
                                    select drawn.Styled(new WidgetStyle { Leave = leave })
                      from replaced in visible.SwapMaybeIO(_ => picture)
                      select unit,
                None: () => visible.SwapMaybeIO(current => Conversions.Present(current.HasContent && ReferenceEquals(current, shown()), Widget.Empty)).Map(unit));

        return from first in store.Now
               from settled in IO.lift(() => Ref(first.Targets.Head))
               from cleared in Scopes.Released(visible.SwapIO(static _ => Widget.Empty).Map(unit))
               from watched in (HostEvent.Of(store.Changed).Choose(static snapshot => Some(Some(snapshot)))
                       + Draws(document).Choose(static _ => Some(Option<Snapshot<TState>>.None)))
                   .Within(change => live.ValueIO.Bind(active => when(active, React(settled, change)).As()))
               select watched;
    }

    // --- [COMMANDS]

    private IO<Unit> Answered(RhinoDoc document, WidgetSource<TState>.State source, Store<TState> store, ShownWidget shown, Atom<bool> live)
        => Commands.IsEmpty
            ? unitIO
            : IO.env.Bind(scope => new WidgetShortcuts(document.RuntimeSerialNumber,
                viewport => live.Value ? source.Focus.Value.Filter(focus => focus.Viewport == viewport).Map(static focus => focus.Target) : None,
                viewport => live.Value && source.IsHoveredIn(viewport),
                viewport => Admitted(document, source, shown, live, viewport).Scoped(Some(scope)),
                stroke => Offered(stroke, [], source, store, scope, live).Scoped(Some(scope))).Listen());

    private static IO<bool> Admitted(RhinoDoc document, WidgetSource<TState>.State source, ShownWidget shown, Atom<bool> live, Guid viewport)
        => from idle in IO.lift(() => live.Value && !document.IsClosing && source.Captured.Value.IsNone && source.Field.Value.IsNone)
           from free in idle ? shown.Presentation.Map(static held => !held.IsHeld) : IO.pure(value: false)
           from presented in free ? shown.AcceptsInputIn(viewport) : IO.pure(value: false)
           from eligible in presented ? source.AcceptsShortcuts(viewport, source.Attended(viewport)) : IO.pure(value: false)
           from present in eligible ? source.Presence.Map(static presence => presence is { Visible: true, Enabled: true }) : IO.pure(value: false)
           select present;

    private IO<Option<WidgetShortcuts.Match>> Offered(WidgetShortcuts.Stroke stroke,
        Seq<(Command<TState> Command, Shortcut.Pressed Pending)> pending, WidgetSource<TState>.State source, Store<TState> store, EnvIO scope,
        Atom<bool> live, Snapshot<TState>? started = null) {
        (Seq<Command<TState>> fired, Seq<(Command<TState> Command, Shortcut.Pressed Pending)> armed) =
            Shortcut.Advance(pending.IsEmpty ? Commands.Choose(command => command.Keys.Map(keys => (Target: command, Keys: keys))) : [],
                pending, stroke.Key, stroke.Modifiers);
        return !live.Value || source.Captured.Value.IsSome || source.Field.Value.IsSome || (fired.IsEmpty && armed.IsEmpty)
            ? IO.pure(Option<WidgetShortcuts.Match>.None)
            : store.Now.Map(snapshot => snapshot.Targets.Head.Filter(_ => live.Value && snapshot.Held.IsNone
                    && source.Captured.Value.IsNone && source.Field.Value.IsNone && (started is null || started.Selection == snapshot.Selection))
                .Bind(state => Matched(snapshot, state)));

        Option<WidgetShortcuts.Match> Matched(Snapshot<TState> snapshot, TState state) {
            Option<Key> focus = source.Focus.Value.Filter(held => held.Viewport == stroke.Viewport).Map(static held => held.Target);
            Option<IO<Unit>> action = toSeq(fired.Filter(command => command.Shown(state))
                    .OrderByDescending(command => command.Key.Exists(key => focus.Exists(held => held.Within(key)))))
                .Choose(command => Action(CommandState.Resolve(command, command is Command<TState>.Run ? snapshot with { Targets = [state] } : snapshot), snapshot))
                .Head;
            Seq<(Command<TState> Command, Shortcut.Pressed Pending)> next = armed.Filter(row => row.Command.Shown(state) && row.Command.Ready(state).IsSucc).Strict();
            return Conversions.Present(action.IsSome || !next.IsEmpty, new WidgetShortcuts.Match(
                action.Map(run => IO.lift(() => live.Value && source.Captured.Value.IsNone && source.Field.Value.IsNone)
                    .Bind(ready => when(ready, run).As())).IfNone(unitIO).Scoped(Some(scope)),
                Conversions.Present<Func<WidgetShortcuts.Stroke, IO<Option<WidgetShortcuts.Match>>>>(!next.IsEmpty,
                    following => Offered(following, next, source, store, scope, live, snapshot).Scoped(Some(scope)))));
        }
    }

    private static Option<IO<Unit>> Action(CommandState<TState> command, Snapshot<TState> snapshot)
        => command is CommandState<TState>.Offered choices ? choices.Choices.Bind(CommandsIn)
            .Choose(choice => CommandState.Resolve(choice, snapshot).Action).Head : command.Action;

    private static Seq<Command<TState>> CommandsIn(Row<TState> row)
        => row switch {
            Command<TState> command => [command],
            Group<TState> group => group.Rows.Bind(CommandsIn),
            Field<TState> or Display<TState> => [],
        };
}
