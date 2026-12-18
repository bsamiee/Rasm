using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CameraSource {
    public sealed record Port(ViewportTarget Target) : CameraSource;

    public sealed record Stored(ViewInfo View) : CameraSource;

    public sealed record Projected(ViewportInfo Projection, Size Pixels) : CameraSource;

    public sealed record Named(string View) : CameraSource;

    public sealed record Rendered(Option<RenderView> View = default) : CameraSource;

    public static StateReading<Option<(Guid Viewport, CameraView Camera)>> Live(RhinoDoc doc, ViewportTarget target) {
        Atom<Option<(Guid Viewport, CameraView Camera)>> last = Atom(Option<(Guid Viewport, CameraView Camera)>.None);
        IO<Option<(Guid Viewport, CameraView Camera)>> read = (Viewports.With(doc, target, row =>
            Read(doc, row).Map(camera => Some((Viewport: row.Viewport.Id, Camera: camera))))
            | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<(Guid Viewport, CameraView Camera)>.None)))
            .Bind(next => last.SwapIO(prior => next.Exists(current => prior.Exists(previous =>
                previous.Viewport == current.Viewport && previous.Camera.SameProjection(current.Camera))) ? prior : next)).OnMainThread;
        return new(read, new HostEvent<Option<(Guid Viewport, CameraView Camera)>>(nameof(Live), deliver =>
            Viewports.Changed(doc).PerTurn().Within(_ => read.Bind(view => IO.lift(() => deliver(view)))))
            .Distinct(static _ => unit, static view => view).Signal().Feed);
    }

    private static IO<CameraView> Read(RhinoDoc doc, ViewportRef row)
        => use(() => new ViewInfo(row.Viewport)).Bind(view =>
            IO.lift(Viewed(view.Viewport, row.Viewport.Size, Viewports.Units(doc, Some(row.Viewport)), Some(FocalBlur.Of(view)))));

    public IO<CameraView> Read(RhinoDoc doc)
        => (this switch {
            Port { Target: var target } => Viewports.With(doc, target, row => Read(doc, row)),
            Stored { View: var view } => IO.lift(() => Viewed(view, doc.ModelUnits)),
            Projected { Projection: var projection, Pixels: var pixels } => IO.lift(() => Viewed(projection, pixels, doc.ModelUnits, None)),
            Named { View: var name } => NamedViews.Read(doc, name, view => IO.lift(Viewed(view, doc.ModelUnits))),
            Rendered { View: var chosen } => chosen.Fold(
                (from source in use(() => new Rhino.Render.RenderSourceView(doc))
                 from view in use(Calls.Of(source.GetViewInfo))
                 from camera in IO.lift(Viewed(view, doc.ModelUnits))
                 select camera).Bracket(),
                (read, view) => view switch {
                    RenderView.Active or RenderView.Specific => new Port(view.Target).Read(doc),
                    RenderView.Named named => new Named(named.View).Read(doc),
                    RenderView.Snapshot => RenderSettingsSource.Within(doc, [view.Chosen], read),
                }),
        }).OnMainThread;

    private static Fin<CameraView> Viewed(ViewInfo view, LengthUnit unit) {
        ViewportInfo camera = view.Viewport;
        return Viewed(camera, camera.ScreenPort.Size, unit, Some(FocalBlur.Of(view)));
    }

    internal static Fin<CameraView> Viewed(ViewportInfo camera, Size pixels, LengthUnit unit, Option<FocalBlur> blur)
        => from pose in CameraPose.Of(camera)
           from window in FrustumWindow.Read(camera)
           select new CameraView(pose, window, pixels, unit) { Blur = blur };
}

public readonly union CameraFitBounds(BoundingBox, Sphere);

public readonly union CameraOrientation(DefinedViewportProjection, IsometricCamera);

public readonly union CameraFitContents(Seq<GeometryBase>, BoundingBox);

public closed record CameraFit {
    public sealed record Dolly(CameraFitContents Shown, double Border) : CameraFit;

    public sealed record Extents(CameraFitBounds Bounds, Option<double> HalfAngle = default) : CameraFit;

    public sealed record Standard(CameraOrientation Direction) : CameraFit;

    public sealed record Window(Rectangle Area) : CameraFit;

    public sealed record Photograph(Seq<(Point3d World, System.Drawing.Point Screen)> Pairs) : CameraFit;

    public IO<CameraPose> Pose(RhinoDoc doc, ViewportTarget target) => Viewports.With(doc, target, row => Fit(row).Bind(static camera => IO.lift(CameraPose.Of(camera)))).OnMainThread;

    private IO<ViewportInfo> Fit(ViewportRef row)
        => this switch {
            Dolly { Border: not (>= 0d and < double.PositiveInfinity) and var border } => IO.fail<ViewportInfo>(Fault.Of(RhinoReason.OutOfRange, border)),
            Dolly dolly => Fitted(row.Viewport, camera => dolly.Shown switch {
                Seq<GeometryBase> geometry => camera.DollyExtents(geometry, dolly.Border),
                BoundingBox box => camera.DollyExtents(box, dolly.Border),
            }),
            Extents fit => Fitted(row.Viewport, camera => {
                double angle = fit.HalfAngle.IfNone(() => camera.CameraAngle);
                return fit.Bounds switch {
                    BoundingBox box => camera.Extents(angle, box),
                    Sphere sphere => camera.Extents(angle, sphere),
                };
            }),
            Window { Area: var area } when !Viewports.ContainsPixels(area) => IO.fail<ViewportInfo>(Fault.Of(RhinoReason.OutOfRange, area)),
            Window { Area: var area } => Fitted(row.Viewport, camera => camera.ZoomToScreenRect(area)),
            Standard { Direction: var direction } =>
                from copy in use(() => new RhinoViewport(row.Viewport))
                from set in Calls.Accepted(() => direction switch {
                    DefinedViewportProjection projection => copy.SetProjection(projection, viewName: null, updateConstructionPlane: false),
                    IsometricCamera orientation => copy.SetProjection(orientation, viewName: null, updateConstructionPlane: false),
                })
                from camera in use(() => new ViewportInfo(copy))
                select camera,
            Photograph { Pairs: var pairs } => Matched(row.View, pairs),
        };

    private IO<ViewportInfo> Fitted(RhinoViewport viewport, Func<ViewportInfo, bool> fit)
        => use(() => new ViewportInfo(viewport)).Bind(camera => IO.lift(Fault.Unless(fit(camera), RhinoReason.Declined, this).Map(_ => camera)));

    private static unsafe IO<ViewportInfo> Matched(RhinoView view, Seq<(Point3d World, System.Drawing.Point Screen)> pairs)
        => use(static () => new ViewportInfo()).Bind(matched => IO.lift(() => Native.Value<Unit>(view.RuntimeSerialNumber, _ => {
            fixed (Point3d* world = pairs.Map(static pair => pair.World).AsSpan())
            fixed (System.Drawing.Point* screen = pairs.Map(static pair => pair.Screen).AsSpan())
                return HostNative.rhino_perspective_match(view.RuntimeSerialNumber, world, screen, (nuint)pairs.Count, (void*)Interop.NativeNonConstPointer(matched));
        }, matched).Map(_ => matched)));
}
