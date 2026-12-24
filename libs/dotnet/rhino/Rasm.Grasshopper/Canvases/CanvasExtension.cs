using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Extensions;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Framework;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CanvasPass {
    public static readonly CanvasPass BeforeBackground = new(static canvas => HostEvent.Of<EventHandler<CanvasBackgroundPaintEventArgs>, CanvasPaintEventArgs>(
        handler => canvas.BeforePaintBackground += handler, handler => canvas.BeforePaintBackground -= handler, static deliver => (_, args) => deliver(args)));
    public static readonly CanvasPass AfterBackground = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintBackground += handler, handler => canvas.AfterPaintBackground -= handler));
    public static readonly CanvasPass BeforeGroups = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintGroups += handler, handler => canvas.BeforePaintGroups -= handler));
    public static readonly CanvasPass AfterGroups = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintGroups += handler, handler => canvas.AfterPaintGroups -= handler));
    public static readonly CanvasPass BeforeWires = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintWires += handler, handler => canvas.BeforePaintWires -= handler));
    public static readonly CanvasPass AfterWires = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintWires += handler, handler => canvas.AfterPaintWires -= handler));
    public static readonly CanvasPass BeforeObjects = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintObjects += handler, handler => canvas.BeforePaintObjects -= handler));
    public static readonly CanvasPass AfterObjects = new(static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintObjects += handler, handler => canvas.AfterPaintObjects -= handler));

    public bool Replaceable => this == BeforeBackground;

    [UseDelegateFromConstructor]
    public partial HostEvent<CanvasPaintEventArgs> Of(Canvas canvas);

    internal IO<Unit> Within(Canvas canvas, Action<CanvasPaintEventArgs> paint)
        => Scopes.Released(IO.lift(canvas.ScheduleRedraw).OnMainThread) >> Of(canvas).Within(args => IO.lift(() => {
            using IDisposable projection = args.Graphics.ProjectionState();
            paint(args);
        })) >> IO.lift(canvas.ScheduleRedraw);

    internal IO<Unit> Within(Canvas canvas, Action<CanvasPaintEventArgs, Document> paint)
        => Within(canvas, args => Optional(args.Canvas.Document).Iter(document => paint(args, document)));
}

[SmartEnum]
public sealed partial class CanvasAllowance {
    public static readonly CanvasAllowance Drag = new(static actions => actions.AllowDrag, static (actions, allowed) => ignore(actions.AllowDrag = allowed));
    public static readonly CanvasAllowance SelectWire = new(static actions => actions.AlloWireSelect, static (actions, allowed) => ignore(actions.AlloWireSelect = allowed));
    public static readonly CanvasAllowance SelectObject = new(static actions => actions.AllowObjectSelect, static (actions, allowed) => ignore(actions.AllowObjectSelect = allowed));
    public static readonly CanvasAllowance MakeWire = new(static actions => actions.AllowMakeWire, static (actions, allowed) => ignore(actions.AllowMakeWire = allowed));
    public static readonly CanvasAllowance DeleteWire = new(static actions => actions.AllowDeleteWire, static (actions, allowed) => ignore(actions.AllowDeleteWire = allowed));
    public static readonly CanvasAllowance ModifyWire = new(static actions => actions.AllowModifyWire, static (actions, allowed) => ignore(actions.AllowModifyWire = allowed));
    public static readonly CanvasAllowance MakeObject = new(static actions => actions.AllowMakeObject, static (actions, allowed) => ignore(actions.AllowMakeObject = allowed));
    public static readonly CanvasAllowance DeleteObject = new(static actions => actions.AllowDeleteObject, static (actions, allowed) => ignore(actions.AllowDeleteObject = allowed));
    public static readonly CanvasAllowance ObjectResponse = new(static actions => actions.AllowObjectResponse, static (actions, allowed) => ignore(actions.AllowObjectResponse = allowed));
    public static readonly CanvasAllowance DropFile = new(static actions => actions.AllowDropFile, static (actions, allowed) => ignore(actions.AllowDropFile = allowed));
    public static readonly CanvasAllowance WireMenu = new(static actions => actions.AllowWireMenu, static (actions, allowed) => ignore(actions.AllowWireMenu = allowed));
    public static readonly CanvasAllowance ObjectMenu = new(static actions => actions.AllowObjectMenu, static (actions, allowed) => ignore(actions.AllowObjectMenu = allowed));
    public static readonly CanvasAllowance CanvasMenu = new(static actions => actions.AllowCanvasMenu, static (actions, allowed) => ignore(actions.AllowCanvasMenu = allowed));

