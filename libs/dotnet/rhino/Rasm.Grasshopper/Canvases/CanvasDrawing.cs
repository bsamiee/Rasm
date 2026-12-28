using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Documents;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CanvasDrawing {
    extension(Canvas canvas) {
        public IO<Unit> Draw(CanvasPass pass, Action<Context, Skin> paint, bool replaces = false, bool controlSpace = false, Option<HostEvent<Unit>> redraw = default)
            => Scopes.Attached(IO.lift(Fault.Unless(!replaces || pass.Replaceable, RhinoReason.Unsupported, pass))
                >> pass.Within(canvas, args => {
                    paint(controlSpace ? args.Graphics.ControlContext : args.Graphics.ContentContext, args.Skin);
                    _ = Optional(args as CanvasBackgroundPaintEventArgs).Filter(_ => replaces).Iter(static background => background.OverrideDefaultPainting());
                })
                >> Redrawn(canvas, redraw)).OnMainThread;

        public IO<Unit> Mark(Func<IDocumentObject, Option<Action<Context, Skin>>> mark, Option<ObjectQuery> objects = default, Option<HostEvent<Unit>> redraw = default)
            => Scopes.Attached(CanvasPass.AfterObjects.Within(canvas, (args, document) => {
                Context context = args.Graphics.ContentContext;
                RectangleF visible = canvas.VisibleFrame;
                _ = objects.IfNone(ObjectQuery.Everything).Find(document).Filter(item => item.Attributes.Intersects(visible)).Choose(mark).Iter(draw => draw(context, args.Skin));
            }) >> Redrawn(canvas, redraw)).OnMainThread;

        public IO<Unit> Highlight(Func<Seq<WireEnds>> wires, float glow = 4f, Option<HostEvent<Unit>> redraw = default)
            => Scopes.Attached(IO.lift(() => Fault.Unless(float.IsFinite(glow) && glow >= 0f, RhinoReason.OutOfRange, glow)
                .Map(_ => {
                    Option<WireTrace> prior = None;
                    return CanvasPass.BeforeWires.Within(canvas, (args, document) => {
                        WireTrace trace = Traced(document, wires(), prior);
                        prior = Some(trace);
                        Drawn(args, canvas.VisibleFrame, trace, glow);
                    });
                })).Flatten() >> Redrawn(canvas, redraw)).OnMainThread;
    }

    private static IO<Unit> Redrawn(Canvas canvas, Option<HostEvent<Unit>> changed)
        => changed.Traverse(source => source.PerTurn().Within(_ => IO.lift(canvas.ScheduleRedraw))).As().Map(unit);

    // --- [WIRES]

    private sealed record WireTrace(Document Document, HashMap<WireEnds, (WireKind Kind, WireShape Shape)> Shapes);

    private static WireTrace Traced(Document document, Seq<WireEnds> wires, Option<WireTrace> prior) {
        Type? kind = WireShape.ShapeType;
        HashMap<WireEnds, (WireKind Kind, WireShape Shape)> reusable = prior
            .Filter(held => kind is null && ReferenceEquals(held.Document, document)).Map(static held => held.Shapes).IfNone([]);
        return new(document, toHashMap(wires.Distinct().Choose(ends =>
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

    private static void Drawn(CanvasPaintEventArgs args, RectangleF visible, WireTrace trace, float glow) {
        WiresSkin skin = args.Skin.Wires;
        Graphics graphics = args.Graphics.Content;
        toSeq(trace.Shapes.Values.Where(row => row.Shape.Bounds.AdjustSides((skin[row.Kind].Outer.Width + glow) / 2f).Intersects(visible))
                .GroupBy(static row => row.Kind, static row => row.Shape))
            .Iter(group => {
                using Pen pen = new(skin.Glow, skin[group.Key].Outer.Width + glow);
                toSeq(group).Iter(shape => shape.Draw(graphics, pen));
            });
    }
}
