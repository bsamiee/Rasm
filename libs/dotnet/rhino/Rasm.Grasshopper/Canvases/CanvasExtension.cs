using System.Collections.Generic;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CanvasPass {
    public static readonly CanvasPass BeforeBackground = new(true, static canvas => HostEvent.Of<EventHandler<CanvasBackgroundPaintEventArgs>, CanvasPaintEventArgs>(
        handler => canvas.BeforePaintBackground += handler, handler => canvas.BeforePaintBackground -= handler, static deliver => (_, args) => deliver(args)));
    public static readonly CanvasPass AfterBackground = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintBackground += handler, handler => canvas.AfterPaintBackground -= handler));
    public static readonly CanvasPass BeforeGroups = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintGroups += handler, handler => canvas.BeforePaintGroups -= handler));
    public static readonly CanvasPass AfterGroups = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintGroups += handler, handler => canvas.AfterPaintGroups -= handler));
    public static readonly CanvasPass BeforeWires = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintWires += handler, handler => canvas.BeforePaintWires -= handler));
    public static readonly CanvasPass AfterWires = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintWires += handler, handler => canvas.AfterPaintWires -= handler));
    public static readonly CanvasPass BeforeObjects = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.BeforePaintObjects += handler, handler => canvas.BeforePaintObjects -= handler));
    public static readonly CanvasPass AfterObjects = new(false, static canvas => HostEvent.Of<CanvasPaintEventArgs>(handler => canvas.AfterPaintObjects += handler, handler => canvas.AfterPaintObjects -= handler));

    public bool Replaceable { get; }

    [UseDelegateFromConstructor]
    internal partial HostEvent<CanvasPaintEventArgs> Of(Canvas canvas);
}

[SmartEnum]
public sealed partial class CanvasPermission {
    public static readonly CanvasPermission Drag = new(static actions => actions.AllowDrag, static (actions, allowed) => ignore(actions.AllowDrag = allowed));
    public static readonly CanvasPermission SelectWire = new(static actions => actions.AlloWireSelect, static (actions, allowed) => ignore(actions.AlloWireSelect = allowed));
    public static readonly CanvasPermission SelectObject = new(static actions => actions.AllowObjectSelect, static (actions, allowed) => ignore(actions.AllowObjectSelect = allowed));
    public static readonly CanvasPermission MakeWire = new(static actions => actions.AllowMakeWire, static (actions, allowed) => ignore(actions.AllowMakeWire = allowed));
    public static readonly CanvasPermission DeleteWire = new(static actions => actions.AllowDeleteWire, static (actions, allowed) => ignore(actions.AllowDeleteWire = allowed));
    public static readonly CanvasPermission ModifyWire = new(static actions => actions.AllowModifyWire, static (actions, allowed) => ignore(actions.AllowModifyWire = allowed));
    public static readonly CanvasPermission MakeObject = new(static actions => actions.AllowMakeObject, static (actions, allowed) => ignore(actions.AllowMakeObject = allowed));
    public static readonly CanvasPermission DeleteObject = new(static actions => actions.AllowDeleteObject, static (actions, allowed) => ignore(actions.AllowDeleteObject = allowed));
    public static readonly CanvasPermission ObjectResponse = new(static actions => actions.AllowObjectResponse, static (actions, allowed) => ignore(actions.AllowObjectResponse = allowed));
    public static readonly CanvasPermission DropFile = new(static actions => actions.AllowDropFile, static (actions, allowed) => ignore(actions.AllowDropFile = allowed));
    public static readonly CanvasPermission WireMenu = new(static actions => actions.AllowWireMenu, static (actions, allowed) => ignore(actions.AllowWireMenu = allowed));
    public static readonly CanvasPermission ObjectMenu = new(static actions => actions.AllowObjectMenu, static (actions, allowed) => ignore(actions.AllowObjectMenu = allowed));
    public static readonly CanvasPermission CanvasMenu = new(static actions => actions.AllowCanvasMenu, static (actions, allowed) => ignore(actions.AllowCanvasMenu = allowed));

    [UseDelegateFromConstructor]
    internal partial bool Allowed(CanvasActions actions);

