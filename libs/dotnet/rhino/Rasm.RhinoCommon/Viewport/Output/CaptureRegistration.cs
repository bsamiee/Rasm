using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

/// <summary>Registers replaceable viewport passes against one camera, pixel window, and document state.</summary>
public sealed class CaptureRegistration {
    private CaptureRegistration(uint document, Guid viewport, CameraView full, CameraView camera, Rectangle window,
        DocumentStamp scene, HashSet<Guid> objects, HashMap<Guid, uint> clipping)
        => (Document, Viewport, FullCamera, Camera, Window, Scene, Objects, Clipping)
            = (document, viewport, full, camera, window, scene, objects, clipping);

    public uint Document { get; }
    public Guid Viewport { get; }
    public CameraView FullCamera { get; }
    public CameraView Camera { get; }
    public Rectangle Window { get; }
    public DocumentStamp Scene { get; }
    public HashSet<Guid> Objects { get; }
    public HashMap<Guid, uint> Clipping { get; }

    public static IO<CaptureRegistration> Open(RhinoDoc doc, ViewportTarget target, CameraView camera, Option<Rectangle> crop = default)
        => Viewports.With(doc, target, row =>
            from full in IO.lift(() => camera.In(Viewports.Units(doc, row.Viewport)))
            let window = crop.IfNone(() => new Rectangle(System.Drawing.Point.Empty, full.Pixels))
            from framed in IO.lift(full.Cropped(window))
            from scene in DocumentEvents.Stamp(doc)
            from visible in IO.lift(() => Visibility(doc, row.Viewport))
            select new CaptureRegistration(doc.RuntimeSerialNumber, row.Viewport.Id, full, framed, window, scene, visible.Objects, visible.Clips))
            .OnMainThread;

    /// <summary>Supplies a detached projection for editable geometry and checks the source after the operation.</summary>
    public IO<T> Project<T>(RhinoDoc doc, Func<ViewportInfo, IO<T>> read)
        => Viewports.With(doc, new ViewportTarget.Id(Viewport), row =>
            from current in Validate(doc, row.Viewport)
            from projection in use(IO.lift(() => Projection(Camera, Viewport)))
            from value in read(projection)
            from stillCurrent in Validate(doc, row.Viewport)
            select value).OnMainThread;

    internal IO<Unit> Validate(RhinoDoc doc, RhinoViewport viewport)
        => (from owner in IO.lift(() => Fault.Unless(doc.RuntimeSerialNumber == Document && viewport.Id == Viewport, RhinoReason.Mismatched, (Document, Viewport)))
            from scene in DocumentEvents.Stamp(doc)
            from visible in IO.lift(() => Visibility(doc, viewport))
            from current in IO.lift(Fault.Unless(scene == Scene && Objects == visible.Objects && Clipping == visible.Clips,
                RhinoReason.Mismatched, (Document, Viewport, Window)))
            select current).OnMainThread;

    internal static Fin<ViewportInfo> Projection(CameraView camera, Guid viewport)
        => camera.Projection().Map(projection => {
            projection.Id = viewport;
            return projection;
        });

    private static (HashSet<Guid> Objects, HashMap<Guid, uint> Clips) Visibility(RhinoDoc doc, RhinoViewport viewport) {
        ActiveSpace space = Viewports.SpaceIn(viewport) == Space.Page ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace;
        Guid view = viewport.Id;
        HashSet<int> shown = toHashSet(doc.Layers.Where(layer => !layer.IsDeleted && layer.IsVisible && layer.PerViewportIsVisible(view))
            .Select(static layer => layer.Index));
        ObjectEnumeratorSettings visible = new() {
            SpaceFilter = space, ViewportFilter = viewport, NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        };
        return (toHashSet(doc.Objects.GetObjectList(visible).Where(item => shown.Contains(item.Attributes.LayerIndex)).Select(static item => item.Id)),
            toHashMap(doc.Objects.FindClippingPlanesForViewport(viewport, includeHidden: true)
                .Select(static clip => (clip.Id, clip.ClippingPlaneGeometry.DataCRC(0u)))));
    }
}
