using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Widget(params Seq<WidgetPart> Parts) : Monoid<Widget> {
    public Option<Bound<Plane>> Frame { get; init; }
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;
    public bool Output { get; init; }
    internal Seq<(Guid View, System.Drawing.RectangleF Bounds, StateEdit Close)> Menus { get; init; }
    internal Seq<Sample> Samples { get; init; }
    internal bool AwaitingSamples { get; init; }

    internal sealed record Sample((Type Type, object Identity) Key, IO<object> Work, Option<object> Ready, Func<Option<object>, Widget> Project);

    public static Widget Empty { get; } = new();

    public static Widget Deferred(object identity, IO<Widget> draw) => Deferred(identity, draw, static widget => widget);

    public static Widget Deferred<T>(object identity, IO<T> work, Func<T, Widget> draw, Option<T> ready = default,
        Func<Widget>? waiting = null) where T : notnull
        => new() {
            Samples = [new((typeof(T), identity), work.Map(static value => (object)value), ready.Map(static value => (object)value),
                value => value.Map(held => draw((T)held)).IfNone(waiting ?? (static () => Empty)))],
        };

    public static implicit operator Widget(WidgetPart part) => new(part);

    public static Widget operator +(Widget left, Widget right) => left.Combine(right);

    public Widget Combine(Widget other)
        => (ReferenceEquals(this, Empty), ReferenceEquals(other, Empty)) switch {
            (true, _) => other,
            (_, true) => this,
            _ => new(Parts + other.Parts) {
                Menus = Menus + other.Menus,
                Samples = Samples + other.Samples, Frame = Frame | other.Frame, StyleSheet = StyleSheet.Combine(other.StyleSheet), Output = Output || other.Output,
            },
        };

    public Widget Styled(WidgetStyleSheet sheet) => this with { StyleSheet = StyleSheet.Combine(sheet) };

    public Widget Styled(WidgetStyle style) => Decorated(part => part with { Style = style.Combine(part.Style) });

    public Widget While(Scalar shown) => Decorated(part => part.While(shown));

    public Widget In(RhinoViewport viewport) {
        Guid id = viewport.Id;
        return Decorated(part => part with { Viewport = Some(id) });
    }

    public Widget Under(params Seq<Motion> motions) => Decorated(part => part with { Motions = motions + part.Motions });

    private Widget Decorated(Func<WidgetPart, WidgetPart> draw) => this with {
        Parts = Parts.Map(draw).Strict(),
        Samples = Samples.Map(sample => sample with { Project = widget => sample.Project(widget).Decorated(draw) }).Strict(),
    };

    internal Seq<WidgetStyle> Styles(WidgetStyleSheet presence) {
        WidgetStyleSheet sheet = WidgetStyleSheet.Base.Combine(StyleSheet).Combine(presence);
        return Parts.Map(part => sheet[part.Role, part.Series].Combine(part.Style));
    }

    internal Seq<CameraPicture> Pictures => Parts.Bind(static part => part.Primitives.Choose(static primitive => Optional(primitive as CameraPicture))
        .Map(picture => picture.In(part.Viewport)));

    internal HashMap<Key, Point3d> Targets(ScalarScope scope) => toHashMap(Parts.Choose(part => part.Keyed.Map(key => (key, part.Anchor(scope)))));
}

public sealed record PlotPoint(ScalarPoint At, params Seq<(WidgetPart Target, Readout Caption)> Links);

public closed record PlotPicking {
    public sealed record Targets : PlotPicking;

    public sealed record Nearby : PlotPicking {
        public double Radius {
            get;
            init => field = Fault.Unless(value is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, value).Map(_ => value).ThrowIfFail();
        } = 40d;

        public bool TrackTargets { get; init; } = true;
    }
}

public sealed record ViewportPlot(PartFrame Frame, params Seq<PlotPoint> Points) {
    public PlotPicking Picking { get; init; } = new PlotPicking.Nearby();
    public Func<Scalar, Scalar> Emphasis { get; init; } = static distance => 1d - 0.5d * distance;
    public Option<WidgetStyle> Trace { get; init; }
    public Option<Func<WidgetPart, Scalar, WidgetPart>> Marker { get; init; }
    public Option<(Readout Idle, Func<Readout, WidgetPart> Draw)> Caption { get; init; }

    private readonly record struct Engagement(Scalar Active, Scalar Strength);

