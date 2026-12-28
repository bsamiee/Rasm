using System.Numerics;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SimulationDomain(Vector3 Size) {
    public Vector3 Origin { get; init; }

    public (DomainSide X, DomainSide Y, DomainSide Z) Lower { get; init; }

    public (DomainSide X, DomainSide Y, DomainSide Z) Upper { get; init; }

    public static SimulationDomain Outdoors(Vector3 origin, Vector3 size)
        => new(size) { Origin = origin, Lower = (DomainSide.Open, DomainSide.Open, DomainSide.Closed), Upper = (DomainSide.Open, DomainSide.Open, DomainSide.Open) };

    public SimulationShape Whole => new(Origin + Size / 2f, Size / 2f);

    public SimulationShape Upright => new(Origin + Size / 2f, new Vector3(Size.X, Size.Z, Size.Y) / 2f) { Turn = Quaternion.CreateFromAxisAngle(Vector3.UnitX, float.Pi / 2f) };

    internal simulation_domain Record {
        get {
            simulation_domain record = new() { origin = Origin, size = Size };
            (record.lower[0], record.lower[1], record.lower[2]) = (Lower.X, Lower.Y, Lower.Z);
            (record.upper[0], record.upper[1], record.upper[2]) = (Upper.X, Upper.Y, Upper.Z);
            return record;
        }
    }
}

public sealed record SimulationShape(Vector3 Center, Vector3 Extent) {
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    public UnitsNet.Length Rounding { get; init; }

    public Option<Field> Field { get; init; }

    public bool Distance { get; init; }

    public static SimulationShape Ball(Vector3 center, UnitsNet.Length radius) => new(center, new Vector3((float)radius.Meters)) { Rounding = radius };

    internal Option<Field> Cut => Field.Map(static held => held.Lane is FieldLane.Each || held.Response.IsSome ? held.Shown.X : held);

    internal simulation_shape Record(BoundFields fields)
        => new() {
            center = Center, extent = Extent, turn = Turn, radius = (float)Rounding.Meters, field = Cut.Map(fields.Number).IfNone(0u), lane = Cut.Map(static field => field.Lane).IfNone(FieldLane.X),
            measure = Distance ? simulation_shape_measure.distance : simulation_shape_measure.coverage,
        };
}

public sealed record SimulationBody(SimulationShape Shape) {
    public Followed<Vector3> Velocity { get; init; }

    public Vector3 Spin { get; init; }

    public Followed<float> Openness { get; init; }

    public Option<(UnitsNet.Temperature Skin, Frequency Rate)> Heat { get; init; }

    private StatedNumber Travel => Velocity.Stated(Field.Offset(static (ref simulation_body row) => ref row.velocity), 3u, static way => new(way, 0f));

    private StatedNumber Gaps => Openness.Stated(Field.Offset(static (ref simulation_body row) => ref row.openness), 1u, static share => new(share));

    internal Seq<FieldPart.Following> Follows => Travel.Follows + Gaps.Follows;

    internal simulation_body Record(BoundFields fields)
        => new() {
            shape = Shape.Record(fields), velocity = Travel.Value.AsVector3(), spin = Spin, openness = Gaps.Value.X,
            temperature = Heat.Map(static heat => (float)heat.Skin.Kelvins).IfNone(0f), warming = Heat.Map(static heat => (float)heat.Rate.PerSecond).IfNone(0f),
        };
}
