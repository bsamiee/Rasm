using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GumballGripDirections { ControlPolygon, Tangents, Extrapolated }

public enum GumballCompassDirection { East, West, North, South, Normal }

public closed record GumballDirections {
    public sealed record Compass(Vector3d East, Vector3d West, Vector3d North, Vector3d South, Vector3d Normal) : GumballDirections;

    public sealed record Edges(Vector3d Normal, Seq<Vector3d> Along) : GumballDirections {
        public Seq<uint> EdgeIds { get; init; }
        public Option<int> ActiveEdge { get; init; }
    }

    public abstract Vector3d Normal { get; init; }

    public static Option<GumballDirections> Of(GripObject grip, GumballGripDirections policy = GumballGripDirections.ControlPolygon, bool wrap = false) {
        bool evaluated = grip.GetGripDirections(out Vector3d u, out Vector3d v, out Vector3d normal);
        Vector3d n = evaluated ? normal : Vector3d.Unset;
        return (policy is not GumballGripDirections.Tangents && grip.Owner?.Geometry is SubD subd ? Optional(subd.Vertices.Find(grip.SubDComponentId)) : None)
            .Filter(static vertex => vertex is not { IsSmooth: true, EdgeCount: 4, FaceCount: 4 })
            .Map<GumballDirections>(vertex => {
                Seq<SubDEdge> edges = toSeq(vertex.Edges).Strict();
                return new Edges(n, edges.Map(edge => Visible((edge.VertexFrom.Id == vertex.Id ? edge.VertexTo : edge.VertexFrom).ControlNetPoint - vertex.ControlNetPoint)).Strict()) {
                    EdgeIds = edges.Map(static edge => edge.Id).Strict(),
                };
            })
            .IfNone(() => new Compass(
                Toward(grip, 1, 0, evaluated ? u : Vector3d.Unset, policy, wrap), Toward(grip, -1, 0, evaluated ? -u : Vector3d.Unset, policy, wrap),
                Toward(grip, 0, 1, evaluated ? v : Vector3d.Unset, policy, wrap), Toward(grip, 0, -1, evaluated ? -v : Vector3d.Unset, policy, wrap), n))
            .Available;
    }

    public Option<Plane> At(Point3d point) {
        Seq<Vector3d> axes = Axes.Filter(Usable).Strict();
        return Usable(Normal)
            ? axes.Map(along => Vector3d.CrossProduct(Normal, along)).Filter(Usable)
                .Map(cross => new Plane(point, Vector3d.CrossProduct(cross, Normal), cross)).Find(static plane => plane.IsValid)
                || Conversions.Present(new Plane(point, Normal))
            : axes.Head.Bind(first => axes.Tail.Map(second => new Plane(point, first, second)).Find(static plane => plane.IsValid)
                || Conversions.Present(new Plane(point, first)));
    }

    internal Option<GumballDirections> Available => Conversions.Present(Axes.Exists(Usable), this);

    internal Seq<Vector3d> EdgeVectors => this is Edges edges ? edges.Along.Map(Visible).Strict() : [];

    internal rhino_gumball_directions Lowered => this switch {
        Compass held => new() {
            east = Visible(held.East), west = Visible(held.West), north = Visible(held.North), south = Visible(held.South), normal = Visible(held.Normal), active_edge = -1,
        },
        Edges held => new() {
            east = Vector3d.Unset, west = Vector3d.Unset, north = Vector3d.Unset, south = Vector3d.Unset, normal = Visible(held.Normal), active_edge = held.ActiveEdge.IfNone(-1),
        },
    };

    private Seq<Vector3d> Axes => this switch {
        Compass held => Seq(held.East, held.West, held.North, held.South, held.Normal),
        Edges held => held.Along.Add(held.Normal),
    };

    private static Vector3d Toward(GripObject grip, int r, int s, Vector3d tangent, GumballGripDirections policy, bool wrap) {
        Point3d at = grip.CurrentLocation;
        Option<Vector3d> Neighbor(int dr, int ds) => Optional(grip.NeighborGrip(dr, ds, 0, wrap)).Map(next => next.CurrentLocation - at).Filter(Usable);
        return policy switch {
            GumballGripDirections.ControlPolygon => Neighbor(r, s).IfNone(Vector3d.Unset),
            GumballGripDirections.Tangents => Visible(tangent),
            GumballGripDirections.Extrapolated => (Neighbor(r, s) || Neighbor(-r, -s).Map(static along => -along)).IfNone(() => Visible(tangent)),
        };
    }

    private static bool Usable(Vector3d direction) => direction.IsValid && !direction.IsZero;

    private static Vector3d Visible(Vector3d direction) => Usable(direction) ? direction : Vector3d.Unset;
}
