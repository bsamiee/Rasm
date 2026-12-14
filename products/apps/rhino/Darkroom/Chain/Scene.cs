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

internal sealed record SceneLights(Option<Vector4> Sun, HashMap<Guid, Vector4> Targets);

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
            from scene in IO.lift((Viewed(view, viewport, meters, extent), Lit(doc, targets, sun.Enabled ? Some(-sun.Vector) : None, meters)).Apply((camera, lights) => new ChainScene {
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
            .Bind(_ => {
                float scale = (float)(viewport.IsParallelProjection ? meters : 1d / near);
                return ViewWindow.Validated(new Vector2((float)(left + right) / 2f, (float)(bottom + top) / 2f) * scale, new Vector2((float)(right - left), (float)(top - bottom)) * scale);
            });

    private static Fin<Matrix4x4> Pose(Transform xform, double meters) {
        float[] entries = (xform with { M03 = xform.M03 * meters, M13 = xform.M13 * meters, M23 = xform.M23 * meters }).ToFloatArray(rowDominant: false);
        return Fault.Unless(xform.IsValid && entries.All(float.IsFinite), DarkroomReason.Precision, xform).Map(_ => MemoryMarshal.Cast<float, Matrix4x4>(entries.AsSpan())[0]);
    }

    private static Fin<SceneLights> Lit(RhinoDoc doc, Seq<Guid> targets, Option<Vector3d> sun, double meters)
        => (
                sun.Traverse(static direction => Numeric(direction, 0f)).As(),
                targets.Choose(id => Located(doc.Lights.Find(id, ignoreDeleted: true) is >= 0 and var index ? doc.Lights[index] : doc.Objects.FindId(id), meters)
                    .Map(target => Numeric(target.Direction, target.Weight).Map(light => (id, light)))).Traverse(identity).As())
            .Apply(static (sun, lights) => new SceneLights(sun, toHashMap(lights)))
            .As();

    private static Option<(Vector3d Direction, float Weight)> Located(RhinoObject? target, double meters)
        => target switch {
            LightObject { LightGeometry: { IsEnabled: true, IsDirectionalLight: true, Direction: var direction } } => (-direction, 0f),
            LightObject { LightGeometry: { IsEnabled: true, Location: var location } } => ((Vector3d)(location * meters), 1f),
            PointObject { Visible: true, PointGeometry.Location: var location } => ((Vector3d)(location * meters), 1f),
            InstanceObject { Visible: true, InsertionPoint: var location } => ((Vector3d)(location * meters), 1f),
            _ => None,
        };

    private static Fin<Vector4> Numeric(Vector3d vector, float weight)
        => Fault.Unless(vector.IsValid && vector.MaximumCoordinate <= float.MaxValue, DarkroomReason.Precision, vector)
            .Map(_ => new Vector4((float)vector.X, (float)vector.Y, (float)vector.Z, weight));
}