    [UseDelegateFromConstructor]
    internal partial Unit Set(CanvasActions actions, bool allowed);
}

public closed record CanvasExtension {

    // --- [CASES]

    public sealed record Layer(CanvasPass Pass, Action<Canvas, Context, Skin> Paint) : CanvasExtension {
        public bool Replaces { get; init; }
    }

    public sealed record Marks(Func<IDocumentObject, Option<Action<Context, Skin>>> Mark) : CanvasExtension;

    public sealed record Highlight(Func<Seq<WireEnds>> Wires, float Glow = 4f) : CanvasExtension;

    public sealed record Denied(params Seq<CanvasPermission> Permissions) : CanvasExtension;

    public sealed record Wiring(Func<IParameter, IParameter, bool> Make, Func<IParameter, IParameter, bool> Protect) : CanvasExtension;

    public sealed record Styled(GrasshopperTheme Theme) : CanvasExtension;

    public sealed record Nudging(IO<bool> Enabled) : CanvasExtension;

    public sealed record Interaction(Func<Canvas, IResponsive> Responder) : CanvasExtension;

    // --- [ATTACHMENT]

    public static IO<Unit> Attach(Canvas canvas, params Seq<CanvasExtension> extensions)
        => extensions.MapM(extension => extension switch {
            Layer { Pass: var pass, Paint: var paint, Replaces: var replaces } =>
                from replaceable in IO.lift(() => Fault.Unless(!replaces || pass.Replaceable, RhinoReason.Unsupported, (pass, replaces)))
                from painted in Painted(pass.Of(canvas), (args, _) => Layered(args, replaces, paint))
                select unit,
            Marks { Mark: var mark } => Painted(CanvasPass.AfterObjects.Of(canvas), (args, document) => toSeq(document.Objects.Forwards.Where(item => item.Attributes.Intersects(args.Canvas.VisibleFrame)))
                .Iter(item => mark(item).Iter(draw => draw(args.Graphics.ContentContext, args.Skin)))),
            Highlight { Wires: var wires, Glow: var glow } => Highlighted(canvas, wires, glow),
            Denied { Permissions: var permissions } => Restricted(canvas, toHashSet(permissions)),
            Wiring { Make: var make, Protect: var protect } => Wired(canvas, make, protect),
            Styled { Theme: var theme } => theme.Scoped(canvas),
            Nudging { Enabled: var enabled } => ObjectPlacement.Nudged(canvas, enabled),
            Interaction { Responder: var responder } => IO.lift(() => responder(canvas)).Bind(responsive => Products.Acquired(
                IO.lift(() => canvas.RegisterIResponsive(responsive)),
                _ => IO.lift(() => canvas.UnregisterIResponsive(responsive)))),
        }).Map(static _ => unit);

    // --- [DRAWING]

    private static IO<Unit> Painted(HostEvent<CanvasPaintEventArgs> pass, Action<CanvasPaintEventArgs, Document> paint)
        => pass.Within(args => IO.lift(() => Optional(args.Canvas.Document).Iter(document => Projected(args, document, paint))));

    private static Unit Projected(CanvasPaintEventArgs args, Document document, Action<CanvasPaintEventArgs, Document> paint) {
        using IDisposable projection = args.Graphics.ProjectionState();
        paint(args, document);
        return unit;
    }

    private static void Layered(CanvasPaintEventArgs args, bool replaces, Action<Canvas, Context, Skin> paint) {
        Optional(args as CanvasBackgroundPaintEventArgs).Filter(_ => replaces).Iter(static background => background.OverrideDefaultPainting());
        paint(args.Canvas, args.Graphics.ContentContext, args.Skin);
    }

    private static IO<Unit> Highlighted(Canvas canvas, Func<Seq<WireEnds>> wires, float glow)
        => IO.lift(static () => Atom(HashMap<WireEnds, WireShape>())).Bind(drawn => Painted(CanvasPass.BeforeWires.Of(canvas), (args, document) => {
            HashMap<WireEnds, WireShape> prior = drawn.Value;
            Type kind = WireShape.ShapeType ?? typeof(WireShapeDefault);
            Seq<(WireEnds Ends, WireKind Kind, WireShape Shape)> shown = wires().Distinct().Choose(ends =>
                from source in Optional(document.Objects.FindParameter(ends.Source))
                from target in Optional(document.Objects.FindParameter(ends.Target))
                from outlet in Optional(source.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasOutlet)
                from inlet in Optional(target.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasInlet)
                select (ends, WiresSkin.ResolveKind(source, target), prior.Find(ends)
                    .Filter(shape => shape.GetType() == kind && (shape.Source, shape.Target) == (outlet.Outlet, inlet.Inlet))
                    .IfNone(() => WireShape.Create(outlet, inlet)))).Strict();
            drawn.Swap(_ => toHashMap(shown.Map(static wire => (wire.Ends, wire.Shape))));
            shown.Filter(wire => wire.Shape.Bounds.Intersects(args.Canvas.VisibleFrame))
                .GroupBy(static wire => wire.Kind, static wire => wire.Shape).AsIterable()
                .Iter(shapes => Glowed(args, shapes.Key, shapes.AsIterable(), glow));
        }));

    private static Unit Glowed(CanvasPaintEventArgs args, WireKind kind, IEnumerable<WireShape> shapes, float glow) {
        using Pen pen = new(args.Skin.Wires.Glow, args.Skin.Wires[kind].Outer.Width + glow);
        return toSeq(shapes).Iter(shape => shape.Draw(args.Graphics.Content, pen));
    }

    // --- [PERMISSIONS]

    private static IO<Unit> Restricted(Canvas canvas, LanguageExt.HashSet<CanvasPermission> denied)
        => from document in IO.lift(() => canvas.Document)
           from actions in IO.lift(() => canvas.AllowedActions)
           let allowed = fun((CanvasPermission permission) => !denied.Contains(permission) && permission.Allowed(actions))
           from barred in denied.ToSeq().MapM(permission => Products.Changed(() => permission.Allowed(actions), value => permission.Set(actions, value), false))
           from objects in Narrowed(() => canvas.WindowSelectObjects, value => canvas.WindowSelectObjects = value, allowed(CanvasPermission.SelectObject))
           from wires in Narrowed(() => canvas.WindowSelectWires, value => canvas.WindowSelectWires = value, allowed(CanvasPermission.SelectObject) && allowed(CanvasPermission.SelectWire))
           from groups in Narrowed(() => canvas.WindowSelectGroups, value => canvas.WindowSelectGroups = value, allowed(CanvasPermission.SelectObject))
           from dragging in Narrowed(
               () => canvas.ViewportDragging,
               value => Optional(canvas).Filter(held => ReferenceEquals(held.Document, document)).Iter(held => held.ViewportDragging = value),
               allowed(CanvasPermission.Drag))
           from guard in Products.Acquired(IO.lift(() => Guarded(canvas)), guard => IO.lift(() => canvas.PopFocus(guard)))
           from over in Products.Acquired(IO.lift(static () => Atom((Current: Option<IResponsive>.None, Left: Option<IResponsive>.None))), static over => IO.lift(() => Hovered(over, None)))
           from hovering in HostEvent.Of<MouseEventArgs>(handler => canvas.MouseMove += handler, handler => canvas.MouseMove -= handler).Within(args => IO.lift(() => Hovering(canvas, guard, over, args)))
           from menu in Optional(Editor.Instance).Filter(editor => ReferenceEquals(editor.Canvas, canvas)).Map(editor => Disabled((EditorMainMenu)editor.Menu, allowed, actions)).IfNone(unitIO)
           select unit;

    private static IO<Unit> Narrowed(Func<bool> read, Action<bool> write, bool allowed)
        => IO.lift(read).Bind(held => Products.Changed(read, write, held && allowed));

    private static Guard Guarded(Canvas canvas) {
        Guard guard = new();
        guard.KeyDownHook += args => (args.IsChar, args.Key, Typing(canvas)) switch {
            (true, Keys.Delete or Keys.Backspace, false) => fun(canvas.DeleteSelection)().Return(Response.Handled),
            _ => Response.Ignored,
        };
        guard.MouseDownHook += args => args.Buttons is MouseButtons.Primary
            && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(args.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
            ? Response.Handled
            : Response.Ignored;
        canvas.PushFocus(guard);
        return guard;
    }

    private static bool Typing(Canvas canvas) => Optional(canvas.Document).Exists(static document => document.Objects.Forwards.Any(static item => item.Attributes is IResponsive { Responder.HasFocus: true }));

    private static Unit Hovering(Canvas canvas, Guard guard, Atom<(Option<IResponsive> Current, Option<IResponsive> Left)> over, MouseEventArgs args) {
        Option<IResponsive> target = (args.Buttons, ReferenceEquals(canvas.FocusObject, guard)) switch {
            (MouseButtons.None, true) => Optional(canvas.ResponsivesBackwards.FirstOrDefault(responsive =>
                responsive.Responder.IsCoincident(args.Location, canvas.Map(args.Location, CoordinateSystem.Control, CoordinateSystem.Content)))),
            _ => None,
        };
        return Hovered(over, target).Return(target.Iter(found => found.Responder.MouseOver(new ResponseMouseArgs(canvas, args))));
    }

    private static Unit Hovered(Atom<(Option<IResponsive> Current, Option<IResponsive> Left)> over, Option<IResponsive> next)
        => over.Swap(held => (next, held.Current.Filter(prior => !next.Exists(target => ReferenceEquals(target, prior))))).Left.Iter(static left => left.Responder.MouseLeave());

    private static IO<Unit> Disabled(EditorMainMenu menu, Func<CanvasPermission, bool> allowed, CanvasActions actions) {
        Seq<MenuItem> barred = Seq<(MenuItem Item, bool Allowed)>(
                (menu.EditCut, allowed(CanvasPermission.DeleteObject)),
                (menu.EditPaste, allowed(CanvasPermission.MakeObject)),
                (menu.EditPasteExotic, allowed(CanvasPermission.MakeObject)),
                (menu.EditDelete, allowed(CanvasPermission.DeleteObject) && allowed(CanvasPermission.DeleteWire) && actions.DeleteWireFilter is null),
                (menu.EditDeleteData, allowed(CanvasPermission.ObjectResponse)),
                (menu.EditSelectAll, allowed(CanvasPermission.SelectObject)),
                (menu.EditGroup, allowed(CanvasPermission.MakeObject)),
                (menu.EditChain, allowed(CanvasPermission.MakeObject) && allowed(CanvasPermission.DeleteObject)),
                (menu.EditCluster, allowed(CanvasPermission.MakeObject) && allowed(CanvasPermission.DeleteObject)))
            .Filter(static gate => !gate.Allowed)
            .Map(static gate => gate.Item)
            .Strict();
        return barred.MapM(static item => Products.Changed(() => item.Shortcut, value => item.Shortcut = value, Keys.None))
            .Bind(_ => HostEvent.Of<EventArgs>(handler => menu.Edit.Opening += handler, handler => menu.Edit.Opening -= handler).Within(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false))));
    }

    // --- [WIRING]

    private static IO<Unit> Wired(Canvas canvas, Func<IParameter, IParameter, bool> make, Func<IParameter, IParameter, bool> protect)
        => from actions in IO.lift(() => canvas.AllowedActions)
           let allowed = Optional(actions.MakeWireFilter)
           let guarded = Optional(actions.DeleteWireFilter)
           from made in Products.Changed<Func<(IParameter source, IParameter target), bool>>(() => actions.MakeWireFilter, value => actions.MakeWireFilter = value,
               wire => allowed.ForAll(prior => prior(wire)) && Session.Run(IO.lift(() => make(wire.source, wire.target))).IfFail(false))
           from kept in Products.Changed<Func<(IParameter source, IParameter target), bool>>(() => actions.DeleteWireFilter, value => actions.DeleteWireFilter = value,
               wire => guarded.Exists(prior => prior(wire)) || Session.Run(IO.lift(() => protect(wire.source, wire.target))).IfFail(true))
           from fixedWires in Restricted(canvas, toHashSet(Seq(CanvasPermission.ModifyWire, CanvasPermission.WireMenu)))
           select unit;

    // --- [RESPONDERS]

    private sealed class Guard : Responses, IResponsive {
        public Responses Responder => this;
    }
}
