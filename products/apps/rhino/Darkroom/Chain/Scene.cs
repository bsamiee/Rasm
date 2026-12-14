using System.Numerics;
using System.Runtime.InteropServices;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.DocObjects;

namespace Darkroom.Chain;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SceneLights(Option<Vector3> Sun, HashMap<Guid, Vector3> Points, HashMap<Guid, Vector3> Directions);

internal sealed record ChainScene {

    // --- [STATE]

    public static ChainScene Default { get; } = new();

    public static ColorEncoding Working { get; } = new(Gamut.StandardRgb, new Transfer.Linear());

    public static DisplayDevice Display { get; } = DisplayDevice.Srgb;

    public Option<Camera> Camera { get; init; }
    public Option<SceneLights> Lights { get; init; }
    public Option<float> Meters { get; init; }
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<UnitsNet.Length> FocalLength { get; init; }

    // --- [CONTEXT]

    public PassContext Context(PixelExtent extent, Seq<GuideRole> guides, Option<OutputDepth> depth, GaussLegendreRule integration)
        => new(extent, Working.Gamut, Display, depth, Working.Transfer, 0d, Camera,
            toHashMap(guides.Map(role => (role, role.Measured(new PixelPass.Guide(role), extent, Meters)))), Time, Lights, integration);

    // --- [HOSTS]

    public static IO<ChainScene> Sourced(RhinoDoc doc, PixelExtent extent, Option<NodaTime.Duration> time, Seq<Guid> targets)
        => (from source in use(() => new Rhino.Render.RenderSourceView(doc))
            from view in use(Products.Of(source.GetViewInfo))
            from meters in IO.lift(() => Quantities.From(1d, doc.ModelUnits).Meters.ToDouble())
            from viewport in use(() => new ViewportInfo(view.Viewport) { FrustumAspect = (double)extent.Width / extent.Height })
            from sun in use(() => doc.Lights.Sun)
            let lamps = targets.Choose(id => doc.Lights.Find(id, ignoreDeleted: true) is >= 0 and var index ? Some(doc.Lights[index]) : None)
                .Filter(static light => light.LightGeometry.IsEnabled).Strict()
            let marks = targets.Choose(id => Marked(doc.Objects.FindId(id)).Map(location => (id, location)))
            from scene in IO.lift((Viewed(view, viewport, meters, extent), Lit(lamps, marks, sun.Enabled ? Some(-sun.Vector) : None, meters)).Apply((camera, lights) => new ChainScene {
                Camera = Some(camera), Lights = Some(lights), Meters = Some((float)meters), Time = time,
                FocalLength = viewport.IsParallelProjection ? None : Some(UnitsNet.Length.FromMillimeters(viewport.Camera35mmLensLength)),
            }).As())
            select scene).Bracket();

    private static Fin<Camera> Viewed(ViewInfo view, ViewportInfo viewport, double meters, PixelExtent extent)
        => (Pose(viewport.GetXform(CoordinateSystem.Camera, CoordinateSystem.World), meters), Window(viewport, meters))
            .Apply((pose, window) => new Camera(
                pose,
                viewport.IsParallelProjection ? new Projection.Orthographic(extent, window) : new Projection.Rectilinear(extent, window),
                view.FocalBlurMode is ViewInfoFocalBlurModes.Manual && !viewport.IsParallelProjection
                    ? LensFocus.Validated(UnitsNet.Length.FromMillimeters(viewport.Camera35mmLensLength), UnitsNet.Length.FromMeters(view.FocalBlurDistance * meters), view.FocalBlurAperture).ToOption()
                    : None))
            .As();

    private static Fin<ViewWindow> Window(ViewportInfo viewport, double meters)
        => Fault.Unless(viewport.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out _), DarkroomReason.Frustum, viewport.Id)
            .Bind(_ => (float)(viewport.IsParallelProjection ? meters : 1d / near) switch {
                var scale => ViewWindow.Validated(new Vector2((float)(left + right) / 2f, (float)(bottom + top) / 2f) * scale, new Vector2((float)(right - left), (float)(top - bottom)) * scale),
            });

    private static Fin<Matrix4x4> Pose(Transform xform, double meters)
        => (xform with { M03 = xform.M03 * meters, M13 = xform.M13 * meters, M23 = xform.M23 * meters }).ToFloatArray(rowDominant: false) switch {
            var entries => Fault.Unless(xform.IsValid && entries.All(float.IsFinite), DarkroomReason.Precision, xform).Map(_ => MemoryMarshal.Cast<float, Matrix4x4>(entries.AsSpan())[0]),
        };

    private static Fin<SceneLights> Lit(Seq<LightObject> lamps, Seq<(Guid Id, Point3d Location)> marks, Option<Vector3d> sun, double meters)
        => (
                sun.Traverse(Numeric).As(),
                (lamps.Filter(static light => !light.LightGeometry.IsDirectionalLight).Map(static light => (light.Id, light.LightGeometry.Location)) + marks)
                .Traverse(row => Numeric((Vector3d)(row.Location * meters)).Map(position => (row.Id, position))).As(),
                lamps.Filter(static light => light.LightGeometry.IsDirectionalLight)
                    .Traverse(static light => Numeric(-light.LightGeometry.Direction).Map(direction => (light.Id, direction))).As())
            .Apply(static (sun, points, directions) => new SceneLights(sun, toHashMap(points), toHashMap(directions)))
            .As();

    private static Option<Point3d> Marked(RhinoObject? found)
        => found switch {
            PointObject { Visible: true } point => point.PointGeometry.Location,
            InstanceObject { Visible: true } block => block.InsertionPoint,
            _ => None,
        };

    private static Fin<Vector3> Numeric(Vector3d vector)
        => Fault.Unless(vector.IsValid && vector.MaximumCoordinate <= float.MaxValue, DarkroomReason.Precision, vector)
            .Map(_ => new Vector3((float)vector.X, (float)vector.Y, (float)vector.Z));
}
