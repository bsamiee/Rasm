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

    public static ArchRing Proportioned(ArchShape shape, double span) => new(span / (shape.Type.Family == ArchFamily.Flat ? 10d : 12d), span / 4d);

    public ArchRing Scaled(double along, double up, double through) => this with { Crown = Crown * up, Joint = Joint * along, Depth = Depth * through };
}

internal sealed record RingSection(ArchShape Shape, ArchRing Ring) {
    private const int Samples = 72;
    private const double Miter = 4d;
    private const double Tolerance = 1e-9;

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

    public Seq<(double From, double To)> Stones
        => (Beds: Beds, Gap: Ring.Joint / Length) switch {
            var (beds, gap) => beds.Zip(beds.Tail).Map((pair, stone) => (From: pair.First + (stone is 0 ? 0d : gap), To: pair.Second - (stone == Ring.Count - 1 ? 0d : gap))).Strict(),
        };

    public double Raised(int stone) => Middle == Some(stone) ? Ring.KeyProjection : 0d;

    // --- [BEDS]

    public (Complex At, Complex Outward) Bed(double along)
        => Sided(along, share => (Profile.Bedding.At(share), (Aim, share) switch {
            ({ IsSome: true } aim, _) => aim.Map(at => Profile.Bedding.At(share) - at).Map(static away => away / Complex.Abs(away)).IfNone(Complex.ImaginaryOne),
            (_, >= 1d) => Complex.ImaginaryOne,
            _ => Profile.Bedding.Outward(share),
        }));

    public double Thickness(double along) => double.Lerp(Ring.Foot, Ring.Crown, double.Min(along, 2d - along));

    public Complex Outer(double along, double raised = 0d)
        => Bed(along) switch {
            var (at, outward) when Aim.IsSome => at + outward * ((Ring.Crown + raised - at.Imaginary) / outward.Imaginary),
            var (at, _) when double.Abs(along - 1d) <= Tolerance => Closing(raised).Map(static arc => arc.End).IfNone(new Complex(0d, at.Imaginary + Ring.Crown + raised)),
            var (at, outward) => at + outward * (Thickness(along) + raised),
        };

    private Option<CircularArc> Closing(double raised)
        => from last in Profile.Arcs.Last
           where Profile.Pointed
           from offset in last.Offset(Ring.Crown + raised)
           from top in toSeq(offset.Circle.Crossings(Complex.Zero, Complex.ImaginaryOne, Tolerance)
               .Filter(at => at.Imaginary > Profile.Rise && at.Imaginary <= Bed(1d).At.Imaginary + Miter * (Ring.Crown + raised))
               .OrderBy(static at => at.Imaginary)).Head
           select new CircularArc(offset.Center, offset.End, ((top - offset.Center) / (offset.End - offset.Center)).Phase);

    public Option<ArcChain> Struck(double raised)
        => Profile.Bedding is ProfileLine.Struck struck && Ring.Taper.Equals(1d) && Aim.IsNone && (!Profile.Pointed || Closing(raised).IsSome)
            ? struck.Whole.Bind(whole => whole.Offset(Ring.Crown + raised, ArcCorner.Extended)).ToOption()
            : None;

    public (Func<double, Complex> At, Seq<double> Breaks) Rim(double raised) {
        Func<double, Complex> left = share => Profile.Bedding.At(share) + Profile.Bedding.Outward(share) * (Thickness(share) + raised);
        Func<double, Complex> closing = Closing(raised).Map<Func<double, Complex>>(static arc => arc.At).IfNone(() => (Eave: left(1d), Top: Outer(1d, raised)) switch { var (eave, top) => share => eave + (top - eave) * share });
        Func<double, Complex> half = Profile.Pointed ? at => at > 1d ? closing(at - 1d) : left(at) : left;
        double crown = Profile.Pointed ? 2d : 1d;
        Seq<double> joins = Profile.Arcs.Init.Scan(0d, static (sum, arc) => sum + arc.Length).Tail.Map(reached => reached / Profile.Bedding.Length) + (Profile.Pointed ? Seq(1d, 2d) : Seq(1d));
        return (at => at > crown ? -Complex.Conjugate(half(2d * crown - at)) : half(at), (joins + joins.Init.Rev().Map(join => 2d * crown - join)).Strict());
    }

