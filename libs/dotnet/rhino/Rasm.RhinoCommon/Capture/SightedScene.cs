using System.ComponentModel;
using System.Drawing;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What stands in a model, drawn as depths from beside its camera, as along the fall of rain")]
internal sealed record SightedScene(Seq<GeometryBase> Shapes, BoundingBox Extent, LengthUnit Unit) {
    private const int Side = 1 << 11;

    [Description("Depths in meters from each place, with the cameras that drew them. A place among the objects takes six, as no camera takes in every side")]
    internal static IO<HashMap<SceneSight, Seq<(Camera Camera, Picture Depth)>>> Read(RhinoDoc doc, Seq<SceneSight> sights)
        => (from scene in Of(doc)
            from seen in sights.MapM(sight => scene.Cameras(sight).MapM(scene.Drawn).Map(views => (sight, views)))
            select toHashMap(seen)).Bracket();

    private static IO<SightedScene> Of(RhinoDoc doc)
        => (from placed in Instances.Placed(SceneMember.Placed(doc).Filter(static item => item.Attributes.Space is ActiveSpace.ModelSpace).Strict(),
                static piece => piece.Shows() && (piece.Object is InstanceObject || (piece.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None) ? BlockEntry.Open : BlockEntry.Skip)
            from shapes in placed.MapM(static piece => Scopes.Acquired(Calls.Copied(piece.Object.Geometry, shape => _ = piece.Placement.IsIdentity || shape.Transform(piece.Placement))))
            select new SightedScene(shapes, shapes.Fold(BoundingBox.Empty, static (held, shape) => BoundingBox.Union(held, shape.GetBoundingBox(accurate: false))), doc.ModelUnits)).OnMainThread;

    // --- [CAMERAS]

    private Seq<CameraView> Cameras(SceneSight sight)
        => (Extent.IsValid, sight.From) switch {
            (false, _) => [],
            (true, { W: 0f, X: var x, Y: var y, Z: var z }) => [Along(new Vector3d(x, y, z))],
            (true, { X: var x, Y: var y, Z: var z }) => Around(LengthUnit.Scale(LengthUnit.Meters, Unit) * new Point3d(x, y, z)),
        };

    [Description("A parallel camera over all of the model, which looks against a direction")]
    private CameraView Along(Vector3d back) {
        Plane frame = new(Extent.Center, back);
        BoundingBox box = new(Corners(frame).AsEnumerable());
        double rim = 0.01d * Extent.Diagonal.Length;
        FrustumWindow window = new(box.Min.X - rim, box.Max.X + rim, box.Min.Y - rim, box.Max.Y + rim, rim, box.Max.Z - box.Min.Z + 3d * rim);
        return Placed(frame with { Origin = frame.PointAt(0d, 0d, box.Max.Z + 2d * rim) }, new CameraLens.Parallel(window.ShorterHalf), window, Side);
    }

    [Description("One camera that takes in all of the model from outside of it, or six that look along the axes. Those overlap by a few pixels, so no light passes between two")]
    private Seq<CameraView> Around(Point3d eye) {
        const int Half = Side / 2;
        const double Widest = 2d;
        const double Open = 1d + 4d / Half;
        double far = 1.01d * toSeq(Extent.GetCorners()).Map(corner => eye.DistanceTo(corner)).Max(0d);
        Plane toward = new(eye, eye - Extent.Center);
        Seq<Point3d> corners = Corners(toward);
        double nearest = double.Max(1e-4d * far, -0.99d * corners.Map(static corner => corner.Z).Max(double.NegativeInfinity));
        BoundingBox slopes = new(corners.Map(static corner => new Point3d(corner.X / -corner.Z, corner.Y / -corner.Z, corner.Z)).AsEnumerable());
        return toward.IsValid && slopes is { Max: { X: < Widest, Y: < Widest, Z: < 0d }, Min: { X: > -Widest, Y: > -Widest } }
            ? [Seen(toward, nearest, slopes.Min.X - 0.01d, slopes.Max.X + 0.01d, slopes.Min.Y - 0.01d, slopes.Max.Y + 0.01d, Side)]
            : Seq(Plane.WorldXY, Plane.WorldYZ, Plane.WorldZX).Bind(static side => Seq(side, new Plane(side.Origin, side.XAxis, -side.YAxis)))
                .Map(side => Seen(side with { Origin = eye }, 1e-4d * far, -Open, Open, -Open, Open, Half)).Strict();

        CameraView Seen(Plane frame, double near, double left, double right, double bottom, double top, int side) {
            FrustumWindow window = new(near * left, near * right, near * bottom, near * top, near, far);
            return Placed(frame, new CameraLens.Perspective(double.Atan2(window.ShorterHalf, near)), window, side);
        }
    }

    [Description("Corners of the model in the axes of a camera, which looks against the third")]
    private Seq<Point3d> Corners(Plane frame) => toSeq(Extent.GetCorners()).Map(corner => Transform.PlaneToPlane(frame, Plane.WorldXY) * corner).Strict();

    private CameraView Placed(Plane frame, CameraLens lens, FrustumWindow window, int side) {
        double pixel = double.Max(window.Width, window.Height) / side;
        return new(frame, frame.PointAt(0d, 0d, -0.5d * window.Far), lens, window, new Size(Pixels(window.Width), Pixels(window.Height)), Unit);

        int Pixels(double length) => int.Clamp((int)double.Round(length / pixel), 1, side);
    }

    // --- [DEPTHS]

    private IO<(Camera Camera, Picture Depth)> Drawn(CameraView view)
        => (from projection in Scopes.Acquired(IO.lift(() => view.Projection()).OnMainThread)
            from camera in IO.lift(() => view.Imaging)
            from extent in IO.lift(PixelExtent.Validated(view.Pixels.Width, view.Pixels.Height))
            from depth in DepthReading.Read(
                new DepthSource.Computed(projection, Shapes.Map(static shape => (Id: 1u, Geometry: shape, Mesh: Option<MeshingParameters>.None)).Strict(), view.Pixels) { IncludeIds = false },
                reading => IO.lift(() => Picture.Of(Metered(reading, extent, (float)LengthUnit.Scale(Unit, in LengthUnit.Meters)))))
            select (camera, depth)).Bracket();

    private static PixelFrame Metered(DepthReading reading, PixelExtent extent, float meters)
        => new(System.Drawing.Point.Empty, extent, extent, new PixelContent.Values(), pixels => {
            ReadOnlySpan2D<double> depths = reading.Depths.Span;
            for (int index = 0; index < extent.Width * extent.Height; index++)
                pixels.Slice(4 * index, 4).Fill((float)depths[index / extent.Width, index % extent.Width] * meters);
        });
}
