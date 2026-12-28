using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Views;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union CameraSubject(BoundingBox, Sphere, Seq<GeometryBase>);

[Description("What a camera is brought to show: a subject, one of Rhino's directions, a part of its picture in pixels, or a photograph by six points of the model and their places in it")]
public readonly union CameraFit(CameraFit.Extents, DefinedViewportProjection, IsometricCamera, Rectangle, Seq<(Point3d World, System.Drawing.Point Screen)>) {
    public sealed record Extents(CameraSubject Subject) {
        [Description("Room around the subject, as a factor of its size. A box is fitted by its corners once this is stated, and by the sphere around it without")]
        public Option<double> Border { get; init; }

        [Description("Half the angle of the lens to show it through, in radians. The camera keeps its lens without one")]
        public Option<double> HalfAngle { get; init; }

        internal Fin<Unit> Frame(ViewportInfo camera)
            => Fault.Unless(Border.ForAll(static border => border is >= 0d and < double.PositiveInfinity) && HalfAngle.ForAll(static angle => angle is > 0d and < double.Pi / 2d),
                RhinoReason.OutOfRange, this).Bind(_ => {
                    _ = HalfAngle.Iter(angle => camera.CameraAngle = angle);
                    double border = Border.Filter(static held => held > 0d).IfNone(1d);
                    return Fault.Unless(Subject switch {
                        Seq<GeometryBase> shapes => camera.DollyExtents(shapes, border),
                        BoundingBox box when Border.IsSome => box.IsValid && box.Transform(camera.GetXform(CoordinateSystem.World, CoordinateSystem.Camera)) && camera.DollyExtents(box, border),
                        BoundingBox box => camera.Extents(camera.CameraAngle, box),
                        Sphere ball => camera.Extents(camera.CameraAngle, new Sphere(ball.Center, ball.Radius * border)),
                    }, RhinoReason.Declined, this);
                });
    }

    [Description("Frames a camera that stands in no view. A direction and a photograph need one")]
    public Fin<Unit> Frame(ViewportInfo camera)
        => this switch {
            Extents extents => extents.Frame(camera),
            Rectangle area => Viewports.ContainsPixels(area)
                ? Fault.Unless(camera.ZoomToScreenRect(area), RhinoReason.Declined, area) : Fault.Of(RhinoReason.OutOfRange, area),
            DefinedViewportProjection or IsometricCamera or Seq<(Point3d World, System.Drawing.Point Screen)> or null => Fault.Of(RhinoReason.Unsupported, Value),
        };

    internal static IO<ViewportInfo> Fitted(CameraFit fit, ViewportRef row)
        => fit switch {
            DefinedViewportProjection direction => Turned(row, copy => copy.SetProjection(direction, viewName: null, updateConstructionPlane: false)),
            IsometricCamera direction => Turned(row, copy => copy.SetProjection(direction, viewName: null, updateConstructionPlane: false)),
            Seq<(Point3d World, System.Drawing.Point Screen)> pairs when pairs.Count < 6 || pairs.Exists(static pair => !pair.World.IsValid) =>
                IO.fail<ViewportInfo>(Fault.Of(RhinoReason.Invalid, pairs)),
            Seq<(Point3d World, System.Drawing.Point Screen)> when row.View.ActiveViewportID != row.Viewport.Id =>
                IO.fail<ViewportInfo>(Fault.Of(RhinoReason.Unsupported, row.Viewport.Id)),
            Seq<(Point3d World, System.Drawing.Point Screen)> pairs => Matched(row.View, pairs),
            Extents or Rectangle or null => use(() => new ViewportInfo(row.Viewport)).Bind(camera => IO.lift(() => fit.Frame(camera).Map(_ => camera))),
        };

    private static IO<ViewportInfo> Turned(ViewportRef row, Func<RhinoViewport, bool> turn)
        => from copy in use(() => new RhinoViewport(row.Viewport))
           from turned in Calls.Accepted(() => turn(copy))
           from camera in use(() => new ViewportInfo(copy))
           select camera;

    private static unsafe IO<ViewportInfo> Matched(RhinoView view, Seq<(Point3d World, System.Drawing.Point Screen)> pairs)
        => use(static () => new ViewportInfo()).Bind(matched => IO.lift(() => Native.Value<Unit>(view.RuntimeSerialNumber, _ => {
            fixed (Point3d* world = pairs.Map(static pair => pair.World).AsSpan())
            fixed (System.Drawing.Point* screen = pairs.Map(static pair => pair.Screen).AsSpan())
                return DisplayNative.rhino_perspective_match(view.RuntimeSerialNumber, world, screen, (nuint)pairs.Count, (ON_Viewport*)Interop.NativeNonConstPointer(matched));
        }, matched).Map(_ => matched)));
}
