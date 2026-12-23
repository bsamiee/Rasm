using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Eto.Forms;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Drawing;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.Display;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class OverlayHost<TState> where TState : notnull {
    private sealed record Contact(uint Document, uint View, Guid Viewport, WidgetPart Part, Point3d Anchor, Option<Point3d> Surface,
        Option<(Point2d Client, double Dpi)> Pointer, ScalarScope Scope, Option<Point3d> Image) {
        internal bool Same(Contact other) => View == other.View && Viewport == other.Viewport && DisplayIdentity.Same(Part, other.Part);
    }

    private sealed record Capture(Contact Contact, bool Modal, object Request, Option<Key> Mark);

    private enum Activation { Gesture, Click, Alternate }

    private readonly WidgetSource<TState>.State _source;
    private readonly RhinoDoc _document;
    private readonly IO<(Widget Widget, WidgetState<TState> State)> _defined;
    private readonly Action<Widget, WidgetState<TState>> _adopted;
    private readonly Atom<Seq<CameraPicture>> _pictures;
    private readonly Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> _readiness;
    private readonly Atom<ViewportFrame> _current;
    private readonly EditSamples _edits;
    private readonly Ref<Option<Contact>> _hovered = Ref(Option<Contact>.None);
    private readonly Ref<Option<Capture>> _pressed = Ref(Option<Capture>.None);
    private readonly Ref<Option<Owned<Unit>>> _grips = Ref(Option<Owned<Unit>>.None);
    private readonly Ref<HashSet<(Guid Id, uint View)>> _ports = Ref(HashSet<(Guid, uint)>());
    private readonly Ref<KeyModifiers> _modifiers = Ref(KeyModifiers.None);
    private readonly Paintings _paintings;
    private readonly WidgetFocus _focus;
    private readonly Lazy<PartControl> _control;
    private readonly IScopedCache<Paintings.RasterArea, DisplayBitmap> _bitmaps
        = new ConcurrentLruBuilder<Paintings.RasterArea, DisplayBitmap>().WithCapacity(64).AsScopedCache().WithAtomicGetOrAdd().Build();
    private bool _closed;
    private bool _navigated;

    private OverlayHost(WidgetSource<TState>.State source, RhinoDoc document,
        IO<(Widget Widget, WidgetState<TState> State)> defined, Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> readiness,
        Widget first, WidgetState<TState> state, Func<ThemeKey, Fin<Unicolour>> palette, Paintings paintings, EditSamples edits,
        Action<Widget, WidgetState<TState>> adopted) {
        (_source, _document, _defined, _pictures, _readiness, _paintings, _edits) = (source, document, defined, pictures, readiness, paintings, edits);
        _adopted = adopted;
        _focus = new WidgetFocus(source.Focus);
        _control = new(() => new PartControl(this) { BoundToActiveView = ActiveView, DisplayOrder = 1 });
        Scope = edits.Scoped(ScalarScope.Resting((part, state) => Stated(None, part, state), () => _modifiers.Value, 1d) with {
            Control = (pane, control, at) => source.Controls.Value.Find((pane, control)).Map(box =>
                new Point3d(box.Left + box.Width * (float)at.X, box.Top + box.Height * (float)at.Y, 0d)).IfNone(Point3d.Unset),
        });
        _current = Atom(Frame(first, state, palette, new object()));
    }

    private ViewportFrame Frame(Widget widget, WidgetState<TState> state, Func<ThemeKey, Fin<Unicolour>> palette, object request)
        => new(_document, widget, state.Presence, palette, Scope, _source.Pointer,
            (viewport, part, style) => Stated(Some(viewport), part, style), state.Theme, state.Shaping, Presented, request);

    private Widget Shown => _current.Value.Shown;

    private WidgetPresence Presence => _current.Value.Presence;

    private ScalarScope Scope { get; }

    private bool Stated(Option<Guid> viewport, WidgetPart part, WidgetStyleState state)
        => state.Lowered switch {
            rhino_style_state.hover => Matches(_hovered.Value, viewport, part),
            rhino_style_state.pressed => Matches(_pressed.Value.Map(static held => held.Contact), viewport, part),
            rhino_style_state.focused => part.Group.IfNone(part) is var owner && _current.Value.Live(owner)
                && _source.Focus.Value.Exists(held => viewport.ForAll(held.Viewport.Equals) && owner.StableTarget == Some(held.Target)),
            rhino_style_state.disabled => !(Presence.Enabled && part.Enabled && part.Group.ForAll(static group => group.Enabled))
                || part.Input.Held.Exists(static bound => !bound.Settable),
            rhino_style_state.selected => Selected(part) || part.Group.Exists(Selected),
            rhino_style_state.faulted => Matches(_pressed.Value.Map(static held => held.Contact), viewport, part)
                && part.Input.Held.Exists(static bound => bound.Refused.IsSome),
            rhino_style_state.idle => false,
        };

    private static bool Selected(WidgetPart part)
        => part.Input is PartInput.Choose choose && BoundComponents.For(choose.Of).ToOption()
            .Bind(static codec => codec.Values.Head).Exists(value => Scalar.Equal(value, choose.Value));

    private static bool Matches(Option<Contact> held, Option<Guid> viewport, WidgetPart part)
        => held.Exists(active => viewport.ForAll(active.Viewport.Equals)
            && DisplayIdentity.Same(active.Part.Group.IfNone(active.Part), part.Group.IfNone(part)));

    // --- [HOSTING]

    internal Seq<WidgetPart> GripParts => Shown.Parts.Filter(_current.Value.Live);
    internal object Request => _current.Value.Request;

    internal static IO<(OverlayHost<TState> Host, ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source,
        RhinoDoc document, (Widget Widget, WidgetState<TState> State) first, IO<(Widget Widget, WidgetState<TState> State)> defined,
        Atom<Seq<CameraPicture>> pictures, Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> readiness, Func<Widget, WidgetNeeds> unserved, IO<Unit> retire,
        EditSamples edits, Action<Widget, WidgetState<TState>> adopted)
        => Scopes.Serialized<(OverlayHost<TState> Host, ShownWidget Shown, IO<Unit> Refreshed)>(serialize =>
           from scope in IO.env
           from palette in Paletted
           let paintings = new Paintings()
           from painted in paintings.Mounted(first.Widget, first.State.Theme, source.Session.Value, readiness.Value)
           let host = new OverlayHost<TState>(source, document, defined, pictures, readiness, painted.Widget, first.State, palette, paintings, edits, adopted)
           let refreshWith = fun((Func<object> request) =>
               serialize((host.Refreshed(request) >> unless(host._pressed.ValueIO.Map(static held => held.IsSome), retire).As()).Scoped(Some(scope))))
           from watched in HeldKeys.Changed.Within(host.Modified)
           from keys in HeldKeys.Read
           from modified in host._modifiers.Exchange(_ => HeldKeys.Modifiers(keys))
           from published in host.Pictures(host._current.Value, painted.Pictures)
           from bound in source.Host is WidgetHost.Overlay overlay ? host.Bind(overlay) : unitIO
           from accepted in IO.lift(() => adopted(first.Widget, first.State))
           select ((host, new ShownWidget(IO.lift(() => Volatile.Read(ref host._closed) ? BoundingBox.Empty : host._current.Value.Bounds).OnMainThread, unserved(painted.Widget)) {
               Targets = IO.lift(() => host.Shown.Targets(host.Scope)),
               ViewBounds = viewport => IO.lift(() => host.BoundsIn(viewport)).OnMainThread,
               ViewInput = viewport => IO.lift(() => host.AcceptsInput(viewport)).OnMainThread,
               Presented = IO.lift(() => host.Presentation(host._current.Value.Request)),
               Refreshed = IO.lift(static () => new object()).Bind(request => refreshWith(() => request).Map(_ => host.Presentation(request))),
               CurrentNeeds = IO.lift(() => unserved(host.Shown)),
               Defined = IO.lift(() => host.Shown),
               IsAdopting = () => host.Shown.AwaitingSamples,
               Painted = pipeline => IO.lift(() => Volatile.Read(ref host._closed) ? unit : host._current.Value.Paint(pipeline)),
               Edits = Some(edits),
               Pressed = (doc, viewport, at) => host.Hit(viewport, new Point2d(at.X, at.Y), viewport.ParentView?.DisplayPipeline?.DpiScale ?? 1d, capture: true)
                   .Match(Some: hit => host.Run(doc, hit, Activation.Click), None: static () => unitIO),
           }, refreshWith(() => host._current.Value.Request)), host.Closed));

    private IO<Unit> Closed
        => (IO.lift(() => Volatile.Write(ref _closed, true)) >> Cancelled(static _ => true).Map(unit)).Ensuring(IO.lift(() => {
            _ = RetireNavigation();
            _ = Hovered(None);
            _ = _pictures.Swap(static _ => []);
            _bitmaps.Clear();
        }).OnMainThread);

    private Unit RetireNavigation() {
        _navigated = false;
        return _focus.Release();
    }

    private IO<Unit> Bind(WidgetHost.Overlay overlay)
        => from scoped in when(overlay.Restricted, Scoped(overlay)).As()
           from watched in overlay.Changed.Within(_ => overlay.Restricted ? Scoped(overlay) : Reconciled)
           from closing in DocumentEvents.Closing.Marks().Within(Departed)
           from navigated in HostEvent.Of(_source.Focus).Within(focus => IO.lift(() => {
               _navigated = _pressed.Value.IsNone && focus.Exists(held => Focuses(held.Viewport, held.Target));
               return _navigated ? Hovered(None) : unit;
           }))
           from escaped in HeldKeys.Escaped.Within(_ => Seq(
               Cancelled(static _ => true),
               IO.lift(static () => !Optional(RhinoDoc.ActiveDoc).Exists(WidgetShortcuts.Accepts)),
               IO.lift(() => Optional(RhinoDoc.ActiveDoc).Map(WidgetShortcuts.ViewportOf).Filter(AcceptsInput)
                       .Bind(active => Shown.Menus.Filter(menu => menu.View == active).Last))
                   .Bind(static open => open.Traverse(static menu => MainLoop.Post(menu.Close.Ran([], Point3d.Unset))).As())
                   .Map(static dismissed => dismissed.IsSome),
               IO.lift(_focus.Release).Map(static _ => true)).ExistsM(identity).Map(unit).OnMainThread)
           from pointed in Register(_control.Value)
           from grips in Regripped
           from drawn in new ViewConduit(
                new ConduitChannel.Drawn(FrameStage.AfterObjects, args => Draw(args, FrameStage.AfterObjects, None)),
                new ConduitChannel.Drawn(FrameStage.Overlay, args => Draw(args, FrameStage.Overlay, Some(value: false))),
                new ConduitChannel.Drawn(FrameStage.Foreground, args => Draw(args, FrameStage.Overlay, Some(value: true)))).Enable(new Redraw.AllViews(Deferred: true))
           select unit;

    private IO<Unit> Scoped(WidgetHost.Overlay overlay)
        => (from ports in overlay.Sites
            from previous in _ports.Exchange(_ => ports)
            from reconciled in Reconciled
            from repainted in when(ports != previous, Redrawn(toSeq(ports.Union(previous)).Map(static site => site.View))).As()
            select unit).OnMainThread;

    private IO<Unit> Departed(uint document)
        => IO.lift(() => Hovered(_hovered.Value.Filter(hovered => hovered.Document != document)))
            >> Cancelled(contact => contact.Document == document).Map(unit);

    private IO<Unit> Reconciled
        => IO.lift(() => _source.Focus.Value.Filter(held => Focuses(held.Viewport, held.Target)).Match(
                Some: held => _focus.Claim(held.Viewport, held.Target),
                None: () => {
                    _navigated = false;
                    return _focus.Retain(Focuses);
                }))
            >> IO.lift(() => Hovered(_hovered.Value.Bind(CurrentHover)))
            >> Cancelled(contact => !Accepted(contact)).Map(unit);

    private IO<Unit> Modified(HeldKey keys) {
        KeyModifiers next = HeldKeys.Modifiers(keys);
        return _modifiers.Exchange(_ => next).Bind(previous => when(next != previous, Repainted).As());
    }

    private IO<Unit> Repainted => _source.Host switch {
        WidgetHost.Overlay { Restricted: true } => Redrawn(toSeq(_ports.Value).Map(static site => site.View)),
        WidgetHost.Overlay overlay => overlay.Documents.Bind(static documents => documents.IterM(static doc => Commits.Drawn(doc, new Redraw.AllViews(Deferred: true), unitIO))),
        WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips or WidgetHost.Drawn => Commits.Drawn(_document, new Redraw.AllViews(Deferred: true), unitIO),
    };

    private static IO<Unit> Redrawn(Seq<uint> views)
        => IO.lift(() => views.Distinct().Choose(serial => Optional(RhinoView.FromRuntimeSerialNumber(serial)))
            .Iter(static view => view.Redraw())).OnMainThread;

    private static IO<Func<ThemeKey, Fin<Unicolour>>> Paletted
        => RhinoTheme.HostPalette.Map(static palette => (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))));

    private bool ActiveView => _source.Host is WidgetHost.Overlay { View: ViewScope.Active or ViewScope.One { Target: ViewportTarget.Active } };

    private IO<Unit> Register(UserInterfaceObjectBase item)
        => Scopes.Acquired(Calls.Accepted(() => _source.Host is WidgetHost.Overlay { Document.IsNone: true }
            ? item.RegisterForAllDocuments()
            : _document.ViewUserInterface.Add(item)), _ => IO.lift(item.Unregister)
                .Ensuring(IO.lift(() => Optional(item as GripUserInterfaceObject).Iter(static grip => grip.Constrain(curve: null))))
                .OnMainThread).OnMainThread;

    private IO<Unit> Regripped => (_source.Host, Presence, _pressed.Value.IsSome) switch {
        (WidgetHost.Overlay { Viewports.IsNone: true, Viewport.IsNone: true } overlay, { Visible: true, Enabled: true }, false) when !overlay.Restricted || ActiveView =>
            Scopes.Replace(_grips, Shown.Parts.Filter(part => part.Viewport.IsNone && _current.Value.Live(part)).Choose(Gripped).IterM(grip => {
                grip.BoundToActiveView = ActiveView;
                return Register(grip);
            })),
        (WidgetHost.Overlay, { Visible: true, Enabled: true }, true) => unitIO,
        (WidgetHost.Overlay or WidgetHost.DocumentObject or WidgetHost.Unselectable or WidgetHost.Grips or WidgetHost.Drawn, _, _) => Scopes.Clear(_grips),
    };

    private IO<Unit> Refreshed(Func<object> request)
        => (from token in IO.lift(request)
            from defined in _defined
            from painted in _paintings.Mounted(defined.Widget, defined.State.Theme, _source.Session.Value, _readiness.Value)
            from palette in Paletted
            let frame = Frame(painted.Widget, defined.State, palette, token)
            from installed in _current.SwapIO(_ => frame)
            from accepted in IO.lift(() => _adopted(defined.Widget, defined.State))
            from published in Pictures(frame, painted.Pictures)
            let images = toHashSet(painted.Widget.Parts.Bind(static part => part.Primitives.Choose(static primitive => primitive switch {
                Primitive.Image { Of: var image } => Some(image),
                Primitive.Inset.Pixels { Picture: var image } => Some<DisplayImage>(image),
                Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Samples or Primitive.Ruler
                    or Primitive.Shape or Primitive.Label or Primitive.Field or Primitive.Burst or Primitive.Inset.Model
                    or Primitive.Inset.Texture or Primitive.Painting or Primitive.Object or Primitive.Grip or CameraPicture => None,
            })))
            from retired in IO.lift(() => toSeq(_bitmaps.Keys).Filter(asset => asset.Asset.Source is { } image && !images.Contains(image))
                .Strict().Iter(asset => ignore(_bitmaps.TryRemove(asset))))
            from reconciled in Reconciled
            from placed in when(_source.Host is WidgetHost.Overlay, Regripped >> Repainted).As()
            select unit).OnMainThread;

    // --- [GRIPS]

    private Option<GripUserInterfaceObject> Gripped(WidgetPart part)
        => (part.Input switch {
            PartInput.Hold { Drag.Motions: [Motion.Translate { Axes: { Single: true } axes } translate] }
                => translate.Framed(Scope).ToOption().Map<GripUserInterfaceObject>(frame => new AxisGrip(this, part, axes.Along(frame)[0])),
            PartInput.Hold { Drag.Motions: [Motion.Rotate { Axes.Single: true } rotate] }
                => from circle in rotate.Turning(Scope, part.Anchor(Scope))
                   from view in Optional(_document.Views.ActiveView)
                   select (GripUserInterfaceObject)new TurnGrip(this, part, circle.Plane,
                       view.ActiveViewport.WorldToClient(circle.Center).DistanceTo(view.ActiveViewport.WorldToClient(circle.PointAt(0d))) / view.DisplayPipeline.DpiScale),
            PartInput.Hold { Drag: { Motions: [Motion.Along or Motion.Translate or Motion.Rotate] } drag } => Some<GripUserInterfaceObject>(new PointGrip(this, part, drag)),
            PartInput.Passive or PartInput.Press or PartInput.Choose or PartInput.Hold or PartInput.Enclose or PartInput.Carry => None,
        }).Map(grip => part.Primitives.Choose(static primitive => Optional(primitive as Primitive.Grip)).Head.Fold(grip, Dressed));

    private static GripUserInterfaceObject Dressed(GripUserInterfaceObject grip, Primitive.Grip spec) {
        spec.Marker.Iter(shape => grip.GripShape = shape);
        spec.Radius.Iter(radius => grip.GripRadius = radius);
        spec.Stroke.Iter(stroke => grip.GripStrokeWidth = stroke);
        grip.GripShapeRotationRadians = (float)spec.Rotation;
        _ = (grip, spec.Direction) switch {
            (DirectionGripUserInterfaceObject direction, { IsSome: true } marked) => marked.Iter(mark => {
                mark.Length.Iter(length => direction.DirectionLineLength = length);
                mark.Arrow.Iter(arrow => direction.ArrowShape = arrow);
                mark.ArrowRadius.Iter(radius => direction.ArrowRadius = radius);
                direction.OneWay = mark.OneWay;
                direction.GripPointVisible = mark.PointShown;
            }),
            _ => unit,
        };
        return grip;
    }

    private IO<Unit> Begun(WidgetPart part, MouseState mouse)
        => IO.lift(() => AtMouse(mouse, (viewport, client) => {
            ScalarScope scope = _current.Value.Captured(viewport, client, mouse.DpiScale, part);
            return At(viewport, part, part.Anchor(scope), None, Some((client, (double)mouse.DpiScale)), scope, None);
        }).Filter(contact => _pressed.Value.IsNone && Accepted(contact))).Bind(contact => contact.Traverse(at =>
            Pressed(at, modal: false).Bind(held => Written(held, at.Anchor, EditPhase.Begin)
                .Ensuring(result => result.IsFail ? Finish(held, cancel: true) : unitIO))).As().Map(unit)).OnMainThread;

    private IO<Unit> Moved(WidgetPart part, Func<Point3d> resolve, EditPhase phase, MouseState mouse)
        => IO.lift(() => _pressed.Value.Filter(held => !held.Modal && DisplayIdentity.Same(held.Contact.Part, part))).Bind(held =>
            held.Traverse(capture => AtMouse(mouse, (viewport, _) => Conversions.Present(viewport.Id == capture.Contact.Viewport
                    && viewport.ParentView?.Document?.RuntimeSerialNumber == capture.Contact.Document, unit)).IsSome
                ? IO.lift(resolve).Bind(to => phase == EditPhase.Commit ? Commit(capture, () => Written(capture, to, phase))
                    : Written(capture, to, phase).Ensuring(outcome => outcome.IsFail ? Finish(capture, cancel: true) : unitIO))
                : phase == EditPhase.Commit ? Finish(capture, cancel: true) : unitIO).As().Map(unit)).OnMainThread;

    // --- [CAPTURES]

    private IO<Unit> Written(Capture capture, Point3d to, EditPhase phase)
        => capture.Contact is { Part.Input: PartInput.Hold { Drag: var drag } } contact
            ? _source.Together(drag.Moved(contact.Scope, contact.Anchor, to, phase, feedback: _edits.Feedback(capture), carriers: contact.Part.Motions))
            : unitIO;

    private IO<Capture> Pressed(Contact contact, bool modal)
        => from held in IO.lift(() => new Capture(contact, modal, _current.Value.Request, contact.Part.Input is PartInput.Hold
               ? contact.Part.HoverKey.Map(static key => key with { }) : None))
           from current in _pressed.Exchange(active => active.IsNone ? Some(held) : active)
           from acquired in IO.lift(Fault.Unless(current.IsNone, RhinoReason.Declined, contact.Viewport))
           from focused in IO.lift(() => contact.Part.StableTarget.Filter(_ => _current.Value.Live(contact.Part))
               .Match(Some: key => _focus.Claim(contact.Viewport, key), None: _focus.Release))
           from sampled in (_edits.Started([contact.Part], held) >> _source.Captured.SwapIO(_ => held.Mark).Map(unit))
               .Ensuring(outcome => outcome.IsFail ? Finish(held, cancel: true) : unitIO)
           select held;

    private IO<Unit> Finish(Capture capture, bool cancel)
        => Released(capture).Bind(released => released ? when(cancel, Written(capture, capture.Contact.Anchor, EditPhase.Cancel)).As()
            .Ensuring(_edits.Release(capture).Map(unit)) : unitIO);

    private IO<Unit> Commit(Capture capture, Func<IO<Unit>> publish)
        => IO.lift(() => Fault.Unless(Accepted(capture.Contact), RhinoReason.Declined, capture.Contact.Viewport)).Bind(_ => Released(capture))
            .Bind(released => released ? publish().Ensuring(outcome => outcome.IsFail && _pressed.Value.IsNone
                    ? Written(capture, capture.Contact.Anchor, EditPhase.Cancel) : unitIO).Ensuring(_edits.Release(capture).Map(unit))
                : IO.fail<Unit>(Fault.Of(RhinoReason.Declined, capture.Contact.Viewport)));

    private IO<bool> Released(Capture capture)
        => _pressed.Exchange(held => held.Exists(active => ReferenceEquals(active, capture)) ? None : held)
            .Bind(prior => prior.Exists(held => ReferenceEquals(held, capture))
                ? _source.Captured.SwapIO(current =>
                    current.Exists(key => capture.Mark.Exists(mark => ReferenceEquals(mark, key))) ? None : current).Map(static _ => true)
                : IO.pure(value: false));

    private IO<bool> Cancelled(Func<Contact, bool> matches)
        => IO.lift(() => (Disarmed: _control.IsValueCreated && _control.Value.Disarm(matches), Held: _pressed.Value.Filter(held => matches(held.Contact))))
            .Bind(ended => ended.Held.Traverse(held => Finish(held, cancel: true)).As().Map(_ => ended.Disarmed || ended.Held.IsSome)).OnMainThread;

    // --- [INPUT]

    private Option<Contact> Hit(RhinoViewport viewport, Point2d at, double dpi, bool observe = false, bool capture = false, Func<WidgetPart, bool>? accepts = null)
        => Shows(viewport) ? _current.Value.Hit(viewport, at, dpi, observe, capture, accepts)
            .Bind(hit => At(viewport, hit.Part, hit.Anchor, hit.Surface, Some((at, dpi)), hit.Scope, hit.Image)) : None;

    private static Option<Contact> At(RhinoViewport viewport, WidgetPart part, Point3d anchor, Option<Point3d> surface,
        Option<(Point2d Client, double Dpi)> pointer, ScalarScope scope, Option<Point3d> image)
        => viewport.ParentView is { Document: { } document } view
            ? Some(new Contact(document.RuntimeSerialNumber, view.RuntimeSerialNumber, viewport.Id, part, anchor, surface, pointer, scope, image)) : None;

    private static Option<T> InView<T>(Contact contact, Func<RhinoViewport, Option<T>> run) {
        using RhinoViewport? viewport = RhinoViewport.FromId(contact.Viewport);
        return viewport?.ParentView is { Document: { IsClosing: false } document } view
            && view.RuntimeSerialNumber == contact.View && document.RuntimeSerialNumber == contact.Document ? run(viewport) : None;
    }

    private bool Accepted(Contact contact)
        => InView(contact, viewport => Conversions.Present(Shows(viewport)
            && _current.Value.Accepts(viewport, part => DisplayIdentity.Same(contact.Part, part)), unit)).IsSome;

    private bool Focuses(Guid viewport, Key key) {
        using RhinoViewport? port = RhinoViewport.FromId(viewport);
        return port is not null && Shows(port) && _current.Value.Accepts(port, part => part.StableTarget == Some(key));
    }

    private Option<Contact> CurrentHover(Contact contact)
        => InView(contact, viewport => contact.Pointer.Bind(pointer =>
            Hit(viewport, pointer.Client, viewport.ParentView?.DisplayPipeline?.DpiScale ?? pointer.Dpi, observe: true)));

    private Option<BoundingBox> BoundsIn(Guid viewport) {
        using RhinoViewport? port = RhinoViewport.FromId(viewport);
        return port is not null && Shows(port) ? _current.Value.BoundsIn(port) : None;
    }

    private WidgetPresentation Presentation(object request) => new(
        viewport => _source.Host.Presentation(viewport, _document, () => !Volatile.Read(ref _closed) && ReferenceEquals(_current.Value.Request, request),
            view => (_source.Host is not WidgetHost.Overlay { Restricted: true } || _ports.Value.Contains((viewport, view)))
                && !Shown.AwaitingSamples && CameraPicture.ReadyIn(_pictures.Value, viewport, _readiness.Value)),
        IO.lift(() => Held(request)).Bind(held => held.Match(Some: active => Finish(active, cancel: true).Map(static _ => true), None: static () => IO.pure(value: false))).OnMainThread,
        () => Held(request).IsSome);

    private Option<Capture> Held(object request) => _pressed.Value.Filter(held => ReferenceEquals(held.Request, request));

    private bool AcceptsInput(Guid viewport) {
        using RhinoViewport? port = viewport == Guid.Empty ? null : RhinoViewport.FromId(viewport);
        return port is not null && Shows(port) && Presence is { Visible: true, Enabled: true };
    }

    private Unit Hovered(Option<Contact> pointed) {
        Option<Contact> prior = _hovered.Value;
        Option<Contact> hovered = pointed.Filter(hit => _pressed.Value.ForAll(held => held.Contact.Same(hit)));
        _ = _hovered.Swap(_ => hovered);
        _ = Publish(_source.HoverView, static hit => hit.Part.HoverKey.Map(_ => hit.Viewport));
        return Publish(_source.ObservedHover, static hit => hit.Part.HoverKey);

        Unit Publish<T>(Atom<Option<T>> observed, Func<Contact, Option<T>> read) {
            (Option<T> last, Option<T> next) = (prior.Bind(read), hovered.Bind(read));
            return next == observed.Value || (next.IsNone && last != observed.Value) ? unit : ignore(observed.Swap(_ => next));
        }
    }

    private bool Eligible(RhinoDoc doc, Contact contact)
        => doc.RuntimeSerialNumber == contact.Document && _pressed.Value.IsNone && Accepted(contact);

    private IO<Unit> Run(RhinoDoc doc, Contact contact, Activation activation)
        => IO.lift(() => Eligible(doc, contact)).Bind(eligible => eligible ? RunAccepted(doc, contact, activation) : unitIO);

    private IO<Unit> RunAccepted(RhinoDoc doc, Contact contact, Activation activation) {
        WidgetPart part = contact.Part;
        string prompt = (part.Tooltip | part.Input.Held.Map(static bound => bound.Name)).IfNone(typeof(TState).Name);
        Point3d at = (contact.Image || contact.Surface).IfNone(contact.Anchor);
        IO<Unit> Perform(Capture capture) => (activation switch { Activation.Alternate => part.Secondary, Activation.Click => part.Click, Activation.Gesture => None }).Match(
            Some: edit => Commit(capture, () => edit.Invoke([], at, Some(contact.Viewport))),
            None: () => activation is Activation.Alternate ? unitIO : part.Input switch {
                PartInput.Press { Run: var edit } => Commit(capture, () => edit.Invoke([], at, Some(contact.Viewport))),
                PartInput.Choose { Of: var bound, Value: var value } => Commit(capture, () => _source.Together(IO.lift(BoundComponents.For(bound)
                    .Bind(codec => codec.Written([value], EditPhase.Commit))).Bind(static write => write))),
                PartInput.Hold => part.Held(doc, contact.Scope, PickMoment.Release, _source.Together, _source.Theme.Value,
                        feedback: _edits.Feedback(capture), contact: contact.Pointer.Map(pointer => (contact.Viewport, pointer.Client, pointer.Dpi, contact.Surface)),
                        anchor: Some(contact.Anchor)).Bind(held => held.Match(
                            Some: request => Prompt.Of(prompt, request.Request, pick => Commit(capture, () => request.Commit(pick))).Ask(doc),
                            None: static () => unitIO)).Bracket(),
                PartInput.Enclose { Members: var members } => Prompt.Of(prompt, new WindowRequest(WindowShape.Rectangle), IO<Unit> (WindowPick pick) =>
                    Commit(capture, () => pick.At.Match(
                        Left: static IO<Unit> (System.Drawing.Point _) => unitIO,
                        Right: IO<Unit> (Rectangle area) => pick.View.Filter(view => view.Viewport is ViewportTarget.Id id && id.ViewportId == contact.Viewport)
                        .Map(view => Viewports.With(doc, view.Viewport, held => _source.Together(members
                            .Map(member => (Member: member, Client: held.Viewport.WorldToClient(member.At.Value(contact.Scope))))
                            .Filter(row => area.Contains(System.Drawing.Point.Round(new PointF((float)row.Client.X, (float)row.Client.Y))))
                            .IterM(row => row.Member.Flag.Write(EditPhase.Commit, value: true))))).IfNone(unitIO)))).Ask(doc),
                PartInput.Carry { Drop: var drop, Onto: var onto } => Prompt.Of(prompt, new ObjectRequest(onto) { End = new SelectionEnd.OnEnter() }, picked =>
                    Commit(capture, () => picked.Head.Map(target => drop.Invoke(picked, target.SelectionPoint(), Some(contact.Viewport))).IfNone(unitIO))).Ask(doc),
                PartInput.Passive => unitIO,
            });
        return Pressed(contact, activation is not Activation.Alternate && (activation is not Activation.Click || part.Click.IsNone)
            && (part.Input is PartInput.Hold or PartInput.Enclose or PartInput.Carry))
            .Bind(held => Perform(held).Ensuring(outcome => Finish(held, cancel: outcome.IsFail)));
    }

    private static Option<T> AtMouse<T>(MouseState mouse, Func<RhinoViewport, Point2d, Option<T>> run)
        => Optional(mouse.View).Bind(view => {
            PointF device = mouse.DeviceLocation;
            Point2d at = new(device.X, device.Y);
            return view is RhinoPageView page
                ? Conversions.Rows(page.GetDetailViews()).Map(static detail => detail.DetailGeometry.Viewport.Id).Add(view.MainViewport.Id)
                    .Distinct().Bind(Matching).Take(2).Strict() is [var matching] ? InViewport(matching.Viewport, matching.Client) : None
                : run(view.MainViewport, at);

            Seq<(Guid Viewport, Point2d Client)> Matching(Guid id) {
                using RhinoViewport? viewport = RhinoViewport.FromId(id);
                return viewport is null ? [] : Viewports.Screen(viewport).Map(screen => Seq(at, Viewports.ToLocal(screen.Port, at)).Distinct()
                    .Filter(client => ViewportFrame.Contains(viewport, screen, client) && MouseRay(viewport, client, mouse.FrustumLine))
                    .Map(client => (id, client)).Strict()).IfNone([]);
            }

            Option<T> InViewport(Guid id, Point2d client) {
                using RhinoViewport? viewport = RhinoViewport.FromId(id);
                return viewport is not null ? run(viewport, client) : None;
            }
        });

    private static bool MouseRay(RhinoViewport viewport, Point2d local, Line actual)
        => (from candidate in Viewports.Sight(viewport, Viewports.ToParent(viewport.Bounds, local))
            from reported in Viewports.Sight(actual, viewport.CameraZ)
            let scale = double.Max(1d, candidate.Length)
            where candidate.From.DistanceTo(reported.From) <= scale * RhinoMath.SqrtEpsilon
                && candidate.To.DistanceTo(reported.To) <= scale * RhinoMath.SqrtEpsilon
            select unit).IsSome;

    // --- [DRAWING]

    private bool Shows(RhinoViewport viewport)
        => !Volatile.Read(ref _closed) && Optional(viewport.ParentView).Exists(view => _source.Host is WidgetHost.Overlay overlay
            ? overlay.Includes(view) && (!overlay.Restricted || _ports.Value.Contains((viewport.Id, view.RuntimeSerialNumber)))
            : view.Document?.RuntimeSerialNumber == _document.RuntimeSerialNumber);

    private IO<Unit> Pictures(ViewportFrame frame, Seq<CameraPicture> pictures) {
        Func<DisplayPipeline, FrameStage, Seq<CameraAperture>, IO<Unit>> published = (pipeline, stage, apertures) =>
            ReferenceEquals(_current.Value, frame) ? frame.Published(pipeline, stage, apertures) : unitIO;
        return _pictures.SwapMaybeIO(prior => prior.IsEmpty && pictures.IsEmpty ? None : Some(pictures.Map(picture => picture with {
            Published = published,
            Serves = pipeline => ReferenceEquals(_current.Value, frame) && Shows(pipeline),
        }).Strict())).Map(unit);
    }

    private void Draw(DrawEventArgs args, FrameStage stage, Option<bool> complete)
        => ignore(args.Display is { } pipeline && complete.ForAll(expected => FrameStage.Completes(pipeline) == expected) && Shows(pipeline, args.RhinoDoc)
            ? _current.Value.Paint(pipeline, Some(stage)) : unit);

    private bool Shows(DisplayPipeline pipeline, RhinoDoc? document = null)
        => pipeline.Viewport is { } viewport && (Shows(viewport)
            || (!Volatile.Read(ref _closed) && FrameStage.Completes(pipeline) && viewport.ParentView is null
                && _source.Host is WidgetHost.Overlay overlay
                && (document is null || overlay.Document.ForAll(doc => doc.RuntimeSerialNumber == document.RuntimeSerialNumber))
                && (!overlay.Restricted || _ports.Value.Exists(site => site.Id == viewport.Id))));

    private Unit Presented(Paintings.Asset asset, DisplayPipeline pipeline, Rectangle area) {
        Rectangle visible = pipeline.Viewport is { } viewport ? Rectangle.Intersect(area, viewport.Bounds) : Rectangle.Empty;
        return Volatile.Read(ref _closed) || visible is not { Width: > 0, Height: > 0 } ? unit : Draw();

        Unit Draw() {
            Paintings.RasterArea raster = new(asset, area.Size, new Rectangle(visible.X - area.X, visible.Y - area.Y, visible.Width, visible.Height));
            return (FrameStage.Completes(pipeline) ? raster.Bitmap().Map(owned => {
                using (owned)
                    return DrawBitmap(owned, pipeline, visible);
            }) : Try.lift(() => {
                using Lifetime<DisplayBitmap> owned = _bitmaps.ScopedGetOrAdd(raster, static key => new Scoped<DisplayBitmap>(key.Bitmap().ThrowIfFail()));
                return Volatile.Read(ref _closed) ? ignore(_bitmaps.TryRemove(raster)) : DrawBitmap(owned.Value, pipeline, visible);
            }).Run()).IfFail(error => Session.Failed(error, nameof(Presented)));
        }
    }

    private static Unit DrawBitmap(DisplayBitmap bitmap, DisplayPipeline pipeline, Rectangle area)
        => fun(() => pipeline.DrawBitmap(bitmap, area.X, area.Y, area.Width, area.Height))();

    // --- [OBJECTS]

    private sealed class PartControl(OverlayHost<TState> host)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Screen.DisplayBounds.Width, (int)Screen.DisplayBounds.Height)) {
        private Option<(Contact Contact, Activation Activation)> _armed;
        private Option<(Contact Contact, Activation Activation)> _submitted;
        private Option<(uint View, PointF At)> _sampled;

        private static bool Takes(WidgetPart part, MouseButton button) => button switch {
            MouseButton.None => true,
            MouseButton.Left => part.Input is not PartInput.Passive || part.Click.IsSome,
            MouseButton.Right => part.Secondary.IsSome,
            _ => false,
        };

        private Option<Contact> Target(MouseState mouse, bool observe = false, bool capture = false, MouseButton button = MouseButton.None)
            => AtMouse(mouse, (viewport, client) => host.Hit(viewport, client, mouse.DpiScale, observe, capture, part => Takes(part, button)));

        private Option<(Contact Contact, Activation Activation)> Over(MouseState mouse, (Contact Contact, Activation Activation) press) {
            MouseButton button = press.Activation is Activation.Alternate ? MouseButton.Right : MouseButton.Left;
            return Target(mouse, capture: true, button: button)
                .Filter(hit => (mouse.Button is MouseButton.None || mouse.Button == button) && press.Contact.Same(hit))
                .Map(hit => (hit with { Part = press.Contact.Part, Scope = press.Contact.Scope }, press.Activation));
        }

        internal bool Disarm(Func<Contact, bool> matches) {
            (bool armed, bool submitted) = (_armed.Exists(press => matches(press.Contact)), _submitted.Exists(press => matches(press.Contact)));
            (_armed, _submitted) = (armed ? None : _armed, submitted ? None : _submitted);
            return armed || submitted;
        }

        protected override bool IsMouseOver(MouseState mouse) {
            Option<Contact> target = Target(mouse, observe: true);
            Option<(uint View, PointF At)> sample = Optional(mouse.View).Map(view => (view.RuntimeSerialNumber, mouse.DeviceLocation));
            bool deliberate = mouse.Button is not MouseButton.None || (_sampled.IsSome && sample != _sampled);
            _sampled = sample;
            _armed = _armed.Filter(press => mouse.Button is not MouseButton.None || Over(mouse, press).IsSome);
            _ = host._navigated && deliberate ? host.RetireNavigation() : unit;
            _ = host._navigated && !deliberate ? unit : host.Hovered(target);
            Tooltip = Conversions.Unset(host._hovered.Value.Bind(static hit => hit.Part.Tooltip | hit.Part.Input.Held.Bind(static bound => bound.Text)));
            return target.Exists(hit => host._current.Value.Live(hit.Part) && Takes(hit.Part, mouse.Button));
        }

        protected override void OnMouseLeave(MouseState mouse)
            => host._hovered.Value.Filter(hit => Optional(mouse.View).ForAll(left => left.RuntimeSerialNumber == hit.View)
                    || AtMouse(mouse, static (viewport, client) => Viewports.Screen(viewport).Filter(screen => ViewportFrame.Contains(viewport, screen, client))).IsSome)
                .Iter(_ => ignore(host.Hovered(None)));

        protected override void OnMouseDown(MouseState mouse) {
            _ = host._navigated && mouse.Button is not MouseButton.None ? host.RetireNavigation() : unit;
            _armed = Target(mouse, capture: true, button: mouse.Button).Bind(hit => mouse.Button switch {
                MouseButton.Right when hit.Part.Secondary.IsSome => Some((hit, Activation.Alternate)),
                MouseButton.Left when hit.Part is { Input: PartInput.Press or PartInput.Choose } or { Click.IsSome: true } => Some((hit, Activation.Click)),
                MouseButton.Left when hit.Part.Input is not PartInput.Passive => Submit(mouse, (hit, Activation.Gesture)).Return(Option<(Contact, Activation)>.None),
                _ => None,
            });
        }

        protected override void OnMouseMove(MouseState mouse)
            => _armed.Filter(ticket => mouse.Button.HasFlag(MouseButton.Left) && ticket is { Activation: Activation.Click, Contact.Part.Input: PartInput.Hold }
                && AtMouse(mouse, (viewport, client) => Conversions.Present(viewport.Id == ticket.Contact.Viewport && ticket.Contact.Pointer.Exists(start =>
                    start.Client.DistanceTo(client) > ModelAidSettings.MousePickboxRadius * start.Dpi), unit)).IsSome).Iter(ticket => {
                        _armed = None;
                        _ = Submit(mouse, (ticket.Contact, Activation.Gesture));
                    });

        protected override void OnMouseUp(MouseState mouse) {
            Option<(Contact Contact, Activation Activation)> down = _armed;
            _armed = None;
            down.Bind(press => Over(mouse, press)).Iter(press => Submit(mouse, press));
        }

        private Unit Submit(MouseState mouse, (Contact Contact, Activation Activation) ticket) {
            _submitted = Some(ticket);
            RunCommand(mouse);
            return unit;
        }

        protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse) {
            Option<(Contact Contact, Activation Activation)> submitted = _submitted;
            _submitted = None;
            return submitted.Filter(ticket => host.Eligible(doc, ticket.Contact)).Match(
                Some: ticket => Session.Run(host.RunAccepted(doc, ticket.Contact, ticket.Activation)).Match(Succ: static _ => Result.Success,
                    Fail: static error => error.Only(RhinoReason.Declined) ? Result.Cancel : Result.Failure),
                None: static () => Result.Nothing);
        }
    }

    private sealed class AxisGrip(OverlayHost<TState> host, WidgetPart part, Vector3d axis) : DirectionGripUserInterfaceObject(part.Anchor(host.Scope), axis) {
        protected override void OnMouseDown(MouseState mouse)
            => ignore(Session.Run(host.Begun(part, mouse) >> IO.lift(() => base.OnMouseDown(mouse))));

        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(host.Moved(part, () => {
                base.OnDrag(newLocation, mouse);
                return GripLocation;
            }, EditPhase.Preview, mouse)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, () => GripLocation, EditPhase.Commit, mouse)));
    }

    private sealed class TurnGrip(OverlayHost<TState> host, WidgetPart part, Plane pivot, double pixels) : RotationGripUserInterfaceObject(pivot, pixels) {
        private Point3d _turned = part.Anchor(host.Scope);
        private readonly (Vector3d Axis, Point3d Origin) _pivot = (pivot.ZAxis, pivot.Origin);

        protected override void OnMouseDown(MouseState mouse)
            => ignore(Session.Run(host.Begun(part, mouse) >> IO.lift(() => {
                _turned = host._pressed.Value.Map(static capture => capture.Contact.Anchor).IfNone(() => part.Anchor(host.Scope));
                base.OnMouseDown(mouse);
            })));

        protected override void OnRotationDrag(double angle, MouseState mouse)
            => ignore(Session.Run(host.Moved(part, () => {
                base.OnRotationDrag(angle, mouse);
                return _turned = Transform.Rotation(angle, _pivot.Axis, _pivot.Origin) * _turned;
            }, EditPhase.Preview, mouse)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, () => _turned, EditPhase.Commit, mouse)));
    }

    private sealed class PointGrip : GripUserInterfaceObject {
        private readonly OverlayHost<TState> _host;
        private readonly WidgetPart _part;

        public PointGrip(OverlayHost<TState> host, WidgetPart part, Drag drag) : base(part.Anchor(host.Scope)) {
            (_host, _part) = (host, part);
            ObjectSnapPermitted = drag.Guide.Permits.HasFlag(GuidePermits.ObjectSnap);
            SetSnapPoints(drag.SnapPoints);
            drag.Motions.Choose(static motion => Optional(motion as Motion.Along)).Head
                .Iter(along => ignore(along.Rail.OnCurve(host.Scope, curve => Fin.Succ(fun(() => Constrain(curve))()))));
        }

        protected override void OnMouseDown(MouseState mouse)
            => ignore(Session.Run(_host.Begun(_part, mouse) >> IO.lift(() => base.OnMouseDown(mouse))));

        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(_host.Moved(_part, () => {
                base.OnDrag(newLocation, mouse);
                return GripLocation;
            }, EditPhase.Preview, mouse)));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, () => GripLocation, EditPhase.Commit, mouse)));
    }
}
