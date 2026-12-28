using System.ComponentModel;
using System.Drawing;
using CommunityToolkit.HighPerformance;
using Microsoft.VisualStudio.Threading;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Depths of a model as it stands, which its pictures share. One that another picture is drawing is waited for, and a model that has changed starts with none")]
internal sealed class ModelSights(RhinoDoc document) {
    private sealed record Look(Seq<SceneSight> Sights, AsyncLazy<HashMap<SceneSight, (Camera Camera, Picture Depth)>> Drawn) {
        internal bool Shows(SceneSight sight) => Sights.Exists(held => held == sight);
    }

    private const int Earlier = 2;

    private readonly Atom<Seq<(Look Look, bool Own)>> _looks = Atom(Seq<(Look Look, bool Own)>());

    [Description("Those of the model now. Its document holds them until it changes or closes")]
    internal static IO<ModelSights> Of(RhinoDoc doc)
        => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<Atom<ModelSights>>(typeof(ModelSights))))
            .Bind(held => held.Match(Some: IO.pure, None: () => Followed(doc))).Map(static cell => cell.Value).OnMainThread;

    [Description("Lasts as long as the document, whichever picture asked first")]
    private static IO<Atom<ModelSights>> Followed(RhinoDoc doc)
        => from cell in atomIO(new ModelSights(doc))
           from followed in doc.Follow(
               from dropped in Scopes.Released(IO.lift(() => ignore(doc.RuntimeData.Remove(typeof(ModelSights)))).OnMainThread)
               from changed in DocumentEvents.ModelChanged(doc).Within(_ => cell.SwapIO(_ => new ModelSights(doc)).Map(unit))
               from kept in IO.lift(() => { doc.RuntimeData[typeof(ModelSights)] = cell; })
               select unit).Scoped()
           select cell;

    [Description("Depths in meters from each place, with the camera that drew them. None for a model without surfaces")]
    internal IO<HashMap<SceneSight, (Camera Camera, Picture Depth)>> Seen(Seq<SceneSight> asked)
        => from caller in IO.env
           from looks in IO.lift(() => Shared(asked, caller)).OnMainThread
           from seen in looks.MapM(row => row.Own ? IO.liftAsync(scope => row.Look.Drawn.GetValueAsync(scope.Token)) : Awaited(row.Look, asked, caller.Token))
           select toHashMap(seen.Bind(static rows => toSeq(rows.AsIterable())).Filter(row => asked.Exists(sight => sight == row.Key)));

    [Description("A look of another picture. It is drawn here where that picture was given up, or where Rhino's thread waits for this one and the other needs it too")]
    private IO<HashMap<SceneSight, (Camera Camera, Picture Depth)>> Awaited(Look look, Seq<SceneSight> asked, CancellationToken cancellation)
        => Session.Waited(look.Drawn)
            | @catch(error => !RhinoResults.NotCancelled(error) && !cancellation.IsCancellationRequested, _ => Seen(asked.Filter(look.Shows).Strict()))
            | @catch(static error => error.Only(RhinoReason.Unavailable), _ => SightedScene.Read(document, look.Sights));

    private Seq<(Look Look, bool Own)> Shared(Seq<SceneSight> asked, EnvIO caller)
        => _looks.Swap(rows => {
            Seq<Look> prior = rows.Map(static row => row.Look);
            Seq<Look> held = prior.Filter(look => asked.Exists(look.Shows)).Strict();
            Seq<SceneSight> missing = asked.Filter(sight => !held.Exists(look => look.Shows(sight))).Strict();
            Seq<Look> earlier = prior.Filter(look => !asked.Exists(look.Shows)).Take(Earlier);
            Seq<(Look Look, bool Own)> kept = (held + earlier).Map(static look => (Look: look, Own: false)).Strict();
            return missing.IsEmpty ? kept : (Look: Made(missing, caller), Own: true).Cons(kept);
        }).Filter(row => asked.Exists(row.Look.Shows)).Strict();

    private Look Made(Seq<SceneSight> sights, EnvIO caller) {
        Look? made = null;
        made = new(sights, new AsyncLazy<HashMap<SceneSight, (Camera Camera, Picture Depth)>>(() => SightedScene.Read(document, sights).Ensuring(outcome => when(outcome.IsFail,
            _looks.SwapIO(rows => rows.Filter(row => !ReferenceEquals(row.Look, made)).Strict()).Map(unit)).As()).RunAsync(caller).AsTask(), joinableTaskFactory: null));
        return made;
    }
}

