using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Relief;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Storms alike that follow one another")]
public sealed record ErosionStorm(
    [property: Description("Depth of water one brings to the mean plane, or to open ground where a picture tells what reaches each face")] UnitsNet.Length Rain,
    [property: Description("How many there are")] float Storms) {
    [Description("Share of them that come from behind an upright face and miss it, 0 for storms stated as they meet it and 0.595 for those of a year from every side alike")][Range(0f, 1f)] public float Behind { get; init; }
    [Description("Direction that is up, to the right, down and out of a face drawn flat, (0, 0, 1) on a floor. Omit for the way each texel stands")] public Option<Vector3> Up { get; init; }
    [Description("Way rain crosses a face for each meter it comes closer, to the right and down, on an object that of a wall it meets")] public Vector2 Slant { get; init; }
    [Description("Deviation of the slant over its mean, as drops differ. A shelter ends in an edge this soft")][Range(0f, 1f)] public float Scatter { get; init; }
    [Description("Depth water runs at over what a storm sends past a meter of width. A deep film drowns the relief under it")] public UnitsNet.ReciprocalLength Film { get; init; }
    [Description("Depth of loose matter one lets fall on the mean plane, and the color of that matter when dry")] public Option<(UnitsNet.Length Depth, Unicolour Color)> Fall { get; init; }
    [Description("Loose matter one blows over a line, as its depth over the meter before it, on an object as seen from above")] public (UnitsNet.Length Right, UnitsNet.Length Down) Push { get; init; }
    [Description("Slope of the line from the top of an obstacle to where the wind behind it starts to return, 0 for none behind any")][Range(0f, 100f)] public float Wake { get; init; }
}

[Description("How ground gives way to storms, takes in their water and lets go of what lies loose")]
public sealed record ErosionGround(
    [property: Description("Way water and wind are followed at each level of detail, several times that over which water soaks in")] UnitsNet.Length Travel,
    [property: Description("Slope at which loose matter comes to rest. Below 1 it slides off a wall, over 1 it clings")] float Repose,
    [property: Description("Slope past which bare bed crumbles")] float Strength) {
    [Description("Finest relief that steers water and loose matter, 2.7 mm for water, which levels what is finer, 0 for every texel")] public UnitsNet.Length Scale { get; init; }

    // --- [WATER]

    [Description("How far water keeps to the steepest way down and cuts deeper where it ran together, a sheet at 0 and single streams at 4")][Range(0f, 8f)] public float Gathering { get; init; }
    [Description("Share of the water that ground all of pores takes in along the way it runs")] public UnitsNet.ReciprocalLength Soaking { get; init; }
    [Description("Depth of water the air takes in one storm, which ends a thin film before a deep one")] public UnitsNet.Length Drying { get; init; }
    [Description("Depth of water that a face looking down holds until it dries, 0.03 mm on glass and 0.06 to 0.1 on plastics. The rest drips off")] public UnitsNet.Length Clinging { get; init; } = UnitsNet.Length.FromMillimeters(0.05d);
    [Description("Share of its matter water throws clear with drops along its way down an upright face")] public UnitsNet.ReciprocalLength Shedding { get; init; }

    // --- [WEAR]

    [Description("Power of its hardness by which the bed resists, 0 giving way alike and 4.5 from loose earth to marble")][Range(0f, 16f)] public float Selectivity { get; init; }
    [Description("Depth of loose earth that a meter of rain knocks off where it strikes")][Range(0f, 1f)] public float Beating { get; init; }
    [Description("Depth to which weather loosens the bed. An edge is met from both sides and wears faster within it")] public UnitsNet.Length Rounding { get; init; }
    [Description("Volume of matter that a volume of water moving down a unit slope can hold")] public float Capacity { get; init; }
    [Description("Share of missing load that water picks from loose earth along the way it runs")] public UnitsNet.ReciprocalLength Abrasion { get; init; }
    [Description("Share by which water and wind take up or drop what their load wants or is over by, along the way they run")] public UnitsNet.ReciprocalLength Settling { get; init; }

    // --- [SUBSTANCES]

    [Description("Depth of each of two substances one storm dissolves from ground that is all source")] public (UnitsNet.Length First, UnitsNet.Length Second) Dissolving { get; init; }
    [Description("Share of each that stains the ground along its way. The rest dries where the water ends, as a rim")] public (UnitsNet.ReciprocalLength First, UnitsNet.ReciprocalLength Second) Fixing { get; init; }
    [Description("Share of what each left dry that the next storm takes up again, 1 for a salt and 0 for rust")] public (float First, float Second) Redissolving { get; init; }
}

