using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How the stones of an arch are cut and laid. Any unit of length does, and a RingSection takes shares of the clear span")]
public sealed record ArchRing(
    [property: Description("Thickness at the crown")] double Crown,
    [property: Description("How far the ring reaches into the wall")] double Depth = 0d) {
    public const int MaximumStones = 99;

    public ArcCorner Corner { get; init; } = ArcCorner.Extended;

    public double Taper { get; init; } = 1d;

    [JsonIgnore]
    [Display(Name = "Ring at the foot")]
    public double Foot => Crown * Taper;

    // --- [STONES]

    [Display(Name = "Stones")]
    public int Count { get; init => field = Keystone ? value | 1 : value; } = 13;

    public double Joint { get; init; }

    public int Rings { get; init => field = int.Max(1, value); } = 1;

    internal double Thick => (Crown - (Rings - 1) * Joint) / Rings;

    [Display(Name = "Whole bricks")]
    public bool Rough { get; init; }

    [Display(Name = "Step between rings")]
    public double Step { get; init; }

    [Display(Name = "Abutment")]
    public double Slope { get; init; } = double.Pi / 3d;

    // --- [KEYSTONE]

    public bool Keystone { get; init => (field, Count) = (value, value ? Count | 1 : Count); }

    [Display(Name = "Keystone")]
    public double KeyWidth { get; init; } = 1.25;

    [JsonIgnore]
    [Description("The ring counted in widths of a common stone")]
    public double Widths => Keystone ? Count - 1d + KeyWidth : Count;

    public double Projection { get; init; } = 0.25;

    [JsonIgnore]
    [Display(Name = "Above the ring")]
    public double KeyProjection => Keystone ? Crown * Projection : 0d;

    // --- [JAMBS]

    [Display(Name = "Jamb")]
    public double LeftJamb { get; init; }

    [Display(Name = "Jamb")]
    public double RightJamb { get; init; }

    [JsonIgnore]
    public bool Square => LeftJamb is 0d && RightJamb is 0d;

    public double Splay(double depth) => depth * (double.Tan(LeftJamb) + double.Tan(RightJamb));

    public double Skew(double depth) => depth * (double.Tan(RightJamb) - double.Tan(LeftJamb)) / 2d;

    // --- [SIZE]

    public ArchRing Facing() => this with { Depth = 0d, LeftJamb = 0d, RightJamb = 0d };

    public ArchRing Scaled(double along, double up, double through) => this with { Crown = Crown * up, Joint = Joint * along, Depth = Depth * through, Step = Step * through };
}