[Description("What stands in a model, drawn as depths from beside its camera, as along the fall of rain or from a lamp")]
file sealed record SightedScene(Seq<(GeometryBase Shape, bool Glass)> Shapes, BoundingBox Extent, LengthUnit Unit) {
    private const int Side = 1 << 11;

    [Description("Depths in meters from each place, with the camera that drew them. None for a model without surfaces")]
    internal static IO<HashMap<SceneSight, (Camera Camera, Picture Depth)>> Read(RhinoDoc doc, Seq<SceneSight> sights)
        => (from scene in (from placed in Instances.Placed(SceneMember.Placed(doc).Filter(static item => item.Attributes.Space is ActiveSpace.ModelSpace).Strict(),
                    static piece => piece.Shows() && (piece.Object is InstanceObject || (piece.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None) ? BlockEntry.Open : BlockEntry.None)
                           from shapes in placed.MapM(static piece => Scopes.Acquired(Calls.Copied(piece.Object.Geometry, shape => _ = piece.Placement.IsIdentity || shape.Transform(piece.Placement)))
                               .Map(shape => (Shape: shape, Glass: IsGlass(piece))))
                           select new SightedScene(shapes, shapes.Fold(BoundingBox.Empty, static (held, row) => BoundingBox.Union(held, row.Shape.GetBoundingBox(accurate: false))), doc.ModelUnits)).OnMainThread
            from seen in (scene.Extent.IsValid ? sights : []).MapM(sight => scene.Drawn(sight).Map(seen => (sight, seen)))
            select toHashMap(seen)).Bracket();

    [Description("Whether light goes through all of a piece. Leaves cut out of a card by a picture stay in its way")]
    private static bool IsGlass(PlacedObject piece)
        => Optional(new ReachedSurface(piece, []).Wearer.GetRenderMaterial(ComponentIndex.Unset)).Exists(static material => {
            using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
            return simulated.Transparency > 0.5d || simulated is { IsPhysicallyBased: true, PhysicallyBased.Opacity: < 0.5d };
        });

    // --- [SIGHTS]

    private IO<(Camera Camera, Picture Depth)> Drawn(SceneSight sight) {
        Seq<GeometryBase> shapes = Shapes.Filter(row => !(sight.Clear && row.Glass)).Map(static row => row.Shape).Strict();
        return sight.From switch {
            { W: 0f, X: var x, Y: var y, Z: var z } => Seen(shapes, Along(new Vector3d(x, y, z))),
            { X: var x, Y: var y, Z: var z } => From(LengthUnit.Scale(in LengthUnit.Meters, Unit) * new Point3d(x, y, z)),
        };

        IO<(Camera Camera, Picture Depth)> From(Point3d eye) => Outside(eye).Match(Some: view => Seen(shapes, view), None: () => Around(shapes, eye));
    }

    [Description("A parallel camera over all of the model, which looks against a direction")]
    private CameraView Along(Vector3d back) {
        Plane frame = new(Extent.Center, back);
        BoundingBox box = new(Corners(frame).AsEnumerable());
        double rim = 0.01d * Extent.Diagonal.Length;
        FrustumWindow window = new(box.Min.X - rim, box.Max.X + rim, box.Min.Y - rim, box.Max.Y + rim, rim, box.Max.Z - box.Min.Z + 3d * rim);
        return Placed(frame with { Origin = frame.PointAt(0d, 0d, box.Max.Z + 2d * rim) }, new CameraLens.Parallel(window.ShorterHalf), window, Side);
    }

    [Description("One camera that takes in all of the model from outside of it, none from among its objects")]
    private Option<CameraView> Outside(Point3d eye) {
        const double Widest = 2d;
        Plane frame = new(eye, eye - Extent.Center);
        Seq<Point3d> corners = Corners(frame);
        BoundingBox slopes = new(corners.Map(static corner => new Point3d(corner.X / -corner.Z, corner.Y / -corner.Z, corner.Z)).AsEnumerable());
        return frame.IsValid && slopes is { Max: { X: < Widest, Y: < Widest, Z: < 0d }, Min: { X: > -Widest, Y: > -Widest } }
            ? Some(Opened(frame, double.Max(1e-4d * Farthest(eye), -0.99d * slopes.Max.Z), Farthest(eye), (slopes.Min.X - 0.01d, slopes.Max.X + 0.01d), (slopes.Min.Y - 0.01d, slopes.Max.Y + 0.01d), Side))
            : None;
    }

    [Description("Every side of a place at once, longitude across and latitude down, laid together from six cameras. Those overlap by a few pixels, so no light passes between two")]
    private IO<(Camera Camera, Picture Depth)> Around(Seq<GeometryBase> shapes, Point3d eye) {
        const int Half = Side / 2;
        const double Open = 1d + 4d / Half;
        float meters = (float)LengthUnit.Scale(Unit, in LengthUnit.Meters);
        return from faces in Seq(Plane.WorldXY, Plane.WorldYZ, Plane.WorldZX).Bind(static side => Seq(side, new Plane(side.Origin, side.XAxis, -side.YAxis)))
                   .MapM(side => Depths(shapes, Opened(side with { Origin = eye }, 1e-4d * Farthest(eye), Farthest(eye), (-Open, Open), (-Open, Open), Half)).Map(depths => (Side: side, Depths: depths)))
               let rows = faces.ToArray()
               from extent in IO.lift(PixelExtent.Validated(Side, Half))
               from picture in IO.lift(() => Metered(extent, meters, (x, y) => {
                   (double longitude, double latitude) = (double.Tau * ((x + 0.5d) / Side - 0.5d), double.Pi * (0.5d - (y + 0.5d) / Half));
                   Vector3d way = new(double.Sin(longitude) * double.Cos(latitude), double.Sin(latitude), -double.Cos(longitude) * double.Cos(latitude));
                   (Plane side, ReadOnlyMemory2D<double> depths) = rows.MaxBy(face => -(way * face.Side.ZAxis));
                   double ahead = -(way * side.ZAxis);
                   return depths.Span[Texel(-(way * side.YAxis) / ahead), Texel(way * side.XAxis / ahead)] / ahead;
               }))
               select (new Camera(System.Numerics.Matrix4x4.CreateTranslation((float)eye.X * meters, (float)eye.Y * meters, (float)eye.Z * meters), new LensProjection.Equirectangular(extent), None), picture);

        static int Texel(double slope) => int.Clamp((int)(Half * (0.5d + 0.5d * slope / Open)), 0, Half - 1);
    }

    // --- [CAMERAS]

    private double Farthest(Point3d eye) => 1.01d * toSeq(Extent.GetCorners()).Map(corner => eye.DistanceTo(corner)).Max(0d);

    [Description("Corners of the model in the axes of a camera, which looks against the third")]
    private Seq<Point3d> Corners(Plane frame) => toSeq(Extent.GetCorners()).Map(corner => Transform.PlaneToPlane(frame, Plane.WorldXY) * corner).Strict();

    private CameraView Opened(Plane frame, double near, double far, (double Least, double Most) across, (double Least, double Most) up, int side) {
        FrustumWindow window = new(near * across.Least, near * across.Most, near * up.Least, near * up.Most, near, far);
        return Placed(frame, new CameraLens.Perspective(double.Atan2(window.ShorterHalf, near)), window, side);
    }

    private CameraView Placed(Plane frame, CameraLens lens, FrustumWindow window, int side) {
        double pixel = double.Max(window.Width, window.Height) / side;
        return new(frame, frame.PointAt(0d, 0d, -0.5d * window.Far), lens, window, new Size(Pixels(window.Width), Pixels(window.Height)), Unit);

        int Pixels(double length) => int.Clamp((int)double.Round(length / pixel, MidpointRounding.ToEven), 1, side);
    }

    // --- [DEPTHS]

    private IO<(Camera Camera, Picture Depth)> Seen(Seq<GeometryBase> shapes, CameraView view)
        => from depths in Depths(shapes, view)
           from camera in IO.lift(() => view.Imaging)
           from extent in IO.lift(PixelExtent.Validated(view.Pixels.Width, view.Pixels.Height))
           from picture in IO.lift(() => Metered(extent, (float)LengthUnit.Scale(Unit, in LengthUnit.Meters), (x, y) => depths.Span[y, x]))
           select (camera, picture);

    private static IO<ReadOnlyMemory2D<double>> Depths(Seq<GeometryBase> shapes, CameraView view)
        => (Scopes.Acquired(IO.lift(() => view.Projection()).OnMainThread)
            .Bind(projection => DepthReading.Read(
                new DepthSource.Computed(projection, shapes.Map(static shape => (Id: 1u, Geometry: shape, Mesh: Option<MeshingParameters>.None)).Strict(), view.Pixels) { IncludeIds = false },
                static reading => IO.pure(reading.Depths)))).Bracket();

    private static Picture Metered(PixelExtent extent, float meters, Func<int, int, double> depth) {
        float[] depths = GC.AllocateUninitializedArray<float>(extent.Width * extent.Height);
        _ = Parallel.For(0, extent.Height, y => {
            for (int x = 0; x < extent.Width; x++)
                depths[y * extent.Width + x] = (float)depth(x, y) * meters;
        });
        return Picture.Of(new PixelFrame(System.Drawing.Point.Empty, extent, extent, new PixelContent.Values(), pixels => {
            for (int index = 0; index < depths.Length; index++)
                pixels.Slice(4 * index, 4).Fill(depths[index]);
        }));
    }
}
