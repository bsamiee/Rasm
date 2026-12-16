using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json.Serialization;
using Arches.Profiles;
using MathNet.Numerics;
using Rasm.Geometry;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchRing(double Crown, double Depth) {
    public double Taper { get; init; } = 1d;

    [JsonIgnore]
    [Display(Name = "Ring at the foot")]
    public double Foot { get => Crown * Taper; init => Taper = value / Crown; }

    // --- [STONES]

    [Display(Name = "Stones")]
    public int Count { get; init => field = Keystone ? value | 1 : value; } = 13;

    public double Joint { get; init; }

    [Display(Name = "Abutment")]
    public double Slope { get; init; } = double.Pi / 3d;

    // --- [KEYSTONE]

    public bool Keystone { get; init => (field, Count) = (value, value ? Count | 1 : Count); }

    [Display(Name = "Keystone")]
    public double KeyWidth { get; init; } = 1.25;

    public double Projection { get; init; } = 0.25;

    [JsonIgnore]
    [Display(Name = "Above the ring")]
    public double KeyProjection { get => Keystone ? Crown * Projection : 0d; init => (Keystone, Projection) = (true, value / Crown); }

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

    private const double UsualDepth = 0.25;

    public static ArchRing Shares(ArchShape shape) => new(shape.Type.Family == ArchFamily.Flat ? 1d / 10d : 1d / 12d, UsualDepth);

    public ArchRing Sized(double span, double metres)
        => this with { Crown = Crown * span, Joint = Joint / metres, Depth = Depth.Equals(UsualDepth) ? double.Min(Depth * span, 0.8 / metres) : Depth * span };

    public ArchRing Shared(double span, double metres) => this with { Crown = Crown / span, Joint = Joint * metres, Depth = Depth / span };

    public ArchRing Scaled(double along, double up, double through) => this with { Crown = Crown * up, Joint = Joint * along, Depth = Depth * through };
}

internal sealed record RingSection(ArchShape Shape, ArchRing Ring) {
    private const double Miter = 4d;

    private ArchProfile Profile => Shape.Profile;

    public double Length => 2d * Profile.Bedding.Length;

    public Option<Complex> Aim => Shape.Type.Family == ArchFamily.Flat ? Some(new Complex(0d, -double.Tan(Ring.Slope) / 2d)) : None;

    // --- [STONES]

    public Option<int> Middle => int.IsOddInteger(Ring.Count) ? Some(Ring.Count / 2) : None;

    public Seq<double> Beds {
        get {
            (int side, int middle) = int.DivRem(Ring.Count, 2);
            double half = side + middle * (Ring.Keystone ? Ring.KeyWidth : 1d) / 2d;
            Seq<double> left = toSeq(Range(0, side + 1)).Map(stone => stone / half).Strict();
            return (left + (middle is 0 ? left.Init : left).Rev().Map(static along => 2d - along)).Strict();
        }
    }

    public Seq<(double From, double To)> Stones {
        get {
            (Seq<double> beds, double gap) = (Beds, Ring.Joint / Length);
            return beds.Zip(beds.Tail).Map((pair, stone) => (From: pair.First + (stone is 0 ? 0d : gap), To: pair.Second - (stone == Ring.Count - 1 ? 0d : gap))).Strict();
        }
    }

    public double Raised(int stone) => Middle == Some(stone) ? Ring.KeyProjection : 0d;

    // --- [BEDS]

    public (Complex At, Complex Outward) Bed(double along) {
        Complex at = Profile.Bedding.At(along);
        return (at, Aim.Map(aim => (at - aim) / Complex.Abs(at - aim)).IfNone(() => Crowned(along) ? Complex.ImaginaryOne : Profile.Bedding.Outward(along)));
    }

    private static bool Crowned(double along) => double.Abs(along - 1d) <= ArchProfile.Tolerance;

    private double Thickness(double along) => double.Lerp(Ring.Foot, Ring.Crown, double.Min(along, 2d - along));

    private Complex Edge(double along, double raised) => Profile.Bedding.At(along) + Profile.Bedding.Outward(along) * (Thickness(along) + raised);

    public Complex Outer(double along, double raised = 0d)
        => (Bed(along), Aim.IsSome, Crowned(along)) switch {
            (var (at, outward), true, _) => at + outward * ((Ring.Crown + raised - at.Imaginary) / outward.Imaginary),
            (var (at, _), false, true) => Closing(raised).Map(static arc => arc.End).IfNone(new Complex(0d, at.Imaginary + Ring.Crown + raised)),
            (_, false, false) => Edge(along, raised),
        };

    public Complex Inner(double along) => Profile.Line.At(Cut(along));

    private double Cut(double along)
        => Profile is { Foiled: true, Line: ProfileLine.Struck { Half: var half } } ? Crossed(half, double.Min(along, 2d - along)).Map(share => along > 1d ? 2d - share : share).IfNone(along) : along;

    private Option<double> Crossed(ArcChain half, double share) {
        (Complex at, Complex outward) = Bed(share);
        return toSeq(half.Crossings(at, outward).OrderBy(crossing => Complex.Abs(half.At(crossing) - at))).Head;
    }

