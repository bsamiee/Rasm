using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DomainSide {
    [Description("Nothing passes")] Closed = (int)simulation_side.closed,
    [Description("Matter leaves, and what lies beyond comes in")] Open = (int)simulation_side.open,
    [Description("What leaves comes back at the other end")] Periodic = (int)simulation_side.periodic,
}

public readonly record struct DomainSides(DomainSide X, DomainSide Y, DomainSide Z) {
    public static DomainSides Closed { get; } = new(DomainSide.Closed, DomainSide.Closed, DomainSide.Closed);
    public static DomainSides Open { get; } = new(DomainSide.Open, DomainSide.Open, DomainSide.Open);
    public static DomainSides Periodic { get; } = new(DomainSide.Periodic, DomainSide.Periodic, DomainSide.Periodic);

    internal (simulation_side X, simulation_side Y, simulation_side Z) Records => ((simulation_side)X, (simulation_side)Y, (simulation_side)Z);
}

public sealed record SimulationDomain([property: Description("Extent of the box in meters. An axis shorter than one cell is flat")] Vector3 Size) {
    [Description("First corner of the box in the scene, in meters")]
    public Vector3 Origin { get; init; }

    [Description("What holds matter in at the start of each axis")]
    public DomainSides Lower { get; init; }

    [Description("What holds matter in at the end of each axis")]
    public DomainSides Upper { get; init; }

    internal simulation_domain Record {
        get {
            simulation_domain record = new() { origin = Origin, size = Size };
            (record.lower[0], record.lower[1], record.lower[2]) = Lower.Records;
            (record.upper[0], record.upper[1], record.upper[2]) = Upper.Records;
            return record;
        }
    }
}

public enum ShapeMeasure {
    [Description("Share of each place that is there, from 0 to 1")] Coverage = (int)simulation_shape_measure.coverage,
    [Description("Signed meters to a surface, negative inside")] Distance = (int)simulation_shape_measure.distance,
}

public closed record SimulationShape {
    [Description("Box with rounded edges. Rounding of half the extent on every axis gives a ball")]
    public sealed record Solid(UnitsNet.Length Rounding = default) : SimulationShape;

    [Description("What a field cuts out of the box: a drawn mask, a moving picture, a sculpted volume or an earlier result")]
    public sealed record Filled(SimulationField Field, ShapeMeasure Measure = ShapeMeasure.Coverage) : SimulationShape {
        [Description("Alpha takes the painted part of a picture")]
        public FieldChannel Channel { get; init; }
    }

    [Description("Middle of the shape in the scene, in meters")]
    public Vector3 Center { get; init; }

    [Description("Half the size of its box in meters")]
    public required Vector3 Extent { get; init; }

    [Description("Rotation about its middle")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    public static Solid Ball(Vector3 center, UnitsNet.Length radius) => new(radius) { Center = center, Extent = new Vector3((float)radius.Meters) };

    internal Option<SimulationField> Field => this is Filled { Field: var field } ? Some(field) : None;

    internal simulation_shape Record(BoundFields fields) {
        simulation_shape placed = new() { center = Center, extent = Extent, turn = Turn };
        return this switch {
            Solid { Rounding: var rounding } => placed with { radius = (float)rounding.Meters },
            Filled filled => placed with { field = fields.Number(filled.Field), lane = (field_lane)filled.Channel, measure = (simulation_shape_measure)filled.Measure },
        };
    }
}

[Description("Skin that warms or cools what touches it")]
public sealed record BodyHeat(Temperature Skin, [property: Description("How quickly matter beside it takes that temperature")] Frequency Rate);

[Description("Something that stands in a flow of air, water or grains and moves it")]
public sealed record SimulationBody(SimulationShape Shape) {
    [Description("Travel in meters a second")]
    public Followed<Vector3> Velocity { get; init; } = Vector3.Zero;

    [Description("Turning rate about its middle in radians a second, along the axis of the turn")]
    public Vector3 Spin { get; init; }

    [Description("Share of its speed a flow keeps on the way through the thinnest side, as through a screen or a tree. 0 for a wall")]
    public Followed<float> Openness { get; init; } = 0f;

    [Description("Omit for a body that gives and takes no heat")]
    public Option<BodyHeat> Heat { get; init; }

    private StatedNumber Travel => Velocity.Stated(FollowedNumbers.Place<simulation_body>(nameof(simulation_body.velocity)), 3u, static way => new Vector4(way, 0f));

    private StatedNumber Gaps => Openness.Stated(FollowedNumbers.Place<simulation_body>(nameof(simulation_body.openness)), 1u, static share => new Vector4(share));

    internal Seq<FollowedNumber> Follows => Travel.Follows + Gaps.Follows;

    internal simulation_body Record(BoundFields fields)
        => new() {
            shape = Shape.Record(fields), velocity = Travel.Value.AsVector3(), spin = Spin, openness = Gaps.Value.X,
            temperature = Heat.Map(static heat => (float)heat.Skin.Kelvins).IfNone(0f), warming = Heat.Map(static heat => (float)heat.Rate.PerSecond).IfNone(0f),
        };
}
