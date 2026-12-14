using System.Collections.Generic;
using System.Reflection;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Doc;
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
using Rasm.Grasshopper.Doc;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Canvases {

    // --- [POLICIES]

    private static readonly Seq<PropertyInfo> s_actionProperties = toSeq(typeof(CanvasActions).GetProperties(BindingFlags.Public | BindingFlags.Instance));

    public static IO<Unit> Restrict(Canvas canvas, Action<CanvasActions> restrict)
        => from document in IO.lift(() => canvas.Document)
           from next in IO.lift(() => {
               CanvasActions actions = new();
               s_actionProperties.Iter(property => property.SetValue(actions, property.GetValue(canvas.AllowedActions)));
               restrict(actions);
               return actions;
           })
           from allowed in s_actionProperties.TraverseM(property =>
               Replaced(() => property.GetValue(canvas.AllowedActions), value => property.SetValue(canvas.AllowedActions, value), _ => property.GetValue(next))).As()
           from objects in Replaced(() => canvas.WindowSelectObjects, value => canvas.WindowSelectObjects = value, held => held && next.AllowObjectSelect)
           from wires in Replaced(() => canvas.WindowSelectWires, value => canvas.WindowSelectWires = value, held => held && next.AllowObjectSelect && next.AlloWireSelect)
           from groups in Replaced(() => canvas.WindowSelectGroups, value => canvas.WindowSelectGroups = value, held => held && next.AllowObjectSelect)
           from dragging in Replaced(
               () => canvas.ViewportDragging,
                  value => Conversions.Present(ReferenceEquals(canvas.Document, document), canvas).Iter(held => held.ViewportDragging = value),
               held => held && next.AllowDrag)
           from guard in use(IO.lift(() => {
               Interaction guard = new();
               guard.KeyDownHook += e => Session.Run(() => e is { IsChar: true, Key: Keys.Delete or Keys.Backspace } ? Gated(canvas) : Response.Ignored, Response.Ignored);
               guard.MouseDownHook += e => e.Buttons is MouseButtons.Primary
                   && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                       || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(e.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
                   ? Response.Handled
                   : Response.Ignored;
               canvas.PushFocus(guard);
               return guard;
           }),
               guard => IO.lift(() => canvas.PopFocus(guard)))
           from over in use(IO.lift(static () => Atom(Option<IResponsive>.None)), static over => IO.lift(() => Hover(over, None)))
           from hovering in Handled<MouseEventArgs>(h => canvas.MouseMove += h, h => canvas.MouseMove -= h, args => {
               Option<IResponsive> target = args.Buttons is MouseButtons.None && ReferenceEquals(canvas.FocusObject, guard) ? ResponsiveAt(canvas, args.Location) : None;
               Hover(over, target);
               target.Iter(found => found.Responder.MouseOver(new ResponseMouseArgs(canvas, args)));
           })
           from menu in Optional(Editor.Instance).Filter(editor => ReferenceEquals(editor.Canvas, canvas))
               .Map(editor => Disabled((EditorMainMenu)editor.Menu, next)).IfNone(unitIO)
           select unit;

    public static IO<Unit> Wiring(Canvas canvas, Func<IParameter, IParameter, bool> make, Func<IParameter, IParameter, bool> protect)
        => Restrict(canvas, actions => {
            Option<Func<(IParameter source, IParameter target), bool>> allowed = Optional(actions.MakeWireFilter);
            Option<Func<(IParameter source, IParameter target), bool>> guarded = Optional(actions.DeleteWireFilter);
            actions.MakeWireFilter = wire => allowed.ForAll(prior => prior(wire)) && Session.Run(() => make(wire.source, wire.target), failed: false);
            actions.DeleteWireFilter = wire => guarded.Exists(prior => prior(wire)) || Session.Run(() => protect(wire.source, wire.target), failed: true);
            actions.AllowModifyWire = false;
            actions.AllowWireMenu = false;
        });

    private static IO<Unit> Replaced<T>(Func<T> read, Action<T> write, Func<T, T> change)
        => from prior in IO.lift(read)
           from next in IO.lift(() => change(prior))
           from released in Products.Released(when(IO.lift(() => EqualityComparer<T>.Default.Equals(read(), next)), IO.lift(() => write(prior))).As())
           from written in IO.lift(() => write(next))
           select unit;

    private static Unit Hover(Atom<Option<IResponsive>> over, Option<IResponsive> next) {
        Option<IResponsive> left = over.Value.Filter(held => !next.Exists(target => ReferenceEquals(target, held)));
        over.Swap(_ => next);
        return left.Iter(static held => held.Responder.MouseLeave());
    }

    private static Option<IResponsive> ResponsiveAt(Canvas canvas, PointF location) {
        PointF content = canvas.Map(location, CoordinateSystem.Control, CoordinateSystem.Content);
        return Optional(canvas.ResponsivesBackwards.FirstOrDefault(responsive => responsive.Responder.IsCoincident(location, content)));
    }

    private static IO<Unit> Disabled(EditorMainMenu menu, CanvasActions next) {
        Seq<MenuItem> barred = Seq<(MenuItem Item, bool Allowed)>(
                (menu.EditCut, next.AllowDeleteObject),
                (menu.EditPaste, next.AllowMakeObject),
                (menu.EditPasteExotic, next.AllowMakeObject),
                (menu.EditDelete, next.AllowDeleteObject && next.AllowDeleteWire && next.DeleteWireFilter is null),
                (menu.EditDeleteData, next.AllowObjectResponse),
                (menu.EditSelectAll, next.AllowObjectSelect),
                (menu.EditGroup, next.AllowMakeObject),
                (menu.EditChain, next.AllowMakeObject && next.AllowDeleteObject),
                (menu.EditCluster, next.AllowMakeObject && next.AllowDeleteObject))
            .Filter(static gate => !gate.Allowed).Map(static gate => gate.Item).Strict();
        return Products.Each(barred.Map(static item => Replaced(() => item.Shortcut, value => item.Shortcut = value, static _ => Keys.None))).Map(unit)
            >> Subscriptions.Inline<EventArgs>(h => menu.Edit.Opening += h, h => menu.Edit.Opening -= h).Attach(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false)));
    }

    private static Response Gated(Canvas canvas) {
        CanvasActions actions = canvas.AllowedActions;
        Optional(canvas.Document).Filter(static document => !document.Objects.Forwards.Any(static item => item.Attributes is IResponsive { Responder.HasFocus: true })).Iter(document => {
            Conversions.Present(actions.AllowDeleteWire, document.Objects).Match(
                Some: objects => Optional(actions.DeleteWireFilter).Iter(protect => toSeq(objects.SelectedWires)
                    .Filter(wire => (from source in Optional(objects.FindParameter(wire.Source))
                                     from target in Optional(objects.FindParameter(wire.Target))
                                     select (source, target)).Exists(protect))
                    .Strict().Iter(wire => objects.DeselectWire(wire))),
                None: () => document.Objects.DeselectAllWires());
            Conversions.Present(!actions.AllowDeleteObject, document.Methods).Iter(static methods => methods.DeselectAll());
        });
        return Response.Ignored;
    }

    // --- [EDITS]

    public static IO<Unit> Inline<T>(Canvas canvas, RectangleF frame, IDocumentObject owner, T current, Func<T, IO<Unit>> assign, Func<Grasshopper2.Undo.Action> snapshot)
        => IO.lift(static () => Conversions.Required(TypeAssistantServer.Find<T>(), subject: typeof(T).Name)).Bind(assistant => IO.lift(() => {
            Grasshopper2.Undo.Action undo = snapshot();
            Atom<(T Value, Option<IO<Unit>> Withdraw)> last = Atom((Value: current, Withdraw: Option<IO<Unit>>.None));
            canvas.ShowInlineEditor(frame, assistant.Format(current), text => Session.Run(
                IO.lift(() => assistant.Parse(null, text, Garden.Pear(current))).Bind(Apply)
                    .Catch(error => IO.pure<IResult>(Result<T>.Fail(error.Message, text))).As(),
                Result<T>.Fail("", text)),
                () => {
                    (T value, Option<IO<Unit>> withdraw) = last.Value;
                    (from remove in withdraw
                     select assistant.Same(value, current) ? remove : assign(current) >> remove)
                        .Iter(static restore => Session.Run(restore, unit));
                });

            IO<IResult> Apply(Result<T> parsed) {
                (T prior, Option<IO<Unit>> withdraw) = last.Value;
                return parsed.Success && !assistant.Same(parsed.Value, prior)
                    ? assign(parsed.Value)
                        .Bind(_ => withdraw.Match(Some: IO.pure, None: () => DocumentEdits.Recorded(owner, new Record(new VerbNoun("Edit", owner.Nomen.Name), undo))))
                        .Bind(remove => last.SwapIO(_ => (parsed.Value, Some(remove))))
                        .Map<IResult>(_ => parsed)
                    : IO.pure<IResult>(parsed);
            }
        }));

    // --- [DRAWING]

    public static IO<Unit> Overlay(Canvas canvas, Func<IDocumentObject, Option<Action<Context, Skin>>> mark)
        => Painted(h => canvas.AfterPaintObjects += h, h => canvas.AfterPaintObjects -= h, (args, document) => {
            Context context = args.Graphics.ContentContext;
            RectangleF visible = args.Canvas.VisibleFrame;
            document.Objects.Forwards.Where(item => item.Attributes.Intersects(visible)).AsIterable()
                .Iter(item => mark(item).Iter(draw => draw(context, args.Skin)));
        });

    internal static IO<Unit> Painted(Action<EventHandler<CanvasPaintEventArgs>> add, Action<EventHandler<CanvasPaintEventArgs>> remove, Action<CanvasPaintEventArgs, Document> paint, [CallerMemberName] string member = "")
        => Handled(add, remove, args => Optional(args.Canvas.Document).Iter(document => {
            using IDisposable projection = args.Graphics.ProjectionState();
            paint(args, document);
        }), member);

    private static IO<Unit> Handled<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Action<TArgs> handle, [CallerMemberName] string member = "")
        => use(() => {
            EventHandler<TArgs> handler = (_, args) => Session.Run(() => {
                handle(args);
                return unit;
            }, unit, member);
            add(handler);
            return handler;
        }, remove).Map(unit);

    // --- [VIEWING]

    public static IO<Unit> Frame(Canvas canvas, Seq<Guid> objects)
        => IO.lift(() => Bounds(canvas, objects)).Bind(bounds =>
            IO.lift(() => canvas.Navigate(bounds.AdjustSides(20f), (canvas.MinimumZoom, Math.Max(1f, canvas.Projection.Zoom)), Grasshopper2.UI.Animation.Duration.Normal)));

    public static IO<Bitmap> Capture(Canvas canvas, Option<Seq<Guid>> objects, Size size, bool background = true, bool wires = true, bool messages = true)
        => IO.lift(() => objects.Match(Some: ids => Bounds(canvas, ids), None: static () => (Fin<RectangleF>)RectangleF.Empty)
            .Bind(region => Optional(canvas.DrawToBitmap(region, size.Width, size.Height, background, wires, messages))
                .ToFin(Fault.Of(RhinoReason.Unfinished, objects.ToString()))));

    private static Fin<RectangleF> Bounds(Canvas canvas, Seq<Guid> objects)
        => Optional(canvas.Document)
            .Map(document => objects.Choose(id => Optional(document.Objects.Find(id))).Map(static item => item.Attributes.AggregateBounds))
            .Filter(static boxes => !boxes.IsEmpty)
            .Map(static boxes => boxes.BoundingBox())
            .ToFin(Fault.Of(RhinoReason.Missing, objects.ToString()));

    // --- [TRACKING]

    private sealed record Snapping(Canvas Canvas, SnappingConstraints Constraints);

    public static IO<Unit> Track(FlexControl control, RectangleF bounds, SizeF minimum, SizeF maximum, Func<RectangleF, IO<Unit>> placed)
        => use(IO.lift(() => Tracked(control, bounds, minimum, maximum, placed)), region => IO.lift(() => {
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

        Option<CanvasDrag> Began(PointF point) {
            RectangleF start = region.RegionBoundary;
            Option<Snapping> snapping = Optional(control as Canvas)
                .Filter(static canvas => canvas.Document is not null)
                .Map(static canvas => new Snapping(canvas, SnappingConstraints.CreateFromDocument(canvas.Document)));
            SnappingConstraints? constraints = snapping.Match(static held => ReferenceEquals(held.Canvas, Editor.Instance?.Canvas) ? held.Constraints : null, static () => null);
            ResizingFrame frame = new(start, minimum, maximum, constraints, SnappingSettings.Current);
            Option<Func<PointF, RectangleF>> step = frame.Begin(point, bands)
                ? Some<Func<PointF, RectangleF>>(location => {
                    frame.Continue(location);
                    return frame.Resized;
                })
                : Conversions.Present<Func<PointF, RectangleF>>(start.Contains(point), location => Moved(snapping, start, point.SizeTo(location), FlexControl.ShiftKeyDown));
            return step.Map(next => new CanvasDrag(location => Shown(next(location)), () => Shown(start)));
        }

        void Shown(RectangleF next) {
            region.RegionBoundary = next;
            Session.Run(placed(next), unit);
            region.OnRedrawRequired();
        }
    }

    private static RectangleF Moved(Option<Snapping> snapping, RectangleF start, SizeF offset, bool orthogonal)
        => snapping.Match(
            Some: held => {
                RectangleF visible = held.Canvas.VisibleFrame;
                (SnappingAction? x, SnappingAction? y) = Conversions.Present(Settings.CanvasSnapToObjects.Value, held.Constraints).Map<(SnappingAction?, SnappingAction?)>(constraints => {
                    constraints.SnapRectangle(start.Move(offset.Width, offset.Height), SnappingSettings.Current, visible, out SnappingAction? horizontal, out SnappingAction? vertical);
                    return (horizontal, vertical);
                }).IfNone((null, null));
                (SnappingAction? snapX, SnappingAction? snapY, SizeF move) = (orthogonal, Math.Abs(offset.Width) > Math.Abs(offset.Height)) switch {
                    (true, true) => (x, SnappingAction.HorizontalOrthoAction(start.Center.Round(), visible), new SizeF(offset.Width, 0f)),
                    (true, false) => (SnappingAction.VerticalOrthoAction(start.Center.Round(), visible), y, new SizeF(0f, offset.Height)),
                    _ => (x, y, offset),
                };
                (held.Canvas.SnapXAction, held.Canvas.SnapYAction) = (snapX, snapY);
                return start.Move(move.Width + (snapX?.ΔX ?? 0f), move.Height + (snapY?.ΔY ?? 0f));
            },
            None: () => start.Move(offset.Width, offset.Height));

    // --- [INTERACTIONS]

    private sealed class Interaction : Responses, IResponsive {
        public Responses Responder => this;
    }
}