    public Option<(Complex At, int Arc)> Center(double along)
        => Joins.Zip(Profile.Arcs).Map(static (row, index) => (End: row.First, row.Second.Center, Arc: index))
            .Find(row => double.Min(along, 2d - along) <= row.End + ArchProfile.Tolerance)
            .Map(row => (along > 1d ? -Complex.Conjugate(row.Center) : row.Center, row.Arc));

    private Seq<double> Joins => Profile.Arcs.Scan(0d, static (reached, arc) => reached + arc.Length).Tail.Map(reached => reached / Profile.Bedding.Length).Strict();

    // --- [EXTRADOS]

    private Option<CircularArc> Closing(double raised)
        => from last in Profile.Arcs.Last
           where Profile.Pointed
           from offset in last.Offset(Ring.Crown + raised)
           from top in toSeq(offset.Circle.Crossings(Complex.Zero, Complex.ImaginaryOne, ArchProfile.Tolerance)
               .Filter(at => at.Imaginary > Profile.Rise && at.Imaginary <= Profile.Bedding.At(1d).Imaginary + Miter * (Ring.Crown + raised))
               .OrderBy(static at => at.Imaginary)).Head
           select new CircularArc(offset.Center, offset.End, ((top - offset.Center) / (offset.End - offset.Center)).Phase);

    public Option<ArcChain> Struck(double raised)
        => Profile.Bedding is ProfileLine.Struck struck && Ring.Taper.Equals(1d) && Aim.IsNone && (!Profile.Pointed || Closing(raised).IsSome)
            ? struck.Whole.Bind(whole => whole.Offset(Ring.Crown + raised, ArcCorner.Extended)).ToOption()
            : None;

    public (Func<double, Complex> At, double To, Seq<double> Breaks) Rim(double raised) {
        Seq<double> joins = Joins.Init;
        (Complex eave, Complex top) = (Edge(1d, raised), Outer(1d, raised));
        Func<double, Complex> closing = Closing(raised).Map<Func<double, Complex>>(static arc => arc.At).IfNone(() => share => eave + (top - eave) * share);
        return Profile.Pointed
            ? (at => at switch {
                <= 1d => Edge(at, raised),
                <= 2d => closing(at - 1d),
                <= 3d => -Complex.Conjugate(closing(3d - at)),
                _ => -Complex.Conjugate(Edge(4d - at, raised)),
            }, 4d, (joins + Seq(1d, 2d, 3d) + joins.Rev().Map(static join => 4d - join)).Strict())
            : (at => Edge(at, raised), 2d, (joins.Add(1d) + joins.Rev().Map(static join => 2d - join)).Strict());
    }

    // --- [OUTLINES]

    public Seq<Complex> Extrados(double from, double to, double raised = 0d)
        => toSeq(Generate.LinearSpaced(int.Max(2, (int)double.Ceiling((to - from) * 72d)) + 1, from, to)
            .Concat(Profile.Pointed && from < 1d && to > 1d ? [1d] : []).Distinct().Order())
            .Map(along => (Along: along, At: Outer(along, raised)))
            .Filter(row => Aim.IsSome || !Profile.Pointed || Crowned(row.Along) || row.At.Real < 0d == row.Along < 1d)
            .Map(static row => row.At).Strict();

    public Seq<Complex> Intrados(double from, double to) => Profile.Line.Sampled(Cut(from), Cut(to));

    private Seq<Complex> Closed(double from, double to, double raised) => (Intrados(from, to) + Extrados(from, to, raised).Rev() + Inner(from)).Strict();

    public Complex Haunch {
        get {
            Complex foot = Outer(0d);
            return foot.Real < Strokes.Foot.Real ? foot : Strokes.Foot - Ring.Foot;
        }
    }

    public Seq<Complex> Outline(double floor)
        => floor < 0d
            ? (Intrados(0d, 2d) + Seq<Complex>(new(-Strokes.Foot.Real, floor), new(-Haunch.Real, floor)) + Extrados(0d, 2d).Rev() + Seq<Complex>(new(Haunch.Real, floor), new(Strokes.Foot.Real, floor))).Strict()
            : Closed(0d, 2d, 0d);

    public Seq<Seq<Complex>> Faces => Stones.Map((stone, index) => Closed(stone.From, stone.To, Raised(index))).Strict();

    // --- [LOADS]

    public Fin<MasonryRing> Masonry(Option<double> above)
        => from blocks in Stones.Map((stone, index) => (Outer: Extrados(stone.From, stone.To, Raised(index)), Inner: Intrados(stone.From, stone.To))).Traverse(outline =>
               Load.Region(outline.Inner + outline.Outer.Rev(), 1d).Map(weight => weight.Cons(above.Map(height => Wall(outline.Outer, height)).ToSeq()))).As()
           from ring in MasonryRing.Validated(Beds.Map(along => new Joint(Inner(along), Outer(along))).Strict(), blocks, ArchProfile.Tolerance)
           select ring;

    private Load Wall(Seq<Complex> outer, double above) {
        (double left, double right) = (outer.Min(static at => at.Real), outer.Max(static at => at.Real));
        double height = double.Max(Outer(1d).Imaginary + above - (outer[0].Imaginary + outer[^1].Imaginary) / 2d, 0d);
        return new Load(new((left + right) / 2d, Outer(1d).Imaginary), new(0d, -(right - left) * height));
    }
}