[Description("Storms that wear a surface, carry what they wore and lay it down, for a picture of heights as for a material")]
public sealed record ReliefErosion(ErosionStorm Storm, ErosionGround Ground) {
    public imaging_relief_erosion Parameters() => new() {
        storm = new() {
            up = Storm.Up.IfNone(Vector3.Zero), slant = Storm.Slant, push = new Vector2((float)Storm.Push.Right.Meters, (float)Storm.Push.Down.Meters), scatter = Storm.Scatter, wake = Storm.Wake,
            rain = (float)Storm.Rain.Meters, film = (float)Storm.Film.InverseMeters, storms = Storm.Storms, behind = Storm.Behind, fall = Storm.Fall.Map(static fallen => (float)fallen.Depth.Meters).IfNone(0f),
            dust = Storm.Fall.Map(static fallen => Gamut.StandardRgb.Linear(fallen.Color).AsVector3()).IfNone(Vector3.Zero),
        },
        ground = new() {
            scale = (float)Ground.Scale.Meters, travel = (float)Ground.Travel.Meters, gathering = Ground.Gathering, soaking = (float)Ground.Soaking.InverseMeters, drying = (float)Ground.Drying.Meters,
            shedding = (float)Ground.Shedding.InverseMeters, repose = Ground.Repose, strength = Ground.Strength, selectivity = Ground.Selectivity, beating = Ground.Beating,
            rounding = (float)Ground.Rounding.Meters, capacity = Ground.Capacity, abrasion = (float)Ground.Abrasion.InverseMeters, settling = (float)Ground.Settling.InverseMeters,
            dissolving = new Vector2((float)Ground.Dissolving.First.Meters, (float)Ground.Dissolving.Second.Meters),
            fixing = new Vector2((float)Ground.Fixing.First.InverseMeters, (float)Ground.Fixing.Second.InverseMeters),
            redissolving = new Vector2(Ground.Redissolving.First, Ground.Redissolving.Second), clinging = (float)Ground.Clinging.Meters,
        },
    };
}

[Description("Storms over a picture of heights. A material takes the same process as MaterialSurroundings.Erosion")]
public sealed record Erosion(ReliefGrid Grid, ReliefErosion Process) {
    [Description("Channel of the picture that holds the heights, not a number where there is none")] public int Channel { get; init; }
    [Description("Mesh the heights lie on. Water then goes on across its charts")] public Option<ReliefMesh> Mesh { get; init; }

    // --- [WEATHER]

    [Description("Share of the open sky in alpha, as ReliefMeasure.Sky gives it, which lets dust fall. All of it when empty")] public Option<Picture> Sky { get; init; }
    [Description("Factor on the rain in red and on what falls in green")] public Option<Picture> Supply { get; init; }
    [Description("Unit gravity to the right and down, the outward normal against up in blue, and in alpha the share of the rain that splashes up from below. An upright wall when empty")]
    public Option<Picture> Facing { get; init; }

    // --- [GROUND]

    [Description("Hardness of the bed over 10 on the scale of Mohs, in red. That of loose earth when empty")] public Option<Picture> Hardness { get; init; }
    [Description("Share of the bed that is open to water in red, all of it when empty")] public Option<Picture> Pores { get; init; }
    [Description("Fill of those pores before the first storm in red")] public Option<Picture> Damp { get; init; }
    [Description("Color of the bed when dry, which what wears off keeps")] public Option<Picture> Color { get; init; }
    [Description("Meters of loose matter that lie on the bed in red, and its color when dry")] public Option<(Picture Depth, Option<Picture> Color)> Loose { get; init; }
    [Description("How far the ground is a source of each of two substances that water dissolves, in red and green")] public Option<Picture> Sources { get; init; }
}

[Description("What storms leave. One simulation makes every picture that is read, and the picture of the ground is kept for the next drawing")]
public sealed record ErodedRelief(
    [property: Description("Height of the bed, then the depths of loose matter, of water left and of the first substance where water dried, in meters")] Picture Ground,
    [property: Description("Water that passes in one storm to the right and down, in cubic meters for each meter of width, and in blue what lets go of an overhang there and falls")] Picture Runoff) {
    [Description("Color of the loose matter when dry, and the fill of the pores in alpha. None where the erosion states no color")] public Option<Picture> Soil { get; init; }
    [Description("Meters of each of the two substances where water dried or soaked in. None where the erosion states no source")] public Option<Picture> Crust { get; init; }

    [Description("The worn heights, the bed with what lies loose on it")]
    public Picture Heights => new Picture.Transformed(Ground, new ColorTransform.Affine(new Matrix4x4(1f, 1f, 1f, 0f, 1f, 1f, 1f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 1f)));
}
