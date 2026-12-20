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
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class OverlayHost<TState> where TState : notnull {

    // --- [STATE]

    private readonly WidgetSource<TState>.State _source;
    private readonly RhinoDoc _document;
    private readonly IO<Widget> _defined;
    private readonly Atom<Seq<CameraPicture>> _pictures;
    private readonly Atom<ViewportFrame> _current;
    private readonly EditSamples _edits;
    private readonly Atom<Option<WidgetPart>> _hovered = Atom(Option<WidgetPart>.None);
    private readonly Ref<Option<WidgetPart>> _pressed = Ref(Option<WidgetPart>.None);
    private readonly Ref<Option<Owned<Unit>>> _grips = Ref(Option<Owned<Unit>>.None);
    private readonly Ref<HashSet<Guid>> _ports = Ref(HashSet<Guid>());
    private readonly Ref<KeyModifiers> _modifiers = Ref(KeyModifiers.None);
    private readonly Atom<HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>> _bitmaps = Atom(HashMap<DisplayImage, Lazy<Option<DisplayBitmap>>>());

    private OverlayHost(WidgetSource<TState>.State source, RhinoDoc document,
        IO<Widget> defined, Atom<Seq<CameraPicture>> pictures, Widget first, WidgetPresence presence, Func<ThemeKey, Fin<Unicolour>> palette, EditSamples edits) {
        (_source, _document, _defined, _pictures, _edits) = (source, document, defined, pictures, edits);
        Scope = edits.Scoped(ScalarScope.Resting((part, state) => state.Lowered switch {
            rhino_style_state.hover => Matches(_hovered.Value, part),
            rhino_style_state.pressed => Matches(_pressed.Value, part),
            rhino_style_state.disabled => !(Presence.Enabled && part.Enabled && part.Group.ForAll(static group => group.Enabled)),
            rhino_style_state.idle or rhino_style_state.selected or rhino_style_state.focused or rhino_style_state.faulted => false,
        }, () => _modifiers.Value, 1d));
        _current = Atom(Frame(first, presence, palette));
    }

    private ViewportFrame Frame(Widget widget, WidgetPresence presence, Func<ThemeKey, Fin<Unicolour>> palette)
        => new(_document, widget, presence, palette, Scope, _source.Pointer, Bitmap);

    private Widget Shown => _current.Value.Shown;

    private WidgetPresence Presence => _current.Value.Presence;

    private ScalarScope Scope { get; }

    private static bool Matches(Option<WidgetPart> held, WidgetPart part) {
        WidgetPart group = part.Group.IfNone(part);
        return held.Map(active => active.Group.IfNone(active)).Exists(active =>
            ReferenceEquals(active.Identity, group.Identity) || (active.Frame == group.Frame && group.Keyed.Exists(key => active.Keyed == Some(key))));
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(WidgetSource<TState>.State source,
        RhinoDoc document, Widget first, IO<Widget> defined, Atom<Seq<CameraPicture>> pictures, WidgetNeeds needs, IO<Unit> retire, EditSamples edits)
        => Scopes.Serialized<(ShownWidget Shown, IO<Unit> Refreshed)>(serialize =>
           from scope in IO.env
           from presence in source.Presence
           from palette in Paletted
           let host = new OverlayHost<TState>(source, document, defined, pictures, first, presence, palette, edits)
           from watched in HeldKeys.Changed.Within(host.Modified)
           from keys in HeldKeys.Read
           from modified in host._modifiers.Exchange(_ => HeldKeys.Modifiers(keys))
           from published in pictures.SwapIO(_ => first.Pictures)
           from bound in source.Host is WidgetHost.Overlay overlay ? host.Bind(overlay) : unitIO
           select ((new ShownWidget(IO.lift(() => host._current.Value.Bounds).OnMainThread, needs) {
               Targets = IO.lift(() => host.Shown.Targets(host.Scope)),
               Defined = IO.lift(() => host.Shown),
               IsAdopting = () => host.Shown.AwaitingSamples,
               Painted = pipeline => IO.lift(() => host._current.Value.Paint(pipeline)),
               Edits = Some(edits),
               Pressed = (doc, viewport, at) => host.Hit(viewport, new Point2d(at.X, at.Y), viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d)
                   .Match(Some: hit => host.Run(doc, hit.Part, hit.Surface), None: static () => unitIO),
           }, serialize(host.Refreshed.Scoped(Some(scope)) >> retire)), host.CancelDrag.Ensuring(host.Retired(static _ => false).OnMainThread)));

    private IO<Unit> Bind(WidgetHost.Overlay overlay)
        => from scoped in when(overlay.Restricted, Scoped(overlay)).As()
           from watched in when(overlay.Restricted, overlay.Changed.Within(_ => Scoped(overlay))).As()
           from escaped in HeldKeys.Escaped.Within(_ => CancelDrag)
           from pointed in Register(new PartControl(this) { BoundToActiveView = ActiveView, DisplayOrder = 1 })
           from grips in Regripped
           from drawn in new ViewConduit(
                new ConduitChannel.Drawn(FrameStage.Overlay, args => Draw(args, complete: false)),
                new ConduitChannel.Drawn(FrameStage.Foreground, args => Draw(args, complete: true))).Enable(new Redraw.Overlays())
           select unit;

    private IO<Unit> Scoped(WidgetHost.Overlay overlay)
        => (from ports in overlay.Ports
            from previous in _ports.Exchange(_ => ports)
            from repainted in when(ports != previous, Repainted).As()
            select unit).OnMainThread;

    private IO<Unit> Modified(HeldKey keys) {
        KeyModifiers next = HeldKeys.Modifiers(keys);
        return _modifiers.Exchange(_ => next).Bind(previous => when(next != previous, Repainted).As());
    }

    private IO<Unit> Repainted => _source.Host is WidgetHost.Overlay overlay
        ? overlay.Documents.Bind(documents => documents.IterM(doc => Commits.Drawn(doc, new Redraw.Overlays(), unitIO)))
        : Commits.Drawn(_document, new Redraw.AllViews(Deferred: true), unitIO);

    private static IO<Func<ThemeKey, Fin<Unicolour>>> Paletted
        => RhinoTheme.HostPalette.Map(static palette => (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key))));

    private bool ActiveView => _source.Host is WidgetHost.Overlay { View: ViewScope.Active or ViewScope.One { Target: ViewportTarget.Active } };

    private IO<Unit> Register(UserInterfaceObjectBase item)
        => Scopes.Acquired(Calls.Accepted(() => _source.Host is WidgetHost.Overlay { Document.IsNone: true }
            ? item.RegisterForAllDocuments()
            : _document.ViewUserInterface.Add(item)), _ => IO.lift(item.Unregister).OnMainThread).OnMainThread;

    private IO<Unit> Regripped => (_source.Host, Presence, _pressed.Value.IsSome) switch {
        (WidgetHost.Overlay { Viewports.IsNone: true } overlay, { Visible: true, Enabled: true }, false) when !overlay.Restricted || ActiveView =>
            Scopes.Replace(_grips, Shown.Parts.Filter(part => part.Viewport.IsNone && _current.Value.Live(part)).Choose(Gripped).IterM(grip => {
                grip.BoundToActiveView = ActiveView;
                return Register(grip);
            })),
        (WidgetHost.Overlay, { Visible: true, Enabled: true }, true) => unitIO,
        _ => Scopes.Clear(_grips),
    };

    private IO<Unit> Retired(Func<DisplayImage, bool> kept)
        => from bitmaps in IO.lift(() => _bitmaps.Value)
           let retired = toSeq(bitmaps.AsIterable()).Filter(row => !kept(row.Key)).Strict()
           from pruned in _bitmaps.SwapIO(held => held.RemoveRange(retired.Map(static row => row.Key)))
           from released in IO.lift(() => retired.Map(static row => row.Value).Filter(static held => held.IsValueCreated)
               .Map(static held => held.Value).Somes().Iter(static bitmap => bitmap.Dispose()))
           select released;

    private IO<Unit> Refreshed
        => (from widget in _defined
            from presence in _source.Presence
            from palette in Paletted
            let frame = Frame(widget, presence, palette)
            from installed in _current.SwapIO(_ => frame)
            from published in _pictures.SwapIO(_ => widget.Pictures)
            let images = toHashSet(widget.Parts.Bind(static part => part.Primitives).Choose(static primitive => Optional(primitive as Primitive.Image)).Map(static image => image.Of))
            from retired in Retired(images.Contains)
            from blurred in when(!presence.Visible || !presence.Enabled, CancelDrag >> IO.lift(() => Hovered(None))).As()
            from placed in when(_source.Host is WidgetHost.Overlay, Regripped >> IO.lift(() => _document.Views.Redraw(deferred: true))).As()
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

    private IO<Unit> Moved(WidgetPart part, Point3d to, EditPhase phase) {
        IO<Unit> written = _source.Together(part.Moved(Scope, to, phase, feedback: _edits.Feedback))
            .Catch(error => CancelDrag >> IO.fail<Unit>(error));
        return phase == EditPhase.Commit
            ? when(Matches(_pressed.Value, part), written.Ensuring(Released)).As()
            : when(_current.Value.Live(part), Pressed(part) >> written).As();
    }

    private IO<Unit> Pressed(WidgetPart part)
        => _edits.Started([part]) >> _pressed.Exchange(_ => Some(part)).Map(unit)
            >> _source.Captured.SwapIO(prior => part.Input is PartInput.Hold ? prior | part.HoverKey : None).Map(unit);

    private IO<Unit> Released => _pressed.Exchange(static _ => None).Map(unit) >> Cleared;

    private IO<Unit> Cleared => _edits.Released >> _source.Captured.SwapIO(static _ => None).Map(unit);

    private IO<Unit> CancelDrag
        => (from pressed in _pressed.Exchange(static _ => None)
            from canceled in pressed.Traverse(part => _source.Together(part.Moved(Scope, part.Anchor(Scope), EditPhase.Cancel))).As()
                .Ensuring(Cleared)
            select unit).OnMainThread;

    // --- [INPUT]

    private Option<(WidgetPart Part, double Distance, double Depth, Option<Point3d> Surface)> Hit(RhinoViewport viewport, Point2d at, double dpi)
        => Shows(viewport) ? _current.Value.Hit(viewport, at, dpi) : None;

    private Unit Hovered(Option<WidgetPart> part) {
        _hovered.Swap(_ => part);
        Option<Key> key = part.Bind(static held => held.HoverKey);
        return key == _source.ObservedHover.Value ? unit : ignore(_source.ObservedHover.Swap(_ => key));
    }

    private IO<Unit> Run(RhinoDoc doc, WidgetPart part, Option<Point3d> surface)
        => (from pressed in Pressed(part)
            let prompt = (part.Tooltip | part.Input.Held.Map(static bound => bound.Name)).IfNone(typeof(TState).Name)
            from ran in part.Input switch {
                PartInput.Press { Run: var edit } => edit.Ran([], surface.IfNone(() => part.Anchor(Scope))),
                PartInput.Choose { Of: var bound, Value: var value } => IO.lift(BoundComponents.For(bound)
                    .Bind(codec => codec.Written([value], EditPhase.Commit))).Bind(static write => write),
                PartInput.Hold => part.Held(doc, Scope, PickMoment.Release, _source.Together, _source.Theme.Value, feedback: _edits.Feedback)
                    .Bind(held => held.Map(drag => Prompt.Of(prompt, drag.Request, drag.Commit).Ask(doc)).IfNone(unitIO)).Bracket(),
                PartInput.Enclose { Members: var members } => Prompt.Of(prompt, new WindowRequest(WindowShape.Rectangle), IO<Unit> (WindowPick pick) =>
                    pick.At.Match(
                        Left: static IO<Unit> (System.Drawing.Point _) => unitIO,
                        Right: IO<Unit> (Rectangle area) => pick.View.Map(view => Viewports.With(doc, view.Viewport, IO<Unit> (ViewportRef held) => members
                            .Map(member => (Member: member, Client: held.Viewport.WorldToClient(member.At.Value(Scope))))
                            .Filter(row => area.Contains(System.Drawing.Point.Round(new PointF((float)row.Client.X, (float)row.Client.Y))))
                            .Traverse(row => row.Member.Flag.Write(EditPhase.Commit, value: true)).As().Map(static _ => unit))).IfNone(unitIO))).Ask(doc),
                PartInput.Carry { Drop: var drop, Onto: var onto } => Prompt.Of(prompt, new ObjectRequest(onto) { End = new SelectionEnd.OnEnter() }, picked =>
                    picked.Head.Map(target => drop.Ran(picked, target.SelectionPoint())).IfNone(unitIO)).Ask(doc),
                PartInput.Passive => unitIO,
            }
            select ran).Ensuring(outcome => outcome.Match(Succ: _ => Released, Fail: _ => CancelDrag));

    // --- [DRAWING]

    private bool Shows(RhinoViewport viewport)
        => Optional(viewport.ParentView).Exists(view => _source.Host is WidgetHost.Overlay overlay
            ? overlay.Includes(view) && (!overlay.Restricted || _ports.Value.Contains(viewport.Id))
            : view.Document?.RuntimeSerialNumber == _document.RuntimeSerialNumber);

    private void Draw(DrawEventArgs args, bool complete)
        => ignore(FrameStage.Completes(args.Display) == complete && Shows(args.Viewport) ? _current.Value.Paint(args.Display) : unit);

    private Option<DisplayBitmap> Bitmap(DisplayImage image)
        => _bitmaps.Value.Find(image)
            .IfNone(() => _bitmaps.Swap(held => held.TryAdd(image, new Lazy<Option<DisplayBitmap>>(() => Pictured(image))))[image])
            .Value;

    private static Option<DisplayBitmap> Pictured(DisplayImage image)
        => image switch {
            DisplayImage.Svg { Text: var text, Size: var size } => Optional(DrawingUtilities.BitmapFromSvg(text, size.Width, size.Height)).Map(static picture => {
                using (picture)
                    return new DisplayBitmap(picture);
            }),
            DisplayImage.Pixels pixels => pixels.Bitmap().Match(
                Succ: static bitmap => Some(bitmap),
                Fail: static error => Session.Failed(error, nameof(Pictured)).Return(Option<DisplayBitmap>.None)),
            DisplayImage.Path => None,
        };

    // --- [OBJECTS]

    private sealed class PartControl(OverlayHost<TState> host)
        : UserInterfaceControl(System.Drawing.Point.Empty, new Size((int)Eto.Forms.Screen.DisplayBounds.Width, (int)Eto.Forms.Screen.DisplayBounds.Height)) {
        private Option<(Guid Viewport, WidgetPart Part)> _armed;
        private Option<(Guid Viewport, WidgetPart Part)> _submitted;

        private Option<(Guid Viewport, WidgetPart Part, Option<Point3d> Surface)> Target(MouseState mouse)
            => from viewport in Optional(mouse.View?.ActiveViewport)
               let at = mouse.DeviceLocation
               from pick in host.Hit(viewport, new Point2d(at.X, at.Y), mouse.DpiScale)
               select (viewport.Id, pick.Part, pick.Surface);

        protected override bool IsMouseOver(MouseState mouse) {
            Option<WidgetPart> target = Target(mouse).Map(static hit => hit.Part);
            Tooltip = Conversions.Unset(target.Bind(static part => part.Tooltip | part.Input.Held.Bind(static bound => bound.Text)));
            return host.Hovered(target).Return(target.IsSome);
        }

        protected override void OnMouseLeave(MouseState mouse) {
            _armed = None;
            ignore(host.Hovered(None));
        }

        protected override void OnMouseDown(MouseState mouse)
            => _armed = (mouse.Button is MouseButton.Left ? Target(mouse) : None).Bind(hit => hit.Part.Input is PartInput.Press or PartInput.Choose
                ? Some((hit.Viewport, hit.Part))
                : Submit(mouse, (hit.Viewport, hit.Part)).Return(Option<(Guid Viewport, WidgetPart Part)>.None));

        protected override void OnMouseUp(MouseState mouse) {
            Option<(Guid Viewport, WidgetPart Part)> down = _armed;
            _armed = None;
            down.Filter(ticket => Target(mouse).Exists(hit => hit.Viewport == ticket.Viewport && ticket.Part.SharesTarget(hit.Part)))
                .Iter(ticket => Submit(mouse, ticket));
        }

        private Unit Submit(MouseState mouse, (Guid Viewport, WidgetPart Part) ticket) {
            _submitted = Some(ticket);
            RunCommand(mouse);
            return unit;
        }

        protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse) {
            Option<(Guid Viewport, WidgetPart Part)> submitted = _submitted;
            _submitted = None;
            return submitted.Bind(ticket => Target(mouse).Filter(hit => hit.Viewport == ticket.Viewport && ticket.Part.SharesTarget(hit.Part))).Match(
                Some: hit => Session.Run(host.Run(doc, hit.Part, hit.Surface)).Match(Succ: static _ => Result.Success, Fail: static _ => Result.Failure),
                None: static () => Result.Nothing);
        }
    }

    private sealed class AxisGrip(OverlayHost<TState> host, WidgetPart part, Vector3d axis) : DirectionGripUserInterfaceObject(part.Anchor(host.Scope), axis) {
        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnDrag(newLocation, mouse))).Bind(_ => host.Moved(part, GripLocation, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, GripLocation, EditPhase.Commit)));
    }

    private sealed class TurnGrip(OverlayHost<TState> host, WidgetPart part, Plane pivot, double pixels) : RotationGripUserInterfaceObject(pivot, pixels) {
        private readonly Atom<Point3d> _turned = Atom(part.Anchor(host.Scope));
        private readonly (Vector3d Axis, Point3d Origin) _pivot = (pivot.ZAxis, pivot.Origin);

        protected override void OnRotationDrag(double angle, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnRotationDrag(angle, mouse)))
                .Bind(_ => _turned.SwapIO(at => Transform.Rotation(angle, _pivot.Axis, _pivot.Origin) * at))
                .Bind(at => host.Moved(part, at, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(host.Moved(part, _turned.Value, EditPhase.Commit)));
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

        protected override void OnDrag(Point3d newLocation, MouseState mouse)
            => ignore(Session.Run(IO.lift(fun(() => base.OnDrag(newLocation, mouse))).Bind(_ => _host.Moved(_part, GripLocation, EditPhase.Preview))));

        protected override void OnMouseUp(MouseState mouse) => ignore(Session.Run(_host.Moved(_part, GripLocation, EditPhase.Commit)));
    }
}