    [UseDelegateFromConstructor]
    internal partial bool Allowed(CanvasActions actions);

    [UseDelegateFromConstructor]
    internal partial Unit Set(CanvasActions actions, bool allowed);
}

public closed record FloatingPlacement {
    public sealed record Corner(FloatingPosition Position) : FloatingPlacement;

    public sealed record Anchor(PointF ContentPoint) : FloatingPlacement;

    public sealed record Target(Func<Document, Option<PointF>> Resolve) : FloatingPlacement;

    public sealed record Object(ObjectQuery Query) : FloatingPlacement {
        public Func<IAttributes, PointF> Locate { get; init; } = static attributes => attributes.Pivot;
    }
}

public closed record CanvasExtension {
    public sealed record Layer(CanvasPass Pass, Action<Canvas, Context, Skin> Paint) : CanvasExtension {
        public bool Replaces { get; init; }
        public bool ControlSpace { get; init; }
        public HostEvent<Unit> Changed { get; init; } = HostEvent.Empty<Unit>();
    }

    public sealed record Marks(Func<IDocumentObject, Option<Action<Context, Skin>>> Mark) : CanvasExtension {
        public ObjectQuery Query { get; init; } = new ObjectQuery.Everything();
        public HostEvent<Unit> Changed { get; init; } = HostEvent.Empty<Unit>();
    }

    public sealed record Floating(string Id, CanvasCommand Command, FloatingPlacement Placement) : CanvasExtension {
        public Option<Color> Colour { get; init; }
        public Option<Color> CheckedColour { get; init; }
        public Option<FloatingButtonHandler> MouseDown { get; init; }
        public Option<FloatingButtonHandler> MouseUp { get; init; }
        public HostEvent<Unit> Changed { get; init; } = HostEvent.Empty<Unit>();
    }

    public sealed record Highlight(Func<Seq<WireEnds>> Wires, float Glow = 4f) : CanvasExtension {
        public HostEvent<Unit> Changed { get; init; } = HostEvent.Empty<Unit>();

        internal IO<Unit> Paint(Canvas canvas)
            => IO.lift(() => {
                Option<WireTrace> prior = None;
                return CanvasPass.BeforeWires.Within(canvas, (args, document) => {
                    WireTrace trace = Traced(document, prior);
                    prior = Some(trace);
                    Drawn(args, canvas.VisibleFrame, trace);
                }) >> Changed.PerTurn().Within(_ => IO.lift(canvas.ScheduleRedraw));
            }).Flatten();

        private WireTrace Traced(Document document, Option<WireTrace> prior) {
            Type? kind = WireShape.ShapeType;
            HashMap<WireEnds, (WireKind Kind, WireShape Shape)> reusable = prior
                .Filter(held => kind is null && ReferenceEquals(held.Document, document)).Map(static held => held.Shapes).IfNone([]);
            return new(document, toHashMap(Wires().Distinct().Choose(ends =>
                from sockets in WireRoute.Sockets(document, ends)
                let outlet = sockets.Source
                let inlet = sockets.Target
                let shape = reusable.Find(ends).Map(static row => row.Shape)
                    .Filter(held => held is WireShapeDefault && held.Source == outlet.Outlet && held.Target == inlet.Inlet)
                    .IfNone(() => kind == typeof(RoutedWire)
                        ? new RoutedWire(WireRoute.Installed, outlet.Outlet, inlet.Inlet, Some((outlet.Owner, inlet.Owner)))
                        : WireShape.Create(outlet, inlet))
                select (ends, (WiresSkin.ResolveKind(outlet.Owner, inlet.Owner), shape)))));
        }

        private void Drawn(CanvasPaintEventArgs args, RectangleF visible, WireTrace trace) {
            WiresSkin skin = args.Skin.Wires;
            Graphics graphics = args.Graphics.Content;
            toSeq(trace.Shapes.Values.Where(row => row.Shape.Bounds.AdjustSides((skin[row.Kind].Outer.Width + Glow) / 2f).Intersects(visible))
                    .GroupBy(static row => row.Kind, static row => row.Shape))
                .Iter(group => {
                    using Pen pen = new(skin.Glow, skin[group.Key].Outer.Width + Glow);
                    toSeq(group).Iter(shape => shape.Draw(graphics, pen));
                });
        }
    }

    private sealed record WireTrace(Document Document, HashMap<WireEnds, (WireKind Kind, WireShape Shape)> Shapes);

    public sealed record Denied(params Seq<CanvasAllowance> Allowances) : CanvasExtension;

    public sealed record Wiring(Func<IParameter, IParameter, bool> Make, Func<IParameter, IParameter, bool> Protect) : CanvasExtension;

    public sealed record Styled(GrasshopperTheme Theme) : CanvasExtension;

    public sealed record Nudging(IO<bool> Enabled) : CanvasExtension;

    public sealed record Interaction(Func<Canvas, IResponsive> Responder) : CanvasExtension;

    public sealed record Attached(Func<Canvas, Document, IO<Unit>> Body) : CanvasExtension;

    // --- [ATTACHMENT]

    public static IO<Unit> Attach(Canvas canvas, params Seq<CanvasExtension> extensions)
        => Scopes.Attached(extensions.MapM(extension => extension switch {
            Layer layer => IO.lift(Fault.Unless(!layer.Replaces || layer.Pass.Replaceable, RhinoReason.Unsupported, layer.Pass))
                >> layer.Pass.Within(canvas, args => {
                    layer.Paint(canvas, layer.ControlSpace ? args.Graphics.ControlContext : args.Graphics.ContentContext, args.Skin);
                    _ = Optional(args as CanvasBackgroundPaintEventArgs).Filter(_ => layer.Replaces).Iter(static background => background.OverrideDefaultPainting());
                })
                >> RedrawOn(canvas, layer.Changed),
            Marks marks => CanvasPass.AfterObjects.Within(canvas, (args, document) => Marked(marks, canvas.VisibleFrame, args, document))
                >> RedrawOn(canvas, marks.Changed),
            Floating floating => Floated(canvas, floating),
            Highlight highlight => IO.lift(Fault.Unless(float.IsFinite(highlight.Glow) && highlight.Glow >= 0f, RhinoReason.OutOfRange, highlight.Glow))
                >> highlight.Paint(canvas),
            Denied denied => denied.Allowances.IsEmpty ? unitIO : Restricted(canvas, toHashSet(denied.Allowances)),
            Wiring wiring =>
                from actions in IO.lift(() => canvas.AllowedActions)
                let allowed = Optional(actions.MakeWireFilter)
                let guarded = Optional(actions.DeleteWireFilter)
                from made in Scopes.Changed(() => actions.MakeWireFilter, value => actions.MakeWireFilter = value,
                    wire => Session.Run(IO.lift(() => allowed.ForAll(prior => prior(wire)) && wiring.Make(wire.source, wire.target))).IfFail(alternative: false))
                from kept in Scopes.Changed(() => actions.DeleteWireFilter, value => actions.DeleteWireFilter = value,
                    wire => Session.Run(IO.lift(() => guarded.Exists(prior => prior(wire)) || wiring.Protect(wire.source, wire.target))).IfFail(alternative: true))
                from restricted in Restricted(canvas, toHashSet(Seq(CanvasAllowance.ModifyWire, CanvasAllowance.WireMenu)))
                select unit,
            Styled styled => styled.Theme.Scoped(canvas),
            Nudging nudging => ObjectPlacement.Nudged(canvas, nudging.Enabled),
            Interaction interaction => IO.lift(() => interaction.Responder(canvas)).Bind(responsive => Scopes.Acquired(
                IO.lift(() => Fault.Unless(!canvas.ResponsivesBackwards.Any(item => ReferenceEquals(item, responsive)), RhinoReason.Taken, responsive))
                    >> IO.lift(() => canvas.RegisterIResponsive(responsive)),
                _ => (IO.lift(() => canvas.PopFocus(responsive)).Map(unit) >> IO.lift(() => canvas.UnregisterIResponsive(responsive))).OnMainThread)),
            Attached attached => CanvasEvents.InDocument(canvas, document => attached.Body(canvas, document)),
        }).Map(unit)).OnMainThread;

    private static IO<Unit> RedrawOn(Canvas canvas, HostEvent<Unit> changed)
        => changed.PerTurn().Within(_ => IO.lift(canvas.ScheduleRedraw));

    private static Unit Marked(Marks marks, RectangleF visible, CanvasPaintEventArgs args, Document document) {
        Context context = args.Graphics.ContentContext;
        return (marks.Query switch {
            ObjectQuery.Everything => toSeq(document.Objects.Forwards),
            var query => query.Find(document),
        }).Filter(item => item.Attributes.Intersects(visible)).Choose(marks.Mark).Iter(draw => draw(context, args.Skin));
    }

    private static IO<Unit> Floated(Canvas canvas, Floating item)
        => from buttons in IO.lift(() => canvas.FloatingButtons)
           from valid in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(item.Id)
               && (item.Command.Action is CanvasAction.Run or CanvasAction.Edit or CanvasAction.Toggle or CanvasAction.Number
                   || (item.Command.Action is CanvasAction.Picked && item.Placement is FloatingPlacement.Object))
               && (item.Placement switch {
                   FloatingPlacement.Corner corner => Enum.IsDefined(corner.Position) && corner.Position is not FloatingPosition.Anchored,
                   FloatingPlacement.Anchor anchor => Finite(anchor.ContentPoint),
                   FloatingPlacement.Target or FloatingPlacement.Object => true,
               }), RhinoReason.Invalid, item.Id))
           from created in Scopes.Acquired(IO.lift(() =>
               from unused in Fault.Unless(!buttons.IsDefined(item.Id), RhinoReason.Taken, item.Id)
               select Added(canvas, item, buttons)),
               held => IO.lift(() => Optional(buttons.FindByName(item.Id)).Filter(current => ReferenceEquals(current, held)).Iter(current => {
                   current.Enabled = false;
                   buttons.Close(item.Id);
               })).OnMainThread)
           let normal = created.Colour
           let redraw = IO.lift(canvas.ScheduleRedraw)
           let refresh = Refreshed(canvas, item, created) >> redraw
           let colour = fun((bool active) => IO.lift(() => created.ModifyColour(active
               ? item.CheckedColour.IfNone(() => canvas.Skin.Shades[ShadeKind.NormalSelected].Apex) : normal)) >> redraw)
           from followed in item.Command.Action switch {
               CanvasAction.Number number => Numeric(canvas, item, created, number),
               CanvasAction.Toggle toggle => toggle.State.Read.Bind(colour) >> toggle.State.Changed(colour)
                   >> CanvasAppearance.Watch(canvas).Within(_ => toggle.State.Read.Bind(colour)),
               CanvasAction.Picked or CanvasAction.Run or CanvasAction.Choice or CanvasAction.Group or CanvasAction.Edit => unitIO,
           }
           from refreshed in refresh >> CanvasEvents.Follow(canvas, refresh)
               >> (item.Changed + HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler,
                   handler => canvas.ProjectionChanged -= handler).Signal()).PerTurn().Within(_ => refresh)
           select unit;

    private static IO<Unit> Numeric(Canvas canvas, Floating item, FloatingButton button, CanvasAction.Number number) {
        IO<Unit> Show(UiNumber value) => IO.lift(() => button.MakeNumeric(value, number.IconState.ValueUnsafe())).OnMainThread;
        return number.State.Read.Bind(Show) >> number.State.Changed(Show)
            >> HostEvent.Of<FloatingButtonEventArgs<UiNumber>>(handler => button.ValueChanged += handler, handler => button.ValueChanged -= handler)
                .Within(args => number.State.Read.Bind(current => current.EqualsFull(args.NewValue) ? unitIO
                    : Current(canvas, item.Placement).Exists(target => item.Command.Available(canvas, target.Pick))
                        ? number.State.Write(args.NewValue).Ensuring(number.State.Read.Bind(Show)) : Show(current)));
    }

    private sealed record FloatingTarget(Document? Document, IDocumentObject? Object = null, Option<PointF> Anchor = default) {
        internal Option<SelectionResult> Pick => Object is { Document: not null } owner ? Anchor.Map(point => CanvasEvents.Pick(owner, point)) : None;

        internal bool Matches(FloatingTarget? prior)
            => prior is not null && ReferenceEquals(prior.Document, Document) && ReferenceEquals(prior.Object, Object);
    }

    private static Option<FloatingTarget> Current(Canvas canvas, FloatingPlacement placement)
        => (canvas.Document, placement) switch {
            (var document, FloatingPlacement.Corner or FloatingPlacement.Anchor) => new FloatingTarget(document),
            ( { } document, FloatingPlacement.Target target) => target.Resolve(document).Filter(Finite)
                .Map(anchor => new FloatingTarget(document, Anchor: Some(anchor))),
            ( { } document, FloatingPlacement.Object item) when item.Query.Find(document) is [var owner]
                && item.Locate(owner.Attributes) is var anchor && Finite(anchor) => new FloatingTarget(document, owner, Some(anchor)),
            (_, FloatingPlacement.Target or FloatingPlacement.Object) => None,
        };

    private static FloatingButton Added(Canvas canvas, Floating item, FloatingButtonCollection buttons) {
        FloatingTarget? pressed = null;
        Option<FloatingTarget> Target(FloatingButton button)
            => button.Enabled ? Current(canvas, item.Placement).Filter(target => item.Command.Available(canvas, target.Pick)) : None;
        Response Down(FloatingButton button, MouseEventArgs args) {
            pressed = args.Buttons is MouseButtons.Primary ? Target(button).ValueUnsafe() : null;
            return pressed is null ? Response.Ignored : item.MouseDown.Map(relay => relay(button, args)).IfNone(Response.Ignored);
        }

        Response Up(FloatingButton button, MouseEventArgs args)
            => Target(button).Exists(target => target.Matches(pressed)) ? item.MouseUp.Map(relay => relay(button, args)).IfNone(Response.Ignored) : Response.Ignored;
        Response Click(FloatingButton button, MouseEventArgs _) {
            FloatingTarget? prior = Interlocked.Exchange(ref pressed, value: null);
            return Target(button).Filter(target => target.Matches(prior)).Map(target => item.Command.Execute(canvas, target.Pick).Return(Response.Handled))
                .IfNone(Response.Ignored);
        }

        string info = item.Command.Nomen.Info;
        IIcon? icon = item.Command.Icon.ValueUnsafe();
        Color? colour = item.Colour.ToNullable();
        _ = Optional(item.Placement as FloatingPlacement.Corner).Match(
            Some: corner => buttons.Add(corner.Position, item.Id, info, colour, icon, Click, Down, Up),
            None: () => buttons.AddAnchored(item.Placement is FloatingPlacement.Anchor anchor ? anchor.ContentPoint : PointF.Empty,
                item.Id, info, colour, icon, Click, Down, Up));
        return buttons[item.Id];
    }

    private static IO<Unit> Refreshed(Canvas canvas, Floating item, FloatingButton button)
        => IO.lift(() => {
            Option<FloatingTarget> current = Current(canvas, item.Placement);
            button.Enabled = current.Exists(target => item.Command.Available(canvas, target.Pick));
            _ = current.Match(Some: target => target.Anchor.Iter(point => {
                button.ModifyAnchor(point, immediate: true);
                button.Show();
            }), None: fun(button.Hide));
        });

    private static bool Finite(PointF point) => float.IsFinite(point.X) && float.IsFinite(point.Y);

    // --- [PERMISSIONS]

    private static IO<Unit> Restricted(Canvas canvas, HashSet<CanvasAllowance> denied)
        => from actions in IO.lift(() => canvas.AllowedActions)
           from barred in denied.ToSeq().MapM(permission => Scopes.Changed(() => permission.Allowed(actions), value => permission.Set(actions, value), value: false))
           from objects in unless(actions.AllowObjectSelect, Scopes.Changed(() => canvas.WindowSelectObjects, value => canvas.WindowSelectObjects = value, value: false)
               >> Scopes.Changed(() => canvas.WindowSelectGroups, value => canvas.WindowSelectGroups = value, value: false)).As()
           from wires in unless(actions.AllowObjectSelect && actions.AlloWireSelect,
               Scopes.Changed(() => canvas.WindowSelectWires, value => canvas.WindowSelectWires = value, value: false)).As()
           from dragging in unless(actions.AllowDrag, Dragging(canvas)).As()
           from guard in Scopes.Acquired(IO.lift(() => Guarded(canvas)), guard => IO.lift(() => canvas.PopFocus(guard)))
           from over in IO.lift(static () => Ref(Option<IResponsive>.None))
           let leave = over.Exchange(static _ => None).Bind(static held => IO.lift(() => held.Iter(static prior => prior.Responder.MouseLeave())))
           from cleared in Scopes.Released(leave)
           from left in HostEvent.Of<MouseEventArgs>(handler => canvas.MouseLeave += handler, handler => canvas.MouseLeave -= handler).Within(_ => leave)
           from hovering in HostEvent.Of<MouseEventArgs>(handler => canvas.MouseMove += handler, handler => canvas.MouseMove -= handler)
               .Within(args => {
                   ResponseMouseArgs mouse = new(canvas, args);
                   Option<IResponsive> next = args.Buttons is MouseButtons.None && ReferenceEquals(canvas.FocusObject, guard)
                       ? Optional(canvas.ResponsivesBackwards.FirstOrDefault(item => item.Responder.IsCoincident(mouse.ControlLocation, mouse.ContentLocation)))
                       : None;
                   return over.Exchange(_ => next).Bind(prior => IO.lift(() => {
                       prior.Filter(item => !next.Exists(target => ReferenceEquals(target, item))).Iter(static item => item.Responder.MouseLeave());
                       next.Iter(item => item.Responder.MouseOver(mouse));
                   }));
               })
           from menu in Optional(Editor.Instance).Filter(editor => ReferenceEquals(editor.Canvas, canvas))
               .Map(editor => IO.lift(Conversions.Cast<EditorMainMenu>(editor.Menu)).Bind(host => Disabled(host, actions))).IfNone(unitIO)
           select unit;

    private static IO<Unit> Dragging(Canvas canvas)
        => CanvasEvents.InDocument(canvas, document => Scopes.Changed(
            () => canvas.ViewportDragging,
            value => ignore(ReferenceEquals(document, canvas.Document)
                ? (canvas.ViewportDragging = value)
                : (document.ViewportDragging = value)), value: false));

    private static ResponseHooks Guarded(Canvas canvas) {
        ResponseHooks guard = new();
        guard.KeyDownHook += args => args is { IsChar: true, Key: Keys.Delete or Keys.Backspace }
            && DeletesRestricted(canvas.AllowedActions) && canvas.Document is { } document &&
            !document.Objects.Forwards.Any(static item => item.Attributes is IResponsive { Responder.HasFocus: true })
                ? ignore(Session.Run(DeleteRestricted(document, canvas.AllowedActions))).Return(Response.Handled)
                : Response.Ignored;
        guard.MouseDownHook += args => args.Buttons is MouseButtons.Primary
            && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(args.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
            ? Response.Handled
            : Response.Ignored;
        canvas.PushFocus(guard);
        return guard;
    }

    private static bool DeletesRestricted(CanvasActions actions) => !actions.AllowDeleteObject || !actions.AllowDeleteWire || actions.DeleteWireFilter is not null;

    private static IO<Unit> DeleteRestricted(Document document, CanvasActions restrictions)
        => DocumentEdit.Apply(document, ("Delete", "Selection"), () => {
            ObjectList objects = document.Objects;
            Seq<(WireEnds Wire, Guid Source, Guid Target)> protectedWires = toSeq(objects.AllWires).Choose(wire =>
                from pair in WireGraph.Endpoints(document, wire)
                where !restrictions.AllowDeleteWire || restrictions.DeleteWireFilter?.Invoke(pair) is true
                select (wire, pair.Source.FoundingObject.InstanceId, pair.Target.FoundingObject.InstanceId)).Strict();
            HashSet<Guid> kept = toHashSet(protectedWires.Bind(static row => Seq(row.Source, row.Target)));
            Seq<Guid> removed = restrictions.AllowDeleteObject
                ? toSeq(objects.SelectedObjects).Map(static member => member.InstanceId).Filter(id => !kept.Contains(id)).Strict() : [];
            return Seq<DocumentEdit>(new DocumentEdit.Change(new ObjectQuery.Ids(removed), new Documents.ObjectChange.Removed {
                Wires = toSeq(objects.SelectedWires.Except(protectedWires.Select(static row => row.Wire))).Strict(),
            }));
        }).Map(unit);

    private static IO<Unit> Disabled(EditorMainMenu menu, CanvasActions actions) {
        Seq<MenuItem> barred = Seq<(MenuItem Item, bool Allowed)>(
                (menu.EditCut, !DeletesRestricted(actions)),
                (menu.EditPaste, actions.AllowMakeObject),
                (menu.EditPasteExotic, actions.AllowMakeObject),
                (menu.EditDelete, !DeletesRestricted(actions)),
                (menu.EditDeleteData, actions.AllowObjectResponse),
                (menu.EditSelectAll, actions.AllowObjectSelect),
                (menu.EditGroup, actions.AllowMakeObject),
                (menu.EditChain, actions.AllowMakeObject && !DeletesRestricted(actions)),
                (menu.EditCluster, actions.AllowMakeObject && !DeletesRestricted(actions)))
            .Filter(static gate => !gate.Allowed)
            .Map(static gate => gate.Item)
            .Strict();
        return barred.MapM(static item => Scopes.Changed(() => item.Shortcut, value => item.Shortcut = value, Keys.None)
                >> Scopes.Changed(() => item.Enabled, value => item.Enabled = value, value: false))
            .Bind(_ => HostEvent.Of<EventArgs>(handler => menu.Edit.Opening += handler, handler => menu.Edit.Opening -= handler).Within(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CanvasEvents {
    internal static SelectionResult Pick(IDocumentObject owner, PointF position) {
        Document document = owner.Document;
        SelectionResult pick = new(document, position);
        pick.SetPickedObject(owner, owner is not GroupObject && (owner is not IPin
            || !document.Objects.ObjectsByDrawOrder(includeForeground: false, includeBackground: true).Any(item => ReferenceEquals(item, owner))));
        return pick;
    }

    internal static HostEvent<Unit> DocumentChanged(Canvas canvas)
        => HostEvent.Of<EventHandler, Unit>(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler,
            static deliver => (_, _) => deliver(unit));

    internal static IO<Unit> InDocument(Canvas canvas, Func<Document, IO<Unit>> attach)
        => from scope in IO.env
           let subscription = new DocumentSync.Attachment<Document>(attach)
           let open = IO.lift(() => canvas.Document).Bind(subscription.Set).OnMainThread.Scoped(Some(scope))
           from released in Scopes.Released(subscription.Set(target: null).OnMainThread)
           from changed in DocumentChanged(canvas).Within(_ => open)
           from mounted in open
           select unit;

    internal static IO<Unit> Follow(Canvas canvas, IO<Unit> refresh)
        => DocumentChanged(canvas).Within(_ => refresh) >> InDocument(canvas, document => ModelChanged(canvas, document).PerTurn().Within(_ => refresh));

    internal static HostEvent<Unit> ModelChanged(Canvas canvas, Document document)
        => DocumentHistory.Changed(document.Undo)
            + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStarted += handler, handler => document.Solution.SolutionStarted -= handler).Signal()
            + HostEvent.Of<SolutionEventArgs>(handler => document.Solution.SolutionStopped += handler, handler => document.Solution.SolutionStopped -= handler).Signal()
            + HostEvent.Of<EventHandler, Unit>(handler => canvas.DocumentModified += handler, handler => canvas.DocumentModified -= handler,
                static deliver => (_, _) => deliver(unit))
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectLayoutChanged += handler, handler => document.Objects.ObjectLayoutChanged -= handler).Signal()
            + HostEvent.Of<ObjectNameEventArgs>(handler => document.Objects.ObjectNameChanged += handler, handler => document.Objects.ObjectNameChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectEnabledChanged += handler, handler => document.Objects.ObjectEnabledChanged -= handler).Signal()
            + HostEvent.Of<ObjectEventArgs>(handler => document.Objects.ObjectSelectionChanged += handler, handler => document.Objects.ObjectSelectionChanged -= handler).Signal()
            + HostEvent.Of<AfterAddObjectEventArgs>(handler => document.Objects.ObjectAdded += handler, handler => document.Objects.ObjectAdded -= handler).Signal()
            + HostEvent.Of<AfterRemoveObjectEventArgs>(handler => document.Objects.ObjectRemoved += handler, handler => document.Objects.ObjectRemoved -= handler).Signal();
}
