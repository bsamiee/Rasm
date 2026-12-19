using Eto.Drawing;
using Eto.Forms;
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
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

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
    private partial HostEvent<CanvasPaintEventArgs> Of(Canvas canvas);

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

    // --- [CASES]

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
            => IO.lift(static () => Atom(Option<WireTrace>.None)).Bind(traced =>
                CanvasPass.BeforeWires.Within(canvas, (args, document) => traced.Swap(prior => Some(Traced(document, prior))).Iter(trace => Drawn(args, canvas.VisibleFrame, trace)))
                >> Changed.PerTurn().Within(_ => IO.lift(canvas.ScheduleRedraw)));

        private WireTrace Traced(Document document, Option<WireTrace> prior) {
            Type kind = Optional(WireShape.ShapeType).IfNone(typeof(WireShapeDefault));
            HashMap<WireEnds, (WireKind Kind, WireShape Shape)> reusable = prior.Filter(held => held.Kind == kind && ReferenceEquals(held.Document, document))
                .Map(static held => held.Shapes).IfNone([]);
            return new(document, kind, toHashMap(Wires().Distinct().Choose(ends =>
                from source in Optional(document.Objects.FindParameter(ends.Source))
                from target in Optional(document.Objects.FindParameter(ends.Target))
                where Connections.IsWhole(source, target)
                from outlet in Optional(source.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasOutlet)
                from inlet in Optional(target.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasInlet)
                let shape = reusable.Find(ends).Map(static row => row.Shape)
                    .Filter(held => held.Source == outlet.Outlet && held.Target == inlet.Inlet)
                    .IfNone(() => WireShape.Create(outlet, inlet))
                select (ends, (WiresSkin.ResolveKind(source, target), shape)))));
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

    private sealed record WireTrace(Document Document, Type Kind, HashMap<WireEnds, (WireKind Kind, WireShape Shape)> Shapes);

    public sealed record Denied(params Seq<CanvasAllowance> Allowances) : CanvasExtension;

    public sealed record Wiring(Func<IParameter, IParameter, bool> Make, Func<IParameter, IParameter, bool> Protect) : CanvasExtension;

    public sealed record Styled(GrasshopperTheme Theme) : CanvasExtension;

    public sealed record Nudging(IO<bool> Enabled) : CanvasExtension;

    public sealed record Interaction(Func<Canvas, IResponsive> Responder) : CanvasExtension;

    public sealed record Attached(Func<Canvas, Document, IO<Unit>> Body) : CanvasExtension;

    // --- [ATTACHMENT]

    public static IO<Unit> Attach(Canvas canvas, params Seq<CanvasExtension> extensions)
        => extensions.MapM(extension => extension switch {
            Layer layer => IO.lift(Fault.Unless(!layer.Replaces || layer.Pass.Replaceable, RhinoReason.Unsupported, layer.Pass))
                >> layer.Pass.Within(canvas, args => layer.Paint(canvas, layer.ControlSpace ? args.Graphics.ControlContext : args.Graphics.ContentContext, args.Skin))
                >> when(layer.Replaces, HostEvent.Of<CanvasBackgroundPaintEventArgs>(handler => canvas.BeforePaintBackground += handler,
                    handler => canvas.BeforePaintBackground -= handler).Within(static args => IO.lift(args.OverrideDefaultPainting))).As()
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
        }).Map(unit).BracketFail().OnMainThread;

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
               && (item.Command.Action is CanvasAction.Run or CanvasAction.Edit or CanvasAction.Toggle
                   || item.Command.Action is CanvasAction.Picked && item.Placement is FloatingPlacement.Object)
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
                   current.Close();
               })).OnMainThread)
           let normal = created.Colour
           let redraw = IO.lift(canvas.ScheduleRedraw)
           let refresh = Refreshed(canvas, item, created) >> redraw
           let colour = fun((bool active) => IO.lift(() => created.ModifyColour(active
               ? item.CheckedColour.IfNone(() => canvas.Skin.Shades[ShadeKind.NormalSelected].Apex) : normal)) >> redraw)
           from followed in item.Command.Action switch {
               CanvasAction.Toggle toggle => toggle.State.Read.Bind(colour) >> toggle.State.Changed(colour)
                   >> CanvasAppearance.Watch(canvas).Within(_ => toggle.State.Read.Bind(colour)),
               _ => unitIO,
           }
           from refreshed in refresh >> CanvasEvents.DocumentChanged(canvas).Within(_ => refresh)
               >> CanvasEvents.InDocument(canvas, document => CanvasEvents.ModelChanged(canvas, document).PerTurn().Within(_ => refresh))
               >> (item.Changed + HostEvent.Of<ProjectionChangedEventArgs>(handler => canvas.ProjectionChanged += handler,
                   handler => canvas.ProjectionChanged -= handler).Signal()).PerTurn().Within(_ => refresh)
           select unit;

    private sealed record FloatingPress(Document? Document, IDocumentObject? Object);

    private static FloatingButton Added(Canvas canvas, Floating item, FloatingButtonCollection buttons) {
        Ref<Option<FloatingPress>> pressed = Ref(Option<FloatingPress>.None);
        Option<(Option<SelectionResult> Hit, IDocumentObject? Object)> Target(FloatingButton button)
            => from target in button.Enabled ? Current(canvas, item.Placement) : None
               let hit = Picked(target)
               where item.Command.Available(canvas, hit)
               select (Hit: hit, target.Object);
        bool Held(Option<FloatingPress> press, IDocumentObject? target)
            => press.Exists(held => ReferenceEquals(held.Document, canvas.Document) && ReferenceEquals(held.Object, target));
        Response Relayed(Option<FloatingButtonHandler> handler, FloatingButton button, MouseEventArgs args)
            => handler.Map(relay => relay(button, args)).IfNone(Response.Ignored);
        Response Down(FloatingButton button, MouseEventArgs args)
            => pressed.Swap(_ => (args.Buttons is MouseButtons.Primary ? Target(button) : None).Map(target => new FloatingPress(canvas.Document, target.Object))).IsSome
                ? Relayed(item.MouseDown, button, args)
                : Response.Ignored;
        Response Up(FloatingButton button, MouseEventArgs args)
            => Target(button).Exists(target => Held(pressed.Value, target.Object)) ? Relayed(item.MouseUp, button, args) : Response.Ignored;
        Response Click(FloatingButton button, MouseEventArgs _) {
            Option<FloatingPress> before = pressed.Exchange(static _ => None).Run();
            return Target(button).Filter(target => Held(before, target.Object)).Match(
                Some: target => item.Command.Execute(canvas, target.Hit).Return(Response.Handled),
                None: static () => Response.Ignored);
        }
        string info = item.Command.Nomen.Info;
        IIcon? icon = item.Command.Icon.ValueUnsafe();
        Color? colour = item.Colour.ToNullable();
        _ = (item.Placement switch {
            FloatingPlacement.Corner corner => Some(corner.Position),
            _ => Option<FloatingPosition>.None,
        }).Match(
            Some: position => buttons.Add(position, item.Id, info, colour, icon, Click, Down, Up),
            None: () => buttons.AddAnchored(item.Placement switch {
                FloatingPlacement.Anchor anchor => anchor.ContentPoint,
                _ => PointF.Empty,
            }, item.Id, info, colour, icon, Click, Down, Up));
        return buttons[item.Id];
    }

    private static IO<Unit> Refreshed(Canvas canvas, Floating item, FloatingButton button)
        => from current in IO.lift(() => Current(canvas, item.Placement))
           from enabled in IO.lift(() => button.Enabled = current.Exists(target => item.Command.Available(canvas, Picked(target))))
           from shown in current.Match(
               Some: target => target.Point.Traverse(point => IO.lift(() => button.ModifyAnchor(point, immediate: true)) >> IO.lift(button.Show)).As().Map(unit),
               None: () => IO.lift(button.Hide))
           select unit;

    private static Option<(Option<PointF> Point, IDocumentObject? Object)> Current(Canvas canvas, FloatingPlacement placement)
        => placement switch {
            FloatingPlacement.Corner or FloatingPlacement.Anchor => Some((Option<PointF>.None, (IDocumentObject?)null)),
            FloatingPlacement.Target target => Optional(canvas.Document).Bind(target.Resolve).Filter(Finite)
                .Map(static point => (Some(point), (IDocumentObject?)null)),
            FloatingPlacement.Object item => Optional(canvas.Document).Bind(document => item.Query.Find(document) switch {
                [var owner] when item.Locate(owner.Attributes) is var anchor && Finite(anchor) => Some((Some(anchor), (IDocumentObject?)owner)),
                _ => None,
            }),
        };

    private static Option<SelectionResult> Picked((Option<PointF> Point, IDocumentObject? Object) target)
        => target.Object is { Document: not null } owner ? target.Point.Map(point => CanvasEvents.Pick(owner, point)) : None;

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
                ? Session.Run(DeleteRestricted(document, canvas.AllowedActions)).Return(Response.Handled)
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
        => DocumentEdit.Apply(document, ("Delete", "Selection"), new DocumentEdit.Effect(actions => IO.lift(() => {
            ObjectList objects = document.Objects;
            IDocumentObject Root(IDocumentObject item) => item.ParentObject is { } parent ? Root(parent) : item;
            Seq<(WireEnds Wire, IDocumentObject Source, IDocumentObject Target, bool Protected)> wires = toSeq(objects.AllWires).Choose(wire =>
                from source in Optional(objects.FindParameter(wire.Source))
                from target in Optional(objects.FindParameter(wire.Target))
                select (wire, Root(source), Root(target), !restrictions.AllowDeleteWire || (restrictions.DeleteWireFilter?.Invoke((source, target)) ?? false))).Strict();
            HashSet<Guid> preserved = toHashSet(wires.Filter(static wire => wire.Protected).Bind(static wire => Seq(wire.Source.InstanceId, wire.Target.InstanceId)));
            IDocumentObject[] selected = restrictions.AllowDeleteObject ? objects.SelectedObjects.Where(member => !preserved.Contains(member.InstanceId)).ToArray() : [];
            HashSet<Guid> removed = toHashSet(selected.Select(static member => member.InstanceId));
            HashSet<WireEnds> selectable = toHashSet(wires.Filter(wire => !wire.Protected
                && !removed.Contains(wire.Source.InstanceId) && !removed.Contains(wire.Target.InstanceId)).Map(static wire => wire.Wire));
            _ = document.Methods.DeleteObjects(selected, objects.SelectedWires.Where(selectable.Contains).ToArray(), actions);
        }))).Map(unit);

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
           from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from revision in IO.lift(static () => Ref((Document: (Document?)null, Revision: 0L)))
           let open = (
               from document in IO.lift(() => canvas.Document)
               from prior in revision.Exchange(held => ReferenceEquals(held.Document, document) ? held : (document, held.Revision + 1))
               from mounted in unless(ReferenceEquals(prior.Document, document), Scopes.Clear(slot) >> when(document is not null,
                   from owned in Scopes.Owned(IO.lift(() => attach(document!)).Flatten())
                   from published in ReferenceEquals(canvas.Document, document) && revision.Value.Revision == prior.Revision + 1
                       ? slot.SwapIO(_ => Some(owned)).Map(unit)
                       : owned.Release
                   select unit).As()).As()
               select unit).OnMainThread.Scoped(Some(scope))
           from released in Scopes.Released(Scopes.Clear(slot).OnMainThread)
           from changed in DocumentChanged(canvas).Within(_ => open)
           from mounted in open
           select unit;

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
