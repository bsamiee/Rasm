using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One ring of an arch through its thickness. The orders of an arch run from the soffit out, a joint apart, and share its thickness by the headers each is deep")]
public sealed record ArchOrder {
    [Description("Headers deep. From two on no joint runs round it: from the left foot, a stone that starts at the soffit with a brick two headers long takes turns with one that starts with a header")]
    public int Headers { get; init => field = int.Max(1, value); } = 1;

    [Description("Thickness of one of its headers over that of an order which states none. Half of it is a quarter of a brick")]
    public double Thickness { get; init; } = 1d;

    [Description("Laid along the curve from foot to foot, where it bears nothing")]
    public bool Strip { get; init; }

    [Description("Length of each piece along the curve over the thickness of a header. None for stones about as wide as those of the arch, and for a strip without beds")]
    public Option<double> Length { get; init; }

    [Description("How far every second stone from the foot stands out beyond the others")]
    public double Proud { get; init; }

    [Description("How far every second stone from the foot stops short of the opening, as a share of its own thickness, so the edge is toothed")]
    public double Toothed { get; init; }

    [Description("Stones with holes between them, turn about from header to header, as a chequer. It bears nothing")]
    public bool Open { get; init; }

    [Description("How far it runs on along the wall from each foot in a level course, over the thickness of a header")]
    public double Returns { get; init; }

    [Display(Name = "Whole bricks")]
    public bool Rough { get; init; }

    [Description("What its stones are, and how far they stand out of the wall, below 0 for an order set back")]
    public UnitKind Kind { get; init; } = UnitKind.Voussoir;

    [Description("How far it reaches into the wall, as far as the arch where none is stated. An order that stands clear behind the one before it starts at the soffit again")]
    public Option<double> Depth { get; init; }

    [JsonIgnore]
    public bool Bears => !Strip && !Open;

    [Description("Orders alike, each set back by the step behind the one outside it")]
    public static Seq<ArchOrder> Recessed(int count, double step, ArchOrder order)
        => toSeq(Range(1, count)).Map(ring => order with { Kind = order.Kind with { Projection = order.Kind.Projection - (count - ring) * step } }).Strict();
}

[Description("Upright lines a ring ends on where the ring of a neighbor comes to them over a pier, as far out from each foot of the clear span as they stand. A ring runs on where none is stated")]
public sealed record RingEnds(Option<double> Left = default, Option<double> Right = default) {
    [Description("The stone at the foot comes to the line itself, to be one with that of the neighbor. Every other stone keeps half a joint from it")]
    public bool Shared { get; init; }

    public RingEnds Scaled(double along) => this with { Left = Left.Map(line => line * along), Right = Right.Map(line => line * along) };
}

[Description("Bricks laid level across the opening of an arch, their ends turn about with holes unless it is closed")]
public sealed record ArchScreen(
    double Length,
    double Height,
    [property: Description("How thick it is through the wall")] double Depth) {
    [Description("How far behind the face of the wall it stands")]
    public double Back { get; init; }

    public bool Closed { get; init; }

    public ArchScreen Scaled(double along, double up, double through) => this with { Length = Length * along, Height = Height * up, Depth = Depth * through, Back = Back * through };
}

[Description("How the stones of an arch are cut and laid, in one unit of length. RingSection takes shares of the clear span")]
public sealed record ArchRing(
    [property: Description("Thickness at the crown")] double Crown,
    [property: Description("How far the ring reaches into the wall")] double Depth = 0d) {
    public const int MaximumStones = 99;

    public ArcCorner Corner { get; init; } = ArcCorner.Extended;

    [Description("Thickness at the foot as a share of that at the crown")]
    public double Taper { get; init; } = 1d;

    [JsonIgnore]
    [Display(Name = "Ring at the foot")]
    public double Foot => Crown * Taper;

    // --- [STONES]

    [Display(Name = "Stones")]
    public int Count { get; init => field = Keystone ? value | 1 : value; } = 13;

    public double Joint { get; init; }

    public Seq<ArchOrder> Orders { get; init => field = value.IsEmpty ? [new()] : value.Strict(); } = [new()];

    [Display(Name = "Level courses")]
    [Description("Share of the rise laid in level courses that step out. The beds above take up evenly the tilt those left out. An arch that springs from a sloped bed has none")]
    public double Level { get; init; }

    [Display(Name = "Abutment")]
    public double Slope { get; init; } = double.Pi / 3d;

    [Display(Name = "Wall courses")]
    [Description("Height of a course of the wall the back of the ring is stepped to, level on top and plumb at the sides, counted from the floor under the arch. 0 follows the arch")]
    public double CourseHeight { get; init; }

    [Description("The orders with every one that bears in one piece with the next")]
    internal Seq<ArchOrder> Merged
        => Orders.Map(static order => order with { Headers = 1, Thickness = order.Headers * order.Thickness })
            .Fold(Seq<ArchOrder>(), static (held, order) => held.Last.Filter(last => last.Bears && order.Bears).Match(
                Some: last => held.Init.Add(last with { Thickness = last.Thickness + order.Thickness }), None: () => held.Add(order)));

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

    [Description("How far the keystone hangs below the soffit, as a share of the crown")]
    public double Drop { get; init; }

    [JsonIgnore]
    [Display(Name = "Keystone drop")]
    public double KeyDrop => Keystone ? Crown * Drop : 0d;

    [Display(Name = "Keystone out of the wall")]
    public double KeyProud { get; init; }

    [Display(Name = "Stones stepping up")]
    [Description("Stones on each side of the keystone that rise and stand out toward it in equal steps, as in a triple keystone")]
    public int KeySteps { get; init => field = int.Max(0, value); }

    // --- [SCREEN]

    public Option<ArchScreen> Screen { get; init; }

    // --- [JAMBS]

    [Display(Name = "Jamb")]
    public double LeftJamb { get; init; }

    [Display(Name = "Jamb")]
    public double RightJamb { get; init; }

    [Display(Name = "Rings down the jambs")]
    [Description("The straight sides below the feet stand back and out as the rings do, a stone for each ring in every course")]
    public bool JambsFollow { get; init; }

    [JsonIgnore]
    public bool Square => LeftJamb is 0d && RightJamb is 0d;

    public double Splay(double depth) => depth * (double.Tan(LeftJamb) + double.Tan(RightJamb));

    public double Skew(double depth) => depth * (double.Tan(RightJamb) - double.Tan(LeftJamb)) / 2d;

    // --- [SIZE]

    public ArchRing Facing() => this with { Depth = 0d, LeftJamb = 0d, RightJamb = 0d };

    public ArchRing Scaled(double along, double up, double through) => this with {
        Crown = Crown * up,
        Joint = Joint * along,
        CourseHeight = CourseHeight * up,
        Depth = Depth * through,
        KeyProud = KeyProud * through,
        Screen = Screen.Map(screen => screen.Scaled(along, up, through)),
        Orders = Orders.Map(order => order with {
            Kind = order.Kind with { Projection = order.Kind.Projection * through },
            Proud = order.Proud * through,
            Depth = order.Depth.Map(depth => depth * through),
        }),
    };
}
