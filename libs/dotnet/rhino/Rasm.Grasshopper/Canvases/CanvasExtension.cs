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

    internal IO<Unit> Within(Canvas canvas, Action<CanvasPaintEventArgs, Document> paint)
        => Of(canvas).Within(args => IO.lift(() => Optional(args.Canvas.Document).Iter(document => {
            using IDisposable projection = args.Graphics.ProjectionState();
            paint(args, document);
        })));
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

public closed record CanvasExtension {

    // --- [CASES]

    public sealed record Layer(CanvasPass Pass, Action<Canvas, Context, Skin> Paint) : CanvasExtension {
        public bool Replaces { get; init; }
    }

    public sealed record Marks(Func<IDocumentObject, Option<Action<Context, Skin>>> Mark) : CanvasExtension;

    public sealed record Highlight(Func<Seq<WireEnds>> Wires, float Glow = 4f) : CanvasExtension {
        internal IO<Unit> Paint(Canvas canvas)
            => IO.lift(() => {
                Atom<HashMap<WireEnds, WireShape>> cache = Atom(HashMap<WireEnds, WireShape>());
                return CanvasPass.BeforeWires.Within(canvas, (args, document) => {
                    RectangleF visible = canvas.VisibleFrame;
                    Type kind = WireShape.ShapeType ?? typeof(WireShapeDefault);
                    Seq<(WireEnds Ends, WireKind Kind, IParameterAttributes Outlet, IParameterAttributes Inlet)> wires = Wires().Distinct().Choose(ends =>
                        from source in Optional(document.Objects.FindParameter(ends.Source))
                        from target in Optional(document.Objects.FindParameter(ends.Target))
                        from outlet in Optional(source.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasOutlet)
                        from inlet in Optional(target.Attributes as IParameterAttributes).Filter(static attributes => attributes.HasInlet)
                        select (ends, WiresSkin.ResolveKind(source, target), outlet, inlet)).Strict();
                    HashMap<WireEnds, WireShape> shapes = cache.Swap(prior => toHashMap(wires.Map(row => (row.Ends, prior.Find(row.Ends)
                        .Filter(held => held.GetType() == kind && held.Source == row.Outlet.Outlet && held.Target == row.Inlet.Inlet)
                        .IfNone(() => WireShape.Create(row.Outlet, row.Inlet))))));
                    WiresSkin skin = args.Skin.Wires;
                    toSeq(wires.Choose(row => shapes.Find(row.Ends).Filter(shape => shape.Bounds.Intersects(visible)).Map(shape => (row.Kind, Shape: shape)))
                        .GroupBy(static row => row.Kind, static row => row.Shape))
                        .Iter(group => {
                            using Pen pen = new(skin.Glow, skin[group.Key].Outer.Width + Glow);
                            toSeq(group).Iter(shape => shape.Draw(args.Graphics.Content, pen));
                        });
                });
            }).Bind(static paint => paint);
    }

    public sealed record Denied(params Seq<CanvasAllowance> Allowances) : CanvasExtension;

    public sealed record Wiring(Func<IParameter, IParameter, bool> Make, Func<IParameter, IParameter, bool> Protect) : CanvasExtension;

    public sealed record Styled(GrasshopperTheme Theme) : CanvasExtension;

    public sealed record Nudging(IO<bool> Enabled) : CanvasExtension;

    public sealed record Interaction(Func<Canvas, IResponsive> Responder) : CanvasExtension;

    // --- [ATTACHMENT]

    public static IO<Unit> Attach(Canvas canvas, params Seq<CanvasExtension> extensions)
        => extensions.MapM(extension => extension switch {
            Layer layer => IO.lift(Fault.Unless(!layer.Replaces || layer.Pass.Replaceable, RhinoReason.Unsupported, layer.Pass))
                >> layer.Pass.Within(canvas, (args, _) => {
                    Optional(args as CanvasBackgroundPaintEventArgs).Filter(_ => layer.Replaces).Iter(static background => background.OverrideDefaultPainting());
                    layer.Paint(canvas, args.Graphics.ContentContext, args.Skin);
                }),
            Marks marks => CanvasPass.AfterObjects.Within(canvas, (args, document) => {
                RectangleF visible = canvas.VisibleFrame;
                Context context = args.Graphics.ContentContext;
                toSeq(document.Objects.Forwards).Filter(item => item.Attributes.Intersects(visible)).Choose(marks.Mark).Iter(draw => draw(context, args.Skin));
            }),
            Highlight highlight => highlight.Paint(canvas),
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
                IO.lift(() => canvas.RegisterIResponsive(responsive)),
                _ => IO.lift(() => canvas.UnregisterIResponsive(responsive)))),
        }).Map(unit);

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
        => from scope in IO.env
           from slot in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let restrict = IO.lift(() => Conversions.Required(canvas.Document, subject: nameof(canvas.ViewportDragging))).Bind(document => Scopes.Replace(slot, Scopes.Changed(
               () => canvas.ViewportDragging,
               value => ignore(ReferenceEquals(document, canvas.Document)
                   ? (canvas.ViewportDragging = value)
                   : (document.ViewportDragging = value)), value: false)))
           from released in Scopes.Released(Scopes.Clear(slot))
           from initial in restrict
           from changed in HostEvent.Of<EventHandler, EventArgs>(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler,
               static deliver => (_, args) => deliver(args)).Within(_ => restrict.Scoped(Some(scope)))
           select unit;

    private static ResponseHooks Guarded(Canvas canvas) {
        ResponseHooks guard = new();
        guard.KeyDownHook += args => args is { IsChar: true, Key: Keys.Delete or Keys.Backspace } && canvas.Document is { } document &&
            !document.Objects.Forwards.Any(static item => item.Attributes is IResponsive { Responder.HasFocus: true })
                ? fun(canvas.DeleteSelection)().Return(Response.Handled)
                : Response.Ignored;
        guard.MouseDownHook += args => args.Buttons is MouseButtons.Primary
            && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(args.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
            ? Response.Handled
            : Response.Ignored;
        canvas.PushFocus(guard);
        return guard;
    }

    private static IO<Unit> Disabled(EditorMainMenu menu, CanvasActions actions) {
        Seq<MenuItem> barred = Seq<(MenuItem Item, bool Allowed)>(
                (menu.EditCut, actions.AllowDeleteObject),
                (menu.EditPaste, actions.AllowMakeObject),
                (menu.EditPasteExotic, actions.AllowMakeObject),
                (menu.EditDelete, actions.AllowDeleteObject && actions.AllowDeleteWire && actions.DeleteWireFilter is null),
                (menu.EditDeleteData, actions.AllowObjectResponse),
                (menu.EditSelectAll, actions.AllowObjectSelect),
                (menu.EditGroup, actions.AllowMakeObject),
                (menu.EditChain, actions.AllowMakeObject && actions.AllowDeleteObject),
                (menu.EditCluster, actions.AllowMakeObject && actions.AllowDeleteObject))
            .Filter(static gate => !gate.Allowed)
            .Map(static gate => gate.Item)
            .Strict();
        return barred.MapM(static item => Scopes.Changed(() => item.Shortcut, value => item.Shortcut = value, Keys.None)
                >> Scopes.Changed(() => item.Enabled, value => item.Enabled = value, value: false))
            .Bind(_ => HostEvent.Of<EventArgs>(handler => menu.Edit.Opening += handler, handler => menu.Edit.Opening -= handler).Within(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false))));
    }
}
