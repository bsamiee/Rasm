using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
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

    public IO<CameraView> Read(RhinoDoc doc)
        => this switch {
            Port { Target: var target } => Viewports.With(doc, target, row => use(() => new ViewInfo(row.Viewport))
                .Bind(view => IO.lift(Viewed(view.Viewport, row.Viewport.Size, Viewports.Units(doc, Some(row.Viewport)), Some(FocalBlur.Of(view))))).Bracket()),
            Stored { View: var view } => IO.lift(() => Viewed(view, doc.ModelUnits)),
            Projected { Projection: var projection, Pixels: var pixels } => IO.lift(() => Viewed(projection, pixels, doc.ModelUnits, None)),
            Named { View: var name } => NamedViews.Read(doc, name, view => IO.lift(Viewed(view, doc.ModelUnits))),
            Rendered { View: var chosen } => chosen.Map(view => RenderSettingsSource.Within(doc, [view.Chosen], Sourced(doc))).IfNone(() => Sourced(doc)),
        };

    private static IO<CameraView> Sourced(RhinoDoc doc)
        => use(() => new Rhino.Render.RenderSourceView(doc))
            .Bind(source => use(Products.Of(source.GetViewInfo)))
            .Bind(view => IO.lift(Viewed(view, doc.ModelUnits)))
            .Bracket();

    private static Fin<CameraView> Viewed(ViewInfo view, LengthUnit unit) => Viewed(view.Viewport, view.Viewport.ScreenPort.Size, unit, Some(FocalBlur.Of(view)));

    private static Fin<CameraView> Viewed(ViewportInfo camera, Size pixels, LengthUnit unit, Option<FocalBlur> blur)
        => from pose in CameraPose.Of(camera)
           from window in Fault.Unless(camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far), RhinoReason.Invalid, camera.FrustumAspect)
               .Map(_ => new FrustumWindow(left, right, bottom, top, near, far))
           select new CameraView(pose, window, pixels, unit) { Blur = blur };
}

public closed record CameraFit {
    public sealed record Geometry(Seq<GeometryBase> Shown, double Border) : CameraFit;

    public sealed record Box(BoundingBox Shown) : CameraFit;

    public sealed record Standard(DefinedViewportProjection Projection) : CameraFit;

    public sealed record Isometric(IsometricCamera From) : CameraFit;

    public sealed record Photograph(Seq<(Point3d World, System.Drawing.Point Screen)> Pairs) : CameraFit;

    public IO<CameraPose> Pose(RhinoDoc doc, ViewportTarget target)
        => Viewports.With(doc, target, row => this switch {
            Geometry { Shown: var shown, Border: var border } => Fitted(row.Viewport, camera => Fault.Unless(camera.DollyExtents(shown, border), RhinoReason.Declined, shown.Count)),
            Box { Shown: var box } => Fitted(row.Viewport, camera => Fault.Unless(camera.Extents(camera.CameraAngle, box), RhinoReason.Declined, box)),
            Standard { Projection: var projection } => Posed(row.Viewport, copy => Fault.Unless(copy.SetProjection(projection, viewName: null, updateConstructionPlane: false), RhinoReason.Declined, projection)),
            Isometric { From: var from } => Posed(row.Viewport, copy => Fault.Unless(copy.SetProjection(from, viewName: null, updateConstructionPlane: false), RhinoReason.Declined, from)),
            Photograph { Pairs.Count: < 6 and var count } => IO.fail<CameraPose>(Fault.Of(RhinoReason.OutOfRange, count)),
            Photograph { Pairs: var pairs } => Matched(row.View, pairs),
        });

    private static IO<CameraPose> Fitted(RhinoViewport viewport, Func<ViewportInfo, Fin<Unit>> fit)
        => use(() => new ViewportInfo(viewport)).Bind(camera => IO.lift(fit(camera).Bind(_ => CameraPose.Of(camera)))).Bracket();

    private static IO<CameraPose> Posed(RhinoViewport viewport, Func<RhinoViewport, Fin<Unit>> set)
        => use(() => new RhinoViewport(viewport))
            .Bind(copy => IO.lift(set(copy)).Bind(_ => use(() => new ViewportInfo(copy))))
            .Bind(static camera => IO.lift(CameraPose.Of(camera)))
            .Bracket();

    private static unsafe IO<CameraPose> Matched(RhinoView view, Seq<(Point3d World, System.Drawing.Point Screen)> pairs)
        => use(static () => new ViewportInfo())
            .Bind(matched => IO.lift(() => Native.Value<Unit>(view.RuntimeSerialNumber, _ => {
                fixed (Point3d* world = pairs.Map(static pair => pair.World).AsSpan())
                fixed (System.Drawing.Point* screen = pairs.Map(static pair => pair.Screen).AsSpan())
                    return HostNative.rasm_rhino_perspective_match(view.RuntimeSerialNumber, world, screen, (nuint)pairs.Count, (void*)Interop.NativeNonConstPointer(matched));
            }, matched)).OnMainThread
                .Bind(_ => IO.lift(CameraPose.Of(matched))))
            .Bracket();
}