    public Widget Draw(Func<PlotPoint, int, Scalar, Seq<WidgetPart>> marks) {
        Seq<(WidgetPart Target, Readout Caption)> links = toSeq(Points.Bind(static point => point.Links).DistinctBy(static link => link.Target.Identity)).Strict();
        (Seq<Engagement> states, Seq<WidgetPart> labels) = Picking switch {
            PlotPicking.Targets => OnTargets(links),
            PlotPicking.Nearby nearby => InRange(links, nearby),
        };
        HashMap<object, Scalar> strengths = toHashMap(links.Zip(states, static (link, state) => (link.Target.Identity, state.Strength)));
        Seq<WidgetPart> drawing = Points.Map((point, index) => marks(point, index,
            point.Links.Fold((Scalar)0d, (best, link) => best.Max(strengths.Find(link.Target.Identity).IfNone(0d)))))
            .Flatten().Map(part => part with { Frame = Frame }).Strict();
        Seq<WidgetPart> markers = Marker.Map(mark => links.Zip(states, (link, state) => mark(link.Target, state.Strength).While(state.Active))).IfNone([]);
        Seq<WidgetPart> trace = Trace.Filter(_ => Points.Count > 1).Map(style => new WidgetPart(new Primitive.Path(Points.Map(static point => point.At))) {
            Frame = Frame, Role = WidgetRole.Trace, Style = style,
        }).ToSeq();
        return new Widget(trace + drawing + markers + labels);
    }

    private (Seq<Engagement> States, Seq<WidgetPart> Labels) OnTargets(Seq<(WidgetPart Target, Readout Caption)> links) {
        Seq<Scalar> pointer = links.Map(static link => link.Target.In(WidgetStyleState.Hover).Max(link.Target.In(WidgetStyleState.Pressed))).Strict();
        Seq<Scalar> keyboard = links.Map(static link => link.Target.In(WidgetStyleState.Focused)).Strict();
        Scalar full = Emphasis(0d);
        Seq<Engagement> states = pointer.Zip(keyboard, (pointed, focused) => {
            Scalar active = pointed.Max(focused);
            return new Engagement(active, active * full);
        });
        Seq<WidgetPart> labels = Caption.Map(caption => {
            Scalar pointed = pointer.Fold((Scalar)0d, static (any, at) => any.Max(at));
            Scalar focused = keyboard.Fold((Scalar)0d, static (any, at) => any.Max(at));
            return Seq(
                caption.Draw(Linked(links, pointer, new Readout())).While(pointed) with { Frame = Frame },
                caption.Draw(Linked(links, keyboard, new Readout())).While((1d - pointed) * focused) with { Frame = Frame },
                caption.Draw(caption.Idle).While((1d - pointed) * (1d - focused)) with { Frame = Frame });
        }).IfNone([]);
        return (states, labels);
    }

    private (Seq<Engagement> States, Seq<WidgetPart> Labels) InRange(Seq<(WidgetPart Target, Readout Caption)> links, PlotPicking.Nearby picking) {
        WidgetPart origin = new() { Frame = Frame };
        double radius = picking.Radius;
        ILookup<object, Scalar> sites = Points.Bind(point => {
            Scalar distance = new Scalar.Proximity(origin) { At = point.At };
            return point.Links.Map(link => (link.Target.Identity, Distance: distance));
        }).ToLookup(static row => row.Identity, static row => row.Distance);
        Seq<Scalar> distances = links.Map(link => sites[link.Target.Identity].Aggregate(picking.TrackTargets ? new Scalar.Proximity(link.Target) : (Scalar)radius,
            static (nearest, distance) => nearest.Min(distance))).Strict();
        Seq<Scalar> nearer = distances.Scan((Scalar)radius, static (best, distance) => best.Min(distance)).Strict();
        Scalar nearest = nearer[^1];
        Seq<Scalar> focus = links.Map(static link => link.Target.In(WidgetStyleState.Focused)).Strict();
        Seq<Scalar> focused = focus.Scan((Scalar)0d, static (any, at) => any.Max(at)).Strict();
        Seq<Engagement> states = distances.Map((distance, index) => {
            Scalar pointer = (distance < nearer[index]) * (1d - (nearest < distance));
            Scalar keyboard = (nearest >= radius) * focus[index] * (1d - focused[index]);
            return new Engagement(pointer + keyboard, pointer * Emphasis((distance / radius).Min(1d)) + keyboard * Emphasis(0d));
        }).Strict();
        Seq<WidgetPart> labels = Caption.Map(caption => {
            Readout idle = caption.Idle.Shown((nearest >= radius) * (1d - focused[^1]));
            return caption.Draw(Linked(links, states.Map(static state => state.Active), idle)) with { Frame = Frame };
        }).ToSeq();
        return (states, Seq(origin) + labels);
    }