    public Complex Inner(double along) => Profile.Foiled ? Sided(Cut(along), share => (Profile.Line.At(share), Complex.Zero)).At : Bed(along).At;

    private double Cut(double along)
        => (Bed(double.Min(along, 2d - along)), Profile.Line) switch {
            (var (at, outward), ProfileLine.Struck { Half: var half }) => toSeq(half.Crossings(at, outward).OrderBy(share => Complex.Abs(half.At(share) - at))).Head
                .Map(share => along > 1d ? 2d - share : share).IfNone(along),
            _ => along,
        };

    private static (Complex At, Complex Outward) Sided(double along, Func<double, (Complex At, Complex Outward)> half)
        => along > 1d ? half(2d - along) switch { var (at, outward) => (-Complex.Conjugate(at), -Complex.Conjugate(outward)) } : half(along);

    // --- [OUTLINES]

    public Seq<Complex> Extrados(double from, double to, double raised = 0d)
        => toSeq(Generate.LinearSpaced(int.Max(2, (int)double.Ceiling((to - from) * Samples)) + 1, from, to)
            .Concat(Profile.Pointed && from < 1d && to > 1d ? [1d] : []).Distinct().Order())
            .Map(along => (Along: along, At: Outer(along, raised)))
            .Filter(row => Aim.IsSome || !Profile.Pointed || double.Abs(row.Along - 1d) <= Tolerance || row.At.Real < 0d == row.Along < 1d)
            .Map(static row => row.At).Strict();

    public Seq<Complex> Intrados(double from, double to)
        => (From: Profile.Foiled ? Cut(from) : from, To: Profile.Foiled ? Cut(to) : to) switch {
            var (start, end) => toSeq(Generate.LinearSpaced(int.Max(2, (int)double.Ceiling((end - start) * Samples)) + 1, start, end))
                .Map(along => Sided(along, share => (Profile.Line.At(share), Complex.Zero)).At).Strict(),
        };

    public Joint Joint(double along) => new(Inner(along), Outer(along));

    public Seq<Complex> Outline => (Intrados(0d, 2d) + Extrados(0d, 2d).Rev()).Strict();

    public Seq<Complex> Stone(int stone) => Stones[stone] switch { var (from, to) => (Intrados(from, to) + Extrados(from, to, Raised(stone)).Rev() + Inner(from)).Strict() };

    public Option<(Complex At, int Arc)> Center(double along)
        => Profile.Arcs.Scan(0d, static (reached, arc) => reached + arc.Length).Tail.Map(reached => reached / Profile.Bedding.Length).Zip(Profile.Arcs)
            .Map(static (row, index) => (End: row.First, row.Second.Center, Arc: index))
            .Find(row => double.Min(along, 2d - along) <= row.End + Tolerance)
            .Map(row => (along > 1d ? -Complex.Conjugate(row.Center) : row.Center, row.Arc));

    // --- [LOADS]

    public Fin<MasonryRing> Masonry(Option<double> above)
        => from blocks in Stones.Map((stone, index) => (Outer: Extrados(stone.From, stone.To, Raised(index)), Inner: Intrados(stone.From, stone.To))).Traverse(outline =>
               Load.Region(outline.Inner + outline.Outer.Rev(), 1d).Map(weight => weight.Cons(above.Map(height => Wall(outline.Outer, height)).ToSeq()))).As()
           from ring in MasonryRing.Validated(Beds.Map(Joint).Strict(), blocks, Tolerance)
           select ring;

    private Load Wall(Seq<Complex> outer, double above) {
        (double left, double right) = (outer.Min(static at => at.Real), outer.Max(static at => at.Real));
        double height = double.Max(Outer(1d).Imaginary + above - (outer[0].Imaginary + outer[^1].Imaginary) / 2d, 0d);
        return new Load(new((left + right) / 2d, Outer(1d).Imaginary), new(0d, -(right - left) * height));
    }
}
