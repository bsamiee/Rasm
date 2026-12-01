using System.Collections.Generic;
using System.Reflection;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Rasm.Rhino;

namespace Rasm.Grasshopper.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Canvases {

    // --- [POLICIES]

    private static readonly Seq<PropertyInfo> ActionProperties = toSeq(typeof(CanvasActions).GetProperties(BindingFlags.Public | BindingFlags.Instance));

    public static IO<Unit> Restrict(Canvas canvas, Action<CanvasActions> restrict) =>
        from document in IO.lift(() => canvas.Document)
        from next in IO.lift(() => {
            CanvasActions actions = new();
            ActionProperties.Iter(property => property.SetValue(actions, property.GetValue(canvas.AllowedActions)));
            restrict(actions);
            return actions;
        })
        from allowed in ActionProperties.TraverseM(property =>
            Replaced(() => property.GetValue(canvas.AllowedActions), value => property.SetValue(canvas.AllowedActions, value), _ => property.GetValue(next))).As()
        from objects in Replaced(() => canvas.WindowSelectObjects, value => canvas.WindowSelectObjects = value, held => held && next.AllowObjectSelect)
        from wires in Replaced(() => canvas.WindowSelectWires, value => canvas.WindowSelectWires = value, held => held && next.AllowObjectSelect && next.AlloWireSelect)
        from groups in Replaced(() => canvas.WindowSelectGroups, value => canvas.WindowSelectGroups = value, held => held && next.AllowObjectSelect)
        from dragging in Replaced(
            () => canvas.ViewportDragging,
            value => {
                if (ReferenceEquals(canvas.Document, document)) canvas.ViewportDragging = value;
            },
            held => held && next.AllowDrag)
        from guard in use(IO.lift(() => Guarded(canvas)), guard => IO.lift(() => canvas.PopFocus(guard)))
        from over in use(IO.lift(static () => Ref(Option<IResponsive>.None)), static over => Hover(over, None))
        from hovering in Subscriptions.Inline<MouseEventArgs>(h => canvas.MouseMove += h, h => canvas.MouseMove -= h).Attach(args =>
            from target in IO.lift(() => args.Buttons is MouseButtons.None && ReferenceEquals(canvas.FocusObject, guard)
                ? toSeq(canvas.ResponsivesForwards).Rev().Find(responsive => responsive.Responder.IsCoincident(args.Location, canvas.Map(args.Location, CoordinateSystem.Control, CoordinateSystem.Content)))
                : None)
            from hovered in Hover(over, target)
            from entered in IO.lift(() => target.Iter(found => found.Responder.MouseOver(new ResponseMouseArgs(canvas, args))))
            select unit)
        from menu in Optional(Editor.Instance).Filter(editor => ReferenceEquals(editor.Canvas, canvas)).Match(
            Some: editor => Disabled((EditorMainMenu)editor.Menu, next),
            None: static () => unitIO)
        select unit;

    public static IO<Unit> Wiring(Canvas canvas, Func<IParameter, IParameter, bool> make, Func<IParameter, IParameter, bool> protect) =>
        Restrict(canvas, actions => {
            Option<Func<(IParameter source, IParameter target), bool>> allowed = Optional(actions.MakeWireFilter);
            Option<Func<(IParameter source, IParameter target), bool>> guarded = Optional(actions.DeleteWireFilter);
            actions.MakeWireFilter = wire => allowed.ForAll(prior => prior(wire)) && Session.Run(IO.lift(() => make(wire.source, wire.target)), failed: false);
            actions.DeleteWireFilter = wire => guarded.Exists(prior => prior(wire)) || Session.Run(IO.lift(() => protect(wire.source, wire.target)), failed: true);
            actions.AllowModifyWire = false;
            actions.AllowWireMenu = false;
        });

    private static IO<Unit> Replaced<T>(Func<T> read, Action<T> write, Func<T, T> change) =>
        from prior in IO.lift(read)
        from next in IO.lift(() => change(prior))
        from released in Products.Released(() => {
            if (EqualityComparer<T>.Default.Equals(read(), next)) write(prior);
        })
        from written in IO.lift(() => write(next))
        select unit;

    private static IO<Unit> Hover(Ref<Option<IResponsive>> over, Option<IResponsive> next) =>
        over.Exchange(_ => next).Bind(prior => IO.lift(() =>
            prior.Filter(held => !next.Exists(target => ReferenceEquals(target, held))).Iter(static held => held.Responder.MouseLeave())));

