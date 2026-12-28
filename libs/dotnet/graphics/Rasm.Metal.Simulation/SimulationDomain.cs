using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DomainSide {
    [Description("Nothing passes")] Closed = (int)simulation_side.closed,
    [Description("Matter leaves, and what lies beyond comes in")] Open = (int)simulation_side.open,
    [Description("What leaves comes back at the other end")] Periodic = (int)simulation_side.periodic,
}

[Description("Box a solver fills, in the scene of the camera and the model beside it, whose third axis points up")]
public sealed record SimulationDomain([property: Description("Extent of the box in meters. An axis shorter than one cell is flat")] Vector3 Size) {
    [Description("First corner of the box in the scene, in meters")]
    public Vector3 Origin { get; init; }

    [Description("What holds matter in at the start of each axis")]
    public (DomainSide X, DomainSide Y, DomainSide Z) Lower { get; init; }

    [Description("What holds matter in at the end of each axis")]
    public (DomainSide X, DomainSide Y, DomainSide Z) Upper { get; init; }

    [Description("Air above the ground, which matter leaves by every side but the floor")]
    public static SimulationDomain Outdoors(Vector3 origin, Vector3 size)
        => new(size) { Origin = origin, Lower = (DomainSide.Open, DomainSide.Open, DomainSide.Closed), Upper = (DomainSide.Open, DomainSide.Open, DomainSide.Open) };

    [Description("The whole box. A picture that cuts it lies on its first two axes")]
    public SimulationShape Whole => new(Origin + Size / 2f, Size / 2f);

    [Description("The whole box, whose picture stands upright in it as a drawing or a photograph is seen from the front, along the second axis")]
    public SimulationShape Upright => new(Origin + Size / 2f, new Vector3(Size.X, Size.Z, Size.Y) / 2f) { Turn = Quaternion.CreateFromAxisAngle(Vector3.UnitX, float.Pi / 2f) };

    internal simulation_domain Record {
        get {
            simulation_domain record = new() { origin = Origin, size = Size };
            (record.lower[0], record.lower[1], record.lower[2]) = ((simulation_side)Lower.X, (simulation_side)Lower.Y, (simulation_side)Lower.Z);
            (record.upper[0], record.upper[1], record.upper[2]) = ((simulation_side)Upper.X, (simulation_side)Upper.Y, (simulation_side)Upper.Z);
            return record;
        }
    }
}

[Description("Box with rounded edges, whole or as far as a field covers it")]
public sealed record SimulationShape([property: Description("Middle of the box in the scene, in meters")] Vector3 Center, [property: Description("Half its size in meters")] Vector3 Extent) {
    [Description("Rotation about its middle")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    [Description("Rounding of its edges. Half the extent on every axis gives a ball")]
    public UnitsNet.Length Rounding { get; init; }

    [Description("What the shape is cut out by: a drawn mask, a moving picture, a sculpted volume or an earlier result")]
    public Option<Field> Field { get; init; }

    [Description("The field gives signed meters to a surface, negative inside, in place of the share of each place that is there")]
    public bool Distance { get; init; }

    public static SimulationShape Ball(Vector3 center, UnitsNet.Length radius) => new(center, new Vector3((float)radius.Meters)) { Rounding = radius };

    [Description("The field as a shape reads one, by a number of its record alone")]
    internal Option<Field> Cut => Field.Map(static held => held.Lane is FieldLane.Each || held.Response.IsSome ? held.Shown.X : held);

    internal simulation_shape Record(BoundFields fields)
        => new() {
            center = Center, extent = Extent, turn = Turn, radius = (float)Rounding.Meters, field = Cut.Map(fields.Number).IfNone(0u), lane = Cut.Map(static field => field.Lane).IfNone(FieldLane.X),
            measure = Distance ? simulation_shape_measure.distance : simulation_shape_measure.coverage,
        };
}

[Description("Something that stands in a flow of air, water or grains and moves it")]
public sealed record SimulationBody(SimulationShape Shape) {
    [Description("Travel in meters a second")]
    public Followed<Vector3> Velocity { get; init; }

    [Description("Turning rate about its middle in radians a second, along the axis of the turn")]
    public Vector3 Spin { get; init; }

    [Description("Share of its speed a flow keeps on the way through the thinnest side, as through a screen or a tree. 0 for a wall")]
    public Followed<float> Openness { get; init; }

    [Description("Temperature of its skin, and how quickly matter beside it takes that. Omit for a body that gives and takes no heat")]
    public Option<(Temperature Skin, Frequency Rate)> Heat { get; init; }

    private StatedNumber Travel => Velocity.Stated<simulation_body>(nameof(simulation_body.velocity), 3u, static way => new(way, 0f));

    private StatedNumber Gaps => Openness.Stated<simulation_body>(nameof(simulation_body.openness), 1u, static share => new(share));

    internal Seq<FieldPart.Following> Follows => Travel.Follows + Gaps.Follows;

    internal simulation_body Record(BoundFields fields)
        => new() {
            shape = Shape.Record(fields), velocity = Travel.Value.AsVector3(), spin = Spin, openness = Gaps.Value.X,
            temperature = Heat.Map(static heat => (float)heat.Skin.Kelvins).IfNone(0f), warming = Heat.Map(static heat => (float)heat.Rate.PerSecond).IfNone(0f),
        };
}