    private static Readout Linked(Seq<(WidgetPart Target, Readout Caption)> links, Seq<Scalar> active, Readout idle)
        => links.Zip(active, static (link, shown) => link.Caption.Shown(shown)).Fold(idle, static (line, context) => line + context);
}

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);

    public bool Waits { get; init; }
}

public closed record WidgetSource<TState> where TState : notnull {
    public sealed record State(StateSource<TState> Source, WidgetHost Host) : WidgetSource<TState> {
        public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);
        public IO<Option<NodaTime.Duration>> Playback { get; init; } = IO.pure(Option<NodaTime.Duration>.None);
        public Func<Widget, Widget> Project { get; init; } = static widget => widget;
        public ObjectResponses<TState> Responses { get; init; } = new();
        public bool Follows { get; init; }
        public Option<Eto.Forms.Keys> InspectionKey { get; init; }
        internal Atom<bool> Inspecting { get; } = Atom(value: false);
        internal Atom<Option<(Guid Viewport, Point2d Client)>> Pointer { get; } = Atom(Option<(Guid, Point2d)>.None);
        public Atom<Option<Key>> Hovered { get; init; } = Atom(Option<Key>.None);
        internal Atom<Option<Key>> Captured { get; } = Atom(Option<Key>.None);
        internal Atom<Option<Key>>? SceneHover { get; init; }
        internal Atom<Option<Key>> ObservedHover => SceneHover ?? Hovered;
        public Atom<Option<SessionView>> Session { get; init; } = Atom(Option<SessionView>.None);
        public Atom<HashMap<(Key Pane, Key Control), SkiaSharp.SKRect>> Controls { get; init; } = Atom(HashMap<(Key Pane, Key Control), SkiaSharp.SKRect>());
        internal Option<Key> Held { get; init; }
        public Option<Func<Option<TState>, IO<Unit>>> Drafted { get; init; }
        public Atom<Option<SolvedTheme>> Theme { get; init; } = Atom(Option<SolvedTheme>.None);
        internal Func<IO<Unit>, IO<Unit>> Together { get; init; } = static edits => edits;
    }

    public sealed record Following(Func<RhinoObject, bool> Owns, Func<RhinoDoc, Guid, State> In) : WidgetSource<TState>;

    public sealed record Each(Func<RhinoDoc, State> In) : WidgetSource<TState>;
}

public sealed record ShownWidget(IO<BoundingBox> Bounds, WidgetNeeds Unserved) {
    internal Atom<HashMap<uint, CameraSample>> Pictures { get; init; } = Atom(HashMap<uint, CameraSample>());
    internal rhino_handle Handle { get; init; }
    public IO<HashMap<Key, Point3d>> Targets { get; init; } = IO.pure(HashMap<Key, Point3d>());
    internal Func<DisplayPipeline, IO<Unit>> Painted { get; init; } = static _ => unitIO;
    internal Func<RhinoDoc, RhinoViewport, System.Drawing.Point, IO<Unit>> Pressed { get; init; } = static (_, _, _) => unitIO;
    internal IO<Widget> Defined { get; init; } = IO.pure(Widget.Empty);
    internal IO<Unit> Refreshed { get; init; } = unitIO;
    internal Func<bool> IsAdopting { get; init; } = static () => false;
    internal Func<IO<Unit>, IO<Unit>> Together { get; init; } = static edits => edits;

    // --- [DRAWING]

    public bool IsPresented => !IsAdopting();

    public IO<Unit> Refresh() => Refreshed;

    public unsafe IO<Unit> Draw(DisplayPipeline pipeline)
        => Native.Available && Handle.pool is not 0u
            ? Native.Call<Unit>(pipeline.Viewport.Id, (session, _) => HostNative.rhino_display_list_draw(session, Handle, (void*)Interop.NativeNonConstPointer(pipeline)))
            : Painted(pipeline);

    // --- [SESSIONS]

