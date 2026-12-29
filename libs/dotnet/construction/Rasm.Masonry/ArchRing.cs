using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ArchOrder {
    public int Headers { get; init => field = int.Max(1, value); } = 1;

    public double Thickness { get; init; } = 1d;

    public bool Strip { get; init; }

    public Option<double> Length { get; init; }

    public double Proud { get; init; }

    public double Toothed { get; init; }

    public bool Open { get; init; }

    public double Returns { get; init; }

    [Display(Name = "Whole bricks")]
    public bool Rough { get; init; }

    public UnitKind Kind { get; init; } = UnitKind.Voussoir;

    public Option<double> Depth { get; init; }

    [JsonIgnore]
    public bool Bears => !Strip && !Open;

    public static Seq<ArchOrder> Recessed(int count, double step, ArchOrder order)
        => toSeq(Range(1, count)).Map(ring => order with { Kind = order.Kind with { Projection = order.Kind.Projection - (count - ring) * step } }).Strict();
}

public sealed record RingEnds(Option<double> Left = default, Option<double> Right = default) {
    public bool Shared { get; init; }

    public RingEnds Scaled(double along) => this with { Left = Left.Map(line => line * along), Right = Right.Map(line => line * along) };
}

public sealed record ArchScreen(
    double Length,
    double Height,
    double Depth) {
    public double Back { get; init; }

    public bool Closed { get; init; }

    public ArchScreen Scaled(double along, double up, double through) => this with { Length = Length * along, Height = Height * up, Depth = Depth * through, Back = Back * through };
}

public sealed record ArchRing(
    double Crown,
    double Depth = 0d) {
    public const int MaximumStones = 99;
    internal const double DefaultSlope = double.Pi / 3d;

    public ArcCorner Corner { get; init; } = ArcCorner.Extended;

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
    public double Level { get; init; }

    [Display(Name = "Abutment")]
    public double Slope { get; init; } = DefaultSlope;

    [Display(Name = "Wall courses")]
    public double CourseHeight { get; init; }

    internal Seq<ArchOrder> Merged
        => Orders.Map(static order => order with { Headers = 1, Thickness = order.Headers * order.Thickness })
            .Fold(Seq<ArchOrder>(), static (held, order) => held.Last.Filter(last => last.Bears && order.Bears).Match(
                Some: last => held.Init.Add(last with { Thickness = last.Thickness + order.Thickness }), None: () => held.Add(order)));

    // --- [KEYSTONE]

    public bool Keystone { get; init => (field, Count) = (value, value ? Count | 1 : Count); }

    [Display(Name = "Keystone")]
    public double KeyWidth { get; init; } = 1.25;

    [JsonIgnore]
    public double Widths => Keystone ? Count - 1d + KeyWidth : Count;

    public double Projection { get; init; } = 0.25;

    [JsonIgnore]
    [Display(Name = "Above the ring")]
    public double KeyProjection => Keystone ? Crown * Projection : 0d;

    public double Drop { get; init; }

    [JsonIgnore]
    [Display(Name = "Keystone drop")]
    public double KeyDrop => Keystone ? Crown * Drop : 0d;

    [Display(Name = "Keystone out of the wall")]
    public double KeyProud { get; init; }

    [Display(Name = "Stones stepping up")]
    public int KeySteps { get; init => field = int.Max(0, value); }

    // --- [SCREEN]

    public Option<ArchScreen> Screen { get; init; }

    // --- [JAMBS]

    [Display(Name = "Jamb")]
    public double LeftJamb { get; init; }

    [Display(Name = "Jamb")]
    public double RightJamb { get; init; }

    [Display(Name = "Rings down the jambs")]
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