    private static IO<Unit> Disabled(EditorMainMenu menu, CanvasActions next) =>
        Seq<(MenuItem Item, bool Allowed)>(
                (menu.EditCut, next.AllowDeleteObject),
                (menu.EditPaste, next.AllowMakeObject),
                (menu.EditPasteExotic, next.AllowMakeObject),
                (menu.EditDelete, next.AllowDeleteObject && next.AllowDeleteWire && next.DeleteWireFilter is null),
                (menu.EditDeleteData, next.AllowObjectResponse),
                (menu.EditSelectAll, next.AllowObjectSelect),
                (menu.EditGroup, next.AllowMakeObject),
                (menu.EditChain, next.AllowMakeObject && next.AllowDeleteObject),
                (menu.EditCluster, next.AllowMakeObject && next.AllowDeleteObject))
            .Filter(static gate => !gate.Allowed)
            .Map(static gate => gate.Item)
            .Strict() switch {
                var barred =>
                    from shortcuts in barred.TraverseM(static item => Replaced(() => item.Shortcut, value => item.Shortcut = value, static _ => Keys.None)).As()
                    from opening in Subscriptions.Inline<EventArgs>(h => menu.Edit.Opening += h, h => menu.Edit.Opening -= h).Attach(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false)))
                    select unit,
            };

    private static Interaction Guarded(Canvas canvas) {
        Interaction guard = new();
        guard.KeyDownHook += e => Session.Run(IO.lift(() => e is { IsChar: true, Key: Keys.Delete or Keys.Backspace } ? Gated(canvas) : Response.Ignored), Response.Ignored);
        guard.MouseDownHook += e => e.Buttons is MouseButtons.Primary
            && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(e.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
            ? Response.Handled
            : Response.Ignored;
        canvas.PushFocus(guard);
        return guard;
    }

    private static Response Gated(Canvas canvas) {
        CanvasActions actions = canvas.AllowedActions;
        Optional(canvas.Document).Filter(static document => !toSeq(document.Objects.Forwards).Exists(static item => item.Attributes is IResponsive { Responder.HasFocus: true })).Iter(document => {
            if (!actions.AllowDeleteWire) document.Objects.DeselectAllWires();
            Optional(actions.DeleteWireFilter).Filter(_ => actions.AllowDeleteWire).Iter(protect => toSeq(document.Objects.SelectedWires)
                .Filter(wire => (from source in Optional(document.Objects.FindParameter(wire.Source))
                                 from target in Optional(document.Objects.FindParameter(wire.Target))
                                 select (source, target)).Exists(protect))
                .Iter(wire => document.Objects.DeselectWire(wire)));
            if (!actions.AllowDeleteObject) document.Methods.DeselectAll();
        });
        return Response.Ignored;
    }

    // --- [EDITS]

    public static IO<Unit> Inline<T>(Canvas canvas, RectangleF frame, IDocumentObject owner, T current, Func<T, IO<Unit>> assign, Func<Grasshopper2.Undo.Action> snapshot) =>
        from assistant in IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T).Name))
        from undo in IO.lift(snapshot)
        let recorded = memo(() => Optional(owner.Document).Bind(document => {
            VerbNoun name = new("Edit", owner.Nomen.Name);
            Option<Node> added = None;
            EventHandler<UndoNodeEventArgs> capture = (_, args) => {
                if (ReferenceEquals(args.Node.Record.Name, name)) added = Some(args.Node);
            };
            document.Undo.NodeAdded += capture;
            try {
                owner.AddUndoRecord(name, undo);
            } finally {
                document.Undo.NodeAdded -= capture;
            }
            return added.Map(node => (Document: document, Node: node));
        }))
        from last in IO.lift(() => Atom((Value: current, Changed: false, Recorded: false)))
        from shown in IO.lift(() => canvas.ShowInlineEditor(frame, assistant.Format(current),
            text => Session.Run(
                (from parsed in IO.lift(() => assistant.Parse(null, text, Garden.Pear(current)))
                 from changed in IO.lift(() => parsed.Success && last.Swap(prior => (parsed.Value, !assistant.Same(parsed.Value, prior.Value), prior.Recorded || !assistant.Same(parsed.Value, prior.Value))).Changed)
                 from applied in when(changed, assign(parsed.Value) >> IO.lift(() => ignore(recorded.Value))).As()
                 select (IResult)parsed).Catch(error => IO.pure<IResult>(Result<T>.Fail(error.Message, text))).As(),
                Result<T>.Fail("", text)),
            () => Session.Run(
                when(!assistant.Same(last.Value.Value, current), assign(current)).As()
                >> when(last.Value.Recorded, IO.lift(() => recorded.Value.Iter(static held => held.Document.Undo.Remove(held.Node)))).As(),
                unit)))
        select unit;

    // --- [DRAWING]

    public static IO<Unit> Overlay(Canvas canvas, Func<IDocumentObject, Option<Action<Context, Skin>>> mark) =>
        Painted(Subscriptions.Inline<CanvasPaintEventArgs>(h => canvas.AfterPaintObjects += h, h => canvas.AfterPaintObjects -= h), (args, document) => {
            Context context = args.Graphics.ContentContext;
            toSeq(document.Objects.Forwards)
                .Filter(item => item.Attributes.Intersects(args.Canvas.VisibleFrame))
                .Iter(item => mark(item).Iter(draw => draw(context, args.Skin)));
        });

    internal static IO<Unit> Painted(HostEvent<CanvasPaintEventArgs> stage, Action<CanvasPaintEventArgs, Document> paint) =>
        stage.Attach(args =>
            (from state in use(args.Graphics.ProjectionState)
             from painted in IO.lift(() => Optional(args.Canvas.Document).Iter(document => paint(args, document)))
             select unit).Bracket());

    // --- [VIEWING]

    public static IO<Unit> Frame(Canvas canvas, Seq<Guid> objects) =>
        from bounds in IO.lift(() => Bounds(canvas, objects))
        from framed in IO.lift(() => canvas.Navigate(bounds.AdjustSides(20f), (canvas.MinimumZoom, Math.Max(1f, canvas.Projection.Zoom)), Grasshopper2.UI.Animation.Duration.Normal))
        select unit;

    public static IO<Bitmap> Capture(Canvas canvas, Option<Seq<Guid>> objects, Size size, bool background = true, bool wires = true, bool messages = true) =>
        from region in IO.lift(() => objects.Match(Some: ids => Bounds(canvas, ids), None: static () => (Fin<RectangleF>)RectangleF.Empty))
        from bitmap in IO.lift(Optional(canvas.DrawToBitmap(region, size.Width, size.Height, background, wires, messages))
            .ToFin(Fault.Of(RhinoReason.Unfinished, objects.ToString())))
        select bitmap;

    private static Fin<RectangleF> Bounds(Canvas canvas, Seq<Guid> objects) =>
        Optional(canvas.Document)
            .Map(document => objects.Choose(id => Optional(document.Objects.Find(id))).Map(static item => item.Attributes.AggregateBounds))
            .Filter(static boxes => !boxes.IsEmpty)
            .Map(static boxes => boxes.BoundingBox())
            .ToFin(Fault.Of(RhinoReason.Missing, objects.ToString()));

    // --- [TRACKING]

    private sealed record Snapping(Canvas Canvas, SnappingConstraints Constraints);

    public static IO<Unit> Track(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed) =>
        use(IO.lift(() => Tracked(control, bounds, minimum, maximum, placed)), region => IO.lift(() => {
            control.PopFocus(region);
            control.UnregisterIResponsive(region);
            control.Cursor = Cursors.Default;
        })).Map(unit);

    private static Interaction Tracked(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed) {
        Interaction region = new() { RegionBoundary = bounds };
        Padding bands = Drags.Bands(minimum, maximum);
        region.MouseOverHook += e => control.Cursor = Optional(new ResizingFrame(region.RegionBoundary, minimum, maximum).CursorAt(e.ContentLocation, bands)).IfNone(Cursors.Default);
        region.MouseLeaveHook += () => control.Cursor = Cursors.Default;
        region.OnDrag(() => control as Canvas, Began);
        control.RegisterIResponsive(region);
        return region;

        Option<Drag> Began(PointF point) {
            RectangleF start = region.RegionBoundary;
            Option<Snapping> snapping = Optional(control as Canvas)
                .Filter(static canvas => canvas.Document is not null)
                .Map(static canvas => new Snapping(canvas, SnappingConstraints.CreateFromDocument(canvas.Document)));
            ResizingFrame frame = new(start, minimum, maximum, snapping.Filter(static held => ReferenceEquals(held.Canvas, Editor.Instance?.Canvas)).Map(static held => held.Constraints).ValueUnsafe(), SnappingSettings.Current);
            Option<Func<PointF, RectangleF>> step = frame.Begin(point, bands)
                ? Some<Func<PointF, RectangleF>>(location => {
                    frame.Continue(location);
                    return frame.Resized;
                })
                : Conversions.Present<Func<PointF, RectangleF>>(start.Contains(point), location => Moved(snapping, start, point.SizeTo(location), FlexControl.ShiftKeyDown));
            return step.Map(next => new Drag(location => Shown(next(location)), () => Shown(start)));
        }

        void Shown(RectangleF next) {
            region.RegionBoundary = next;
            Session.Run(placed(next), unit);
            region.OnRedrawRequired();
        }
    }

    private static RectangleF Moved(Option<Snapping> snapping, RectangleF start, SizeF offset, bool orthogonal) =>
        snapping.Match(
            Some: held => {
                SnappingAction? edgeX = null;
                SnappingAction? edgeY = null;
                if (Settings.CanvasSnapToObjects.Value) held.Constraints.SnapRectangle(start.Move(offset.Width, offset.Height), SnappingSettings.Current, held.Canvas.VisibleFrame, out edgeX, out edgeY);
                bool wide = Math.Abs(offset.Width) > Math.Abs(offset.Height);
                SnappingAction? x = orthogonal && !wide ? SnappingAction.VerticalOrthoAction(start.Center.Round(), held.Canvas.VisibleFrame) : edgeX;
                SnappingAction? y = orthogonal && wide ? SnappingAction.HorizontalOrthoAction(start.Center.Round(), held.Canvas.VisibleFrame) : edgeY;
                (held.Canvas.SnapXAction, held.Canvas.SnapYAction) = (x, y);
                return start.Move((orthogonal && !wide ? 0f : offset.Width) + (x?.ΔX ?? 0f), (orthogonal && wide ? 0f : offset.Height) + (y?.ΔY ?? 0f));
            },
            None: () => start.Move(offset.Width, offset.Height));

    // --- [INTERACTIONS]

    private sealed class Interaction : Responses, IResponsive {
        public Responses Responder => this;
    }
}