    public static unsafe IO<Unit> Focus(RhinoDoc doc)
        => Native.Available
            ? Native.Call<Unit>(doc.RuntimeSerialNumber, (session, _) => HostNative.rhino_host_focus(session, doc.RuntimeSerialNumber))
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, nameof(Focus)));

    public static unsafe IO<Seq<ShownWidget>> Of(RhinoDoc doc, Guid associated)
        => Native.Available
            ? from read in atomIO<Fin<Seq<rhino_handle>>>(Fault.Of(RhinoReason.Missing, nameof(Of)))
              from called in Native.Call<Unit>(associated, (session, _) => Delivered(read, session, new rhino_object { document = doc.RuntimeSerialNumber, id = associated }))
              from handles in IO.lift(read.Value)
              select handles.Map(handle => new ShownWidget(
                  Native.Call<BoundingBox>(handle, (session, bounds) => HostNative.rhino_display_list_bounds_read(session, handle, bounds)), WidgetNeeds.None) {
                  Handle = handle,
              })
            : IO.fail<Seq<ShownWidget>>(Fault.Of(RhinoReason.Unavailable, nameof(Of)));

    private static unsafe rhino_status Delivered(Atom<Fin<Seq<rhino_handle>>> read, rhino_session* session, rhino_object owner) {
        Fin<Seq<rhino_handle>> rows = Native.Rows<rhino_handle, rhino_handle>(
            owner.id, static handle => handle, filled => HostNative.rhino_host_widgets_read(session, owner, *filled));
        return read.Swap(_ => rows).Match(Succ: static _ => rhino_status.done, Fail: static _ => rhino_status.declined);
    }
}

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
            WidgetSource<TState>.Following following => Hosts.Following.Show(this, following),
            WidgetSource<TState>.Each each => Hosts.Following.Show(this, each),
        };

    internal IO<ShownWidget> Shown(WidgetSource<TState>.State source)
        => (from document in IO.lift(() => source.Host.Active)
            from store in Scopes.Acquired(Store.Open(source.Source, RhinoQuantities.Of(document)))
            from shown in Shown(source, document, store)
            select shown).OnMainThread;

    internal IO<ShownWidget> Shown(WidgetSource<TState>.State stated, RhinoDoc document, Store<TState> store)
        => (from started in IO.lift(() => Optional(Clock).Map(static clock => (Clock: clock, Stamp: clock.GetTimestamp())))
            from made in IO.lift(static () => Ref(HashMap<(Type, object), (Seq<GeometryBase> Shapes, Option<object> Value)>()))
            let source = stated with { Together = store.Together }
            from running in atomIO(HashMap<(Type, object), ForkIO<Unit>>())
            from retired in IO.lift(static () => Ref(Seq<GeometryBase>()))
            from released in Scopes.Released(() => (toSeq(made.Value.Values).Bind(static product => product.Shapes) + retired.Value).Iter(static geometry => geometry.Dispose()))
            let sweep = retired.Exchange(static _ => []).Bind(held => IO.lift(() => held.Iter(static geometry => geometry.Dispose()))).OnMainThread
            from refresh in atomIO(unitIO)
            from pointing in atomIO(PointerObservation.None)
            from pictures in atomIO(Seq<CameraPicture>())
            from readiness in atomIO(HashMap<CameraPicture.FrameKey, bool>())
            from menus in atomIO(Widget.Empty.Menus)
            from history in IO.lift(static () => new WidgetHistory())
            from channels in atomIO(HashMap<Key, object>())
            from shaping in Scopes.Acquired(IO.lift(static () => new Shaping()))
            from hosting in atomIO(Option<SolvedTheme>.None)
            from window in IO.lift(() => Optional<Eto.Forms.Control>(RhinoEtoApp.MainWindowForDocument(document))).OnMainThread
            from themed in RhinoAppearance.Applied(window, from theme in RhinoAppearance.Solved(document, shaping)
                                                           from held in hosting.SwapIO(_ => theme)
                                                           select unit)
            from tracked in history.Watch(document)
            from refreshed in WidgetRefresh.Open(refresh.ValueIO.Bind(static held => held))
            from transient in atomIO(Widget.Empty)
            from motion in atomIO(Option<Transform>.None)
            from inspection in source.InspectionKey.Traverse(key => Inspect(document, key, source)).As()
            from echoed in Echo.Traverse(echo => Witness(store, transient, document, echo.Leave, echo.Draw)).As()
            from moving in (source.Host is WidgetHost.Overlay overlay && Transforming.IsSome ? overlay.Owner : None)
                .Map(owner => Following(document, owner, motion)).IfNone(unitIO)
            let defined = from prior in channels.ValueIO
                          from playback in source.Playback
                          let now = playback || started.Map(static held => NodaTime.Duration.FromTimeSpan(held.Clock.GetElapsedTime(held.Stamp)))
                          from held in Defined(source, document, store, history, shaping, hosting, new WidgetMotion(playback.IsSome ? default : prior, now, playback.IsSome),
                              (made, running, retired), refreshed, motion.Value, transient.Value)
                          from animated in channels.SwapIO(_ => held.State.Transitions.Channels)
                          from opened in menus.SwapIO(_ => held.Widget.Menus)
                          from followed in pointing.SwapIO(_ => held.State.PointerObserved)
                          from advanced in when(held.State.Transitions.Moving, refreshed).As()
                          select held
            let managed = defined.Bind(held => pictures.SwapIO(_ => held.Widget.Pictures).Map(_ => held))
            from first in defined
            let needs = Requirements | source.Host.Needs(first.Widget, source.Responses.GripsDeleted.IsSome)
            from hosted in Native.Available && (needs is not WidgetNeeds.None || source.Host is WidgetHost.Drawn)
                ? DisplayList.Open(source, document, defined, pictures, readiness, sweep)
                : source.Host switch {
                    WidgetHost.DocumentObject or WidgetHost.Unselectable => IO.fail<(ShownWidget Shown, IO<Unit> Refreshed)>(Fault.Of(RhinoReason.Unavailable, needs)),
                    WidgetHost.Grips => GripHost<TState>.Open(source, document, managed, needs, sweep,
                        store.Now.Bind(snapshot => IO.lift(snapshot.Targets.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))))),
                    WidgetHost.Overlay or WidgetHost.Drawn => OverlayHost<TState>.Open(source, document, managed, needs, sweep),
                }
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
                    + HostEvent.Of(source.Pointer).Choose(at => pointing.Value switch {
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
                    ? menus.Value.Filter(menu => mouse.Sample.ForAll(at => at.Viewport != menu.View || !menu.Bounds.Contains(at.Client)))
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
        (Ref<HashMap<(Type, object), (Seq<GeometryBase> Shapes, Option<object> Value)>> Made, Atom<HashMap<(Type, object), ForkIO<Unit>>> Running,
            Ref<Seq<GeometryBase>> Retired) builds,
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
           from interfaced in source.Theme.ValueIO
           from hosted in hosting.ValueIO
           from hovered in source.Hovered.ValueIO
           from captured in source.Captured.ValueIO
           from pointer in source.Pointer.ValueIO
           from inspecting in source.Inspecting.ValueIO
           from session in source.Session.ValueIO
           let state = new WidgetState<TState>(snapshot, source.Source.Write, document, units, interfaced | hosted, hovered, session, history, shaping) {
               Inspecting = inspecting, Pointer = pointer, Captured = snapshot.Held.Bind(_ => captured), Transitions = transitions,
           }
           from moving in (from transform in motion
                           from draw in Transforming
                           from overlay in Optional(source.Host as WidgetHost.Overlay)
                           where !snapshot.Targets.IsEmpty
                           select Moving(document, overlay, viewport => draw(state, transform, viewport)))
               .Traverse(static work => work).As()
           let widget = source.Project(moving.IfNone(() => (snapshot.Targets.IsEmpty ? Widget.Empty : Of(state)) + echo))
           from resolved in Built(widget, units.Tolerances, builds, refreshed)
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
        => key.Match(
            Some: held => widget with {
                Parts = widget.Parts.Map(part => part.Group.IfNone(part).Keyed == Some(held)
                    ? part with {
                        Style = part.Style.Combine(WidgetStyleSheet.Base.Combine(widget.StyleSheet)[part.Role, part.Series]
                            .Combine(part.Style).States.Find(WidgetStyleState.Pressed).IfNone(WidgetStyle.Empty))
                            with { Reveal = WidgetReveal.Always },
                    }
                    : part).Strict(),
            },
            None: () => widget);

    // --- [BUILDS]

    private static IO<Widget> Built(
        Widget widget,
        Tolerances tolerances,
        (Ref<HashMap<(Type, object), (Seq<GeometryBase> Shapes, Option<object> Value)>> Made, Atom<HashMap<(Type, object), ForkIO<Unit>>> Running,
            Ref<Seq<GeometryBase>> Retired) builds,
        IO<Unit> refreshed)
        => from cached in IO.lift(() => builds.Made.Value)
           let expanded = Expanded(widget, cached, HashSet<(Type, object)>())
           let displayed = expanded.Drawing
           let shapes = displayed.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Built))
           let conditions = new Conditions(tolerances) { Fidelity = Fidelity.Draft }
           let jobs = expanded.Samples.Map(static sample => (sample.Key, Work: sample.Work.Map(static value => (Shapes: Seq<GeometryBase>(), Value: Some(value)))))
               + shapes.Map(built => (Key: (Type: typeof(Primitive.Built), built.Identity), Work: IO.lift(() => built.Make(conditions)).Flatten()
                   .Map(static made => (Shapes: made.Strict(), Value: Option<object>.None))))
           let wanted = toSeq(jobs.DistinctBy(static job => job.Key)).Strict()
           let identities = toHashSet(wanted.Map(static job => job.Key))
           let ready = toHashMap(toSeq(expanded.Samples.DistinctBy(static sample => sample.Key))
               .Choose(static sample => sample.Ready.Map(value => (sample.Key, (Shapes: Seq<GeometryBase>(), Value: Some(value))))))
           from running in builds.Running.ValueIO
           let stale = toSeq(running.AsIterable()).Filter(row => !identities.Contains(row.Key)).Strict()
           from cancelled in stale.Traverse(static row => row.Value.Cancel).As()
           from prior in builds.Made.Exchange(held => held.Filter((key, _) => identities.Contains(key)))
           from retiring in builds.Retired.Exchange(held => held + toSeq(prior.AsIterable()).Filter(row => !identities.Contains(row.Key))
               .Bind(static row => row.Value.Shapes))
           from forked in wanted.Filter(job => !prior.ContainsKey(job.Key) && !ready.ContainsKey(job.Key) && !running.ContainsKey(job.Key))
               .MapM(job => Forked(job, builds.Made, refreshed))
           from tracked in builds.Running.SwapIO(active => active.RemoveRange(stale.Map(static row => row.Key))
               .AddOrUpdateRange(forked))
           select displayed with {
               Samples = [],
               AwaitingSamples = wanted.Exists(job => !cached.ContainsKey(job.Key) && !ready.ContainsKey(job.Key)),
               Parts = displayed.Parts.Map(part => part with {
                   Primitives = part.Primitives.Bind(primitive => primitive switch {
                       Primitive.Built { Identity: var identity } => cached.Find((typeof(Primitive.Built), identity)).Map(static product => product.Shapes).IfNone(Seq<GeometryBase>())
                           .Map(static geometry => (Primitive)new Primitive.Geometry(geometry)),
                       _ => Seq(primitive),
                   }),
               }).Strict(),
           };

    private static IO<((Type Type, object Identity) Key, ForkIO<Unit> Fork)> Forked(
        ((Type Type, object Identity) Key, IO<(Seq<GeometryBase> Shapes, Option<object> Value)> Work) job,
        Ref<HashMap<(Type, object), (Seq<GeometryBase> Shapes, Option<object> Value)>> results, IO<Unit> refreshed)
        => Scopes.Forked(job.Work.Ensuring(outcome => results.Exchange(held => held.AddOrUpdate(job.Key, outcome.IfFail(default((Seq<GeometryBase>, Option<object>)))))
            .Map(unit) >> IO.lift(() => outcome.Match(
                Succ: static _ => unit,
                Fail: static error => error.Is(Errors.Cancelled) ? unit : Session.Failed(error, nameof(Widget.Deferred)))) >> refreshed)
            .Try().runFin.As().Map(unit)).Map(fork => (job.Key, fork));

    private static (Widget Drawing, Seq<Widget.Sample> Samples) Expanded(Widget widget,
        HashMap<(Type, object), (Seq<GeometryBase> Shapes, Option<object> Value)> cached, HashSet<(Type, object)> path)
        => widget.Samples.Filter(sample => !path.Contains(sample.Key)).Fold((Drawing: widget with { Samples = [] }, Samples: Seq<Widget.Sample>()),
            (current, sample) => {
                (Widget drawing, Seq<Widget.Sample> samples) = Expanded(sample.Project(cached.Find(sample.Key).Bind(static held => held.Value) | sample.Ready),
                    cached, path.Add(sample.Key));
                return (current.Drawing + drawing, current.Samples.Add(sample) + samples);
            });

    // --- [MOTION]

    private static IO<Unit> Inspect(RhinoDoc document, Eto.Forms.Keys key, WidgetSource<TState>.State source)
        => IO.lift(() => Optional(RhinoEtoApp.MainWindowForDocument(document))).Bind(window => window.Map(control => {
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
                Eto.Forms.Keys.None => HostEvent.Empty<bool>(),
                _ when (key & Eto.Forms.Keys.KeyMask) is Eto.Forms.Keys.None => HeldKeys.Changed.Choose(_ => Some(ModifiersHeld()))
                    + HostEvent.Of(source.ObservedHover).Choose(_ => Some(ModifiersHeld())),
                _ => pressed + hovered,
            };
            HostEvent<bool> away = (HostEvent.Of<EventArgs>(handler => control.LostFocus += handler, handler => control.LostFocus -= handler).Signal() + HeldKeys.Escaped)
                .Choose(static _ => Some(value: false));
            return (keys + away).Distinct(static _ => unit, static held => held).Within(held => source.Inspecting.SwapIO(_ => held).Map(unit));
        }).IfNone(unitIO)).OnMainThread;

    private static IO<Unit> Following(RhinoDoc document, Guid owner, Atom<Option<Transform>> motion)
        => HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PostDrawObjects += handler, static handler => DisplayPipeline.PostDrawObjects -= handler)
            .Choose(args => args.Viewport.ParentView?.Document?.RuntimeSerialNumber == document.RuntimeSerialNumber
                ? Some(document.Objects.FindId(owner) is { HasDynamicTransform: true } item && item.GetDynamicTransform(out Transform moved) ? moved : Transform.Identity)
                : None)
            .Distinct(static _ => unit, static frame => frame)
            .PerTurn().Within(frames => motion.SwapIO(_ => frames.Last.Filter(static frame => !frame.IsIdentity)).Map(unit));

    private static IO<Widget> Moving(RhinoDoc document, WidgetHost.Overlay host, Func<RhinoViewport, Widget> draw)
        => WidgetHost.Resolve(host, document).Map(views => Monoid.combine(views.Map(view => draw(view.Viewport).In(view.Viewport)))).Bracket();

    private static IO<Unit> Witness(Store<TState> store, Atom<Widget> visible, RhinoDoc document, TimingCurve leave, Func<TState, TState, Widget> draw)
        => from first in store.Now
           from settled in atomIO(first.Targets.Head)
           from watched in (HostEvent.Of(store.Changed).Choose(static snapshot => Some(Some(snapshot)))
                   + HostEvent.Of<DrawEventArgs>(static handler => DisplayPipeline.PostDrawObjects += handler, static handler => DisplayPipeline.PostDrawObjects -= handler)
                       .Choose(args => args.Viewport.ParentView?.Document?.RuntimeSerialNumber == document.RuntimeSerialNumber ? Some(Option<Snapshot<TState>>.None) : None))
               .Within(change => change.Match(
                   Some: snapshot => from before in settled.ValueIO
                                     let next = snapshot.Targets.Head
                                     let picture = from prior in before
                                                   from current in next
                                                   where snapshot.Held.IsNone
                                                   let drawn = draw(prior, current)
                                                   where !drawn.Parts.IsEmpty
                                                   select drawn.Styled(new WidgetStyle { Leave = leave })
                                     from kept in when(snapshot.Held.IsNone, settled.SwapIO(_ => next).Map(unit)).As()
                                     select (Func<Widget, Option<Widget>>)(_ => snapshot.Held.IsSome ? Some(Widget.Empty) : picture),
                   None: static () => IO.pure<Func<Widget, Option<Widget>>>(static current => current.Parts.IsEmpty ? None : Some(Widget.Empty)))
                   .Bind(replaced => IO.lift(() => visible.SwapMaybe(replaced)).Map(unit)))
           select watched;

    // --- [DRAFTS]

    private static IO<Unit> Drafts(Func<Option<TState>, IO<Unit>> drafted, Store<TState> store)
        => from drafting in atomIO(value: false)
           from cleared in Scopes.Released(drafting.ValueIO.Bind(held => held ? drafted(None) : unitIO))
           from followed in HostEvent.Of(store.Changed).Within(snapshot =>
               from prior in drafting.ValueIO
               from held in drafting.SwapIO(_ => snapshot.Held.IsSome)
               from sent in (prior, held) switch {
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
                let stroke = Stroked(ready.IsSome ? Commands : [], ready.IsSome ? armed.Value : [], key,
                    s_modifiers.Filter(row => held.HasFlag(row.Key)).Fold(KeyModifiers.None, static (modifiers, row) => modifiers | row.Modifier))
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
        Seq<(Command<TState> Command, Shortcut Keys)> struck = armed.Filter(row => row.Pending with { Key = key, Modifiers = modifiers } == row.Pending)
            .Map(static row => (row.Command, Keys: (Shortcut)row.Pending)) switch {
                { IsEmpty: true } => commands.Choose(command => command.Keys.Filter(keys => keys with { Key = key, Modifiers = modifiers } == keys)
                    .Map(keys => (Command: command, Keys: keys))),
                var continued => continued,
            };
        return (struck.Filter(static row => row.Keys is not Shortcut.Pressed { Then.IsSome: true }).Map(static row => row.Command),
            struck.Choose(static row => row.Keys is Shortcut.Pressed { Then: var then } ? then.Map(rest => (row.Command, rest)) : None));
    }

    private static readonly Seq<(HeldKey Key, KeyModifiers Modifier)> s_modifiers = [
        (HeldKey.Command, KeyModifiers.Primary), (HeldKey.Option, KeyModifiers.Option), (HeldKey.Shift, KeyModifiers.Shift), (HeldKey.Control, KeyModifiers.Control),
    ];

    private sealed record Pressing(StateSource<TState> Source, TState State) : CommandReader<TState, IO<Unit>> {
        public override IO<Unit> Read(Update<TState> change) => Source.Write(new Commit<TState>(change.Name.IfNone(typeof(TState).Name), change.Apply));

        public override IO<Unit> Read(Operation<TState> effect) => IO.lift(effect.Effect(State)).Bind(static run => run);

        public override IO<Unit> Read<T>(Offer<TState, T> offer)
            => offer.Offered(State).Head.Map(item => Source.Write(new Commit<TState>(offer.Name.IfNone(typeof(TState).Name), state => offer.Apply(state, item)))).IfNone(unitIO);
    }
}

