using Arches.Masonry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rhino.DocObjects;

namespace Arches.Placement;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchGround(Point3d Point, ViewFrame View, Option<(Point3d At, Plane Frame)> Face) {
    public Option<(RhinoObject Object, double Depth)> Wall { get; init; }

    public static Fin<ArchGround> Of(PointPick pick)
        => from view in pick.View.ToFin(Fault.Of(RhinoReason.Missing, nameof(PointPick.View)))
           from model in Fault.Unless(view.Space == Space.Model, ArchReason.ModelViewport, view.Viewport)
           select Resolved(pick.Resolved, view, pick.Face) with {
               Wall = pick.Face.Bind(WallFit.At),
           };

    public static ArchGround Resolved(Point3d point, ViewFrame view, Option<FaceHit> face)
        => new(point, view, face.Filter(Surface).Map(static hit => (hit.At, hit.Plane.IfNone(hit.Frame))));

    private const ObjectType Surfaces = ObjectType.Surface | ObjectType.Brep | ObjectType.Extrusion | ObjectType.Mesh | ObjectType.SubD;

    internal static bool Surface(FaceHit hit) => (hit.Object.ObjectType & Surfaces) is not ObjectType.None;

    // --- [PLANES]

    private Vector3d Right => Vector3d.CrossProduct(View.Direction, Vector3d.ZAxis);

    public bool FromAbove => double.Abs(View.Direction.Z) > Right.Length;
    public Plane Construction => View.ConstructionPlane;

    public Point3d At(ArchPlane plane) => plane == ArchPlane.Facing ? Face.Map(static hit => hit.At).IfNone(Point) : Point;

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Facing
        => Face.Map(static hit => hit.Frame).Match(Some: On, None: () => FromAbove ? On(Construction) : Upright);

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Upright {
        get {
            Vector3d along = Unit(Right, Unit(new Vector3d(Construction.XAxis.X, Construction.XAxis.Y, 0d), Vector3d.XAxis));
            return (along, Vector3d.CrossProduct(along, Vector3d.ZAxis), Some(View.Direction));
        }
    }

    public (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) On(Plane plane) {
        Vector3d normal = View.Direction * plane.Normal > 0d ? -plane.Normal : plane.Normal;
        Vector3d level = Vector3d.CrossProduct(Vector3d.ZAxis, normal);
        return (Unit(level, Unit(Right - normal * (Right * normal), plane.XAxis)), normal, Some(View.Direction));
    }

    private static Vector3d Unit(Vector3d along, Vector3d fallback) => along.IsTiny() ? fallback : along / along.Length;
}

[SmartEnum]
internal sealed partial class ArchPlane {
    public static readonly ArchPlane Facing = new(static ground => ground.Facing);
    public static readonly ArchPlane Plumb = new(static ground => ground.Upright);
    public static readonly ArchPlane CPlane = new(static ground => (ground.Construction.XAxis, ground.Construction.ZAxis, None));

    [UseDelegateFromConstructor]
    public partial (Vector3d Along, Vector3d Normal, Option<Vector3d> Eye) Laid(ArchGround ground);
}