public sealed record WidgetRequest<TState>(WidgetDefinition<TState> Definition, StateSource<TState> Source) : Request<TState> where TState : notnull {
    public WidgetRequest(WidgetDefinition<TState> definition, TState initial) : this(definition, StateSource.Held(initial)) { }

    public Option<Property<TState>> Holding { get; init; }

    private IO<TState> Now => Source.Read.Bind(static states => IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))));

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered)
        => Definition.Show(new WidgetSource<TState>.State(Source, new WidgetHost.Overlay { Document = Some(doc) }) { Held = Holding.Map(static value => value.Key) })
            .Bind(shown => Holding.Match(Some: value => Held(doc, asked, answered, value, shown), None: () => Asking(doc, asked, answered, shown)))
            .Bracket();

    // --- [HOLDING]

    private IO<T> Held<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, Property<TState> value, ShownWidget shown)
        => from widget in shown.Defined
           from target in IO.lift((from part in widget.Parts.Find(part => part.Keyed == Some(value.Key) && part.Input is PartInput.Hold)
                                   from bound in part.Input.Held
                                   select (Part: part, Bound: bound)).ToFin(Fault.Of(RhinoReason.Missing, value.Key)))
           from requested in target.Part.Held(doc, ScalarScope.Still, PickMoment.Press, shown.Together)
           from held in IO.lift(requested.ToFin(Fault.Of(RhinoReason.Missing, value.Key)))
           from begun in shown.Together(target.Part.Moved(ScalarScope.Still, target.Part.Anchor(ScalarScope.Still), EditPhase.Begin))
           from answer in held.Request.Ask(
               doc,
               asked with { Accepts = asked.Accepts with { Values = asked.Accepts.Values + target.Bound.Read(new Typing<T>(target.Bound, Now.Bind(answered))) } },
               pick => held.Commit(pick).Bind(_ => Now).Bind(answered))
           select answer;

    private sealed record Typing<T>(Bound Value, IO<T> Answered) : IShapeReader<Seq<AcceptedValue<T>>> {
        public Seq<AcceptedValue<T>> Read<TValue>() where TValue : notnull
            => Value is Bound<TValue> typed && typed.InBaseCoordinates() is { Domain: Domain<TValue>.Measured domain } basis
                ? [AcceptedValue.Of(domain, value => Kept(basis, value), basis.Value)]
                : [];

        private IO<T> Kept<TValue>(Bound<TValue> typed, TValue value) where TValue : notnull => typed.Write(EditPhase.Commit, value).Bind(_ => Answered);
    }

    // --- [ASKING]

    internal IO<TState> Asked(RhinoDoc doc) => Prompt.Of("Press Enter when done", this).Ask(doc);

    private IO<T> Asking<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, ShownWidget shown)
        => asked.Run(
            doc,
            static () => new GetPoint(),
            static (getter, _) => IO.lift(() => getter.AcceptNothing(enable: true)).Map(_ => getter.Get(onMouseUp: false)),
            getter => [
                new Route<T>(GetResult.Nothing, Now.Bind(answered)),
                new Route<T>(GetResult.Point, Optional(getter.View()).ToFin(Fault.Of(RhinoReason.Missing, nameof(GetPoint.View)))
                    .Match(Succ: view => shown.Pressed(doc, view.ActiveViewport, getter.Point2d()), Fail: IO.fail<Unit>)
                    .Bind(_ => Asking(doc, asked, answered, shown))),
            ]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class WidgetSource {
    public static WidgetSource<TState>.Following Following<TState>(CustomObjectDefinition<TState> objects) where TState : notnull
        => new(owner => objects.State(owner).IsSucc, (doc, id) => new WidgetSource<TState>.State(objects.Selected(doc, Some(id)), new WidgetHost.Grips(doc, id)) {
            Responses = new() { Replaced = Some<Func<TState, Fidelity, IO<RhinoObject>>>((state, fidelity) => objects.Construct(doc, state, Some(fidelity))) },
        });
}
