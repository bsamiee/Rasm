using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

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

[Description("A ring of stones on an arch, its lengths as shares of the clear span. Stations run along the soffit, 0 at the left foot, 1 at the crown and 2 at the right foot")]
public sealed class RingSection {
    internal const double Drawn = 1e-5;

    private sealed record OuterEdge(Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks);

    private readonly Lazy<Option<(double Inner, double Outer)>> _crownCut;
    private readonly Lazy<Seq<(double At, Joint Joint)>> _sections;
    private readonly Lazy<Seq<MasonryUnit>> _stones;
    private readonly Lazy<Seq<Complex>> _roof;
    private readonly ICache<double, OuterEdge> _rims;
    private readonly ICache<double, Seq<MasonryUnit>> _laid = new ConcurrentLruBuilder<double, Seq<MasonryUnit>>().WithCapacity(3).WithAtomicGetOrAdd().Build();

    public ArchShape Shape { get; }

    public ArchRing Ring { get; }

    private ArchProfile Profile { get; }

    [Description("The point every joint of a flat arch runs to")]
    public Option<Complex> Aim { get; }

    [Description("The stone over the middle of the span, where the count is odd")]
    public Option<int> Middle { get; }

    public double KeystoneLimit { get; }

    public Seq<double> Beds { get; }

    [Description("Where each stone begins and ends, a joint apart")]
    public Seq<(double From, double To)> Spans { get; }

    private Func<double, double> Cut { get; }

    private RingSection(ArchShape shape, ArchRing ring) {
        (Shape, Profile, Aim) = (shape, shape.Profile, shape.Type.Aim(ring.Slope));
        int count = ring.Count;
        double gap = ring.Joint / Length;
        Beds = toSeq(Range(0, count + 1)).Map(bed => Station(bed <= count / 2, 2d * int.Min(bed, count - bed) / ring.Widths)).Strict();
        Spans = Beds.Zip(Beds.Tail).Map((pair, stone) => (From: pair.First + (stone is 0 ? 0d : gap), To: pair.Second - (stone == count - 1 ? 0d : gap))).Strict();
        Middle = int.IsOddInteger(count) ? Some(count / 2) : None;
        KeystoneLimit = Middle.Map(stone => Profile.ThickestFrom(Spans[stone].From)).IfNone(double.PositiveInfinity);
        Ring = ring.Keystone && ring.Crown + ring.KeyProjection > KeystoneLimit
            ? ring with { Projection = double.Max(0d, KeystoneLimit / ring.Crown - 1d) }
            : ring;
        _rims = new ConcurrentLruBuilder<double, OuterEdge>().WithCapacity(2 * ring.Rings + 2).WithAtomicGetOrAdd().Build();
        Cut = Profile is { Foiled: true, Line: ProfileLine.Struck { Half: var arcs } } ? FoilCuts(arcs) : identity;

        _crownCut = new(ResolveCrownCut);
        _sections = new(() => toSeq((ProfileLine.Sampling(0d, 2d, Profile.Bedding) + Beds).Distinct().Order()).Map(at => (At: at, Joint: Across(at))).Strict());
        _stones = new(() => Spans.Map((_, stone) => Stone(stone, Drawn)).Strict());
        _roof = new(() => RoofParts.Bind(part => Extrados(part.From, part.To, part.Raised)).Strict());
    }

    private Func<double, double> FoilCuts(ArcChain arcs) {
        ICache<double, double> cache = new ConcurrentLruBuilder<double, double>()
            .WithCapacity(int.Max(3, 4 * Spans.Count + arcs.Arcs.Count)).WithAtomicGetOrAdd().Build();
        return station => station is 0d or 1d or 2d ? station : cache.GetOrAdd(station, along => {
            double share = double.Min(along, 2d - along);
            (Complex point, Complex outward) = Bed(share);
            double nearest = arcs.NearestCrossing(point, outward, point).Map(static hit => hit.Station).IfNone(share);
            return along > 1d ? 2d - nearest : nearest;
        });
    }

    [Description("A ring that can be laid on the arch, or the first limit it passes: its thickness, then its stones and keystone, then its abutments and joints. Lengths are shares of the clear span")]
    public static Fin<RingSection> Of(ArchShape shape, ArchRing ring, double tolerance = ArchProfile.Tolerance) {
        bool flat = shape.Type.HasSkewback;
        return ring switch {
            _ when !(ring.Crown > tolerance) => Fault.Of(MasonryReason.RingClosed, ring.Crown),
            { Taper: not >= 0.25 } => Fault.Of(MasonryReason.FootBreaks, ring.Foot),
            _ when !(double.Max(ring.Crown, ring.Foot) <= shape.Profile.Thickest * (1d + ArchProfile.Tolerance) && double.IsFinite(ring.Foot))
                => Fault.Of(MasonryReason.HollowPassed, (ring.Crown, ring.Foot)),
            _ when flat && ring.Crown <= double.Abs(shape.Rise) => Fault.Of(MasonryReason.CamberExposed, ring.Crown),
            { Keystone: true, Count: < 3 } => Fault.Of(MasonryReason.KeystoneAlone, ring.Count),
            { Count: < 1 } => Fault.Of(MasonryReason.NoStone, ring.Count),
            { Count: > ArchRing.MaximumStones } => Fault.Of(MasonryReason.StonesThin, ring.Count),
            { Keystone: true, KeyWidth: not >= 0.5 } => Fault.Of(MasonryReason.KeystoneNarrow, ring.KeyWidth),
            { Keystone: true, KeyWidth: > 2d } => Fault.Of(MasonryReason.KeystoneWide, ring.KeyWidth),
            { Keystone: true, Projection: not >= 0d } => Fault.Of(MasonryReason.KeystoneSunk, ring.KeyProjection),
            { Keystone: true, Projection: double.PositiveInfinity } => Fault.Of(MasonryReason.HollowPassed, ring.KeyProjection),
            _ when flat && !(ring.Slope > 0d) => Fault.Of(MasonryReason.AbutmentFlat, ring.Slope),
            _ when flat && ring.Slope >= double.Pi / 2d => Fault.Of(MasonryReason.AbutmentSteep, ring.Slope),
            { Joint: not >= 0d } => Fault.Of(MasonryReason.JointClosed, ring.Joint),
            _ => new RingSection(shape, ring) switch {
                var section when !section.Spans.ForAll(static span => span.From < span.To) => Fault.Of(MasonryReason.JointsWide, ring.Joint),
                _ when !(ring.Thick > tolerance) => Fault.Of(MasonryReason.RingsThin, (ring.Rings, ring.Crown)),
                var section => section,
            },
        };
    }

    public double Length => 2d * Profile.Bedding.Length;

    // --- [STONES]

    [Description("Every stone from the left foot through the whole thickness, in however many rings it is laid")]
    public Seq<MasonryUnit> Stones => _stones.Value;

    [Description("The ring cut across at stations close enough to draw it, at every bed among them")]
    public Seq<(double At, Joint Joint)> Sections => _sections.Value;

    public Joint Across(double along) => new(Inner(along), Outer(along));

    [Description("How far a stone stands above the back of the ring")]
    public double Raised(int stone) => Middle == Some(stone) ? Ring.KeyProjection : 0d;

    private MasonryUnit Stone(int stone, double tolerance) {
        ((double Inner, double Outer) start, (double Inner, double Outer) end) = Limits(stone);
        return MasonryUnit.Of(Ring.Keystone && Middle == Some(stone) ? UnitKind.Key : UnitKind.Voussoir, new UnitAddress(stone - Ring.Count / 2, 0),
            Profile.Line.Traced(start.Inner, end.Inner, tolerance), Back(end.Outer, start.Outer, Raised(stone), tolerance));
    }

    private ((double Inner, double Outer) Start, (double Inner, double Outer) End) Limits(int stone) {
        (double from, double to) = Spans[stone];
        double raised = Raised(stone);
        double end = Rim(raised).End;
        double start = RimStation(from, raised);
        double stop = RimStation(to, raised);
        int side = stone - Ring.Count / 2;
        return _crownCut.Value.Filter(_ => side is -1 or 0).Match(
            Some: cut => side is -1 ? ((Cut(from), start), cut) : ((2d - cut.Inner, end - cut.Outer), (Cut(to), stop)),
            None: () => ((Cut(from), start), (Cut(to), stop)));
    }

    // --- [BEDS]

    public (Complex At, Complex Outward) Bed(double along) {
        (Complex point, Complex outward, _) = Profile.Bedding.Bed(along);
        return (point, Aim.Map(aim => (point - aim) / Complex.Abs(point - aim)).IfNone(outward));
    }

    [Description("Where a bed stands at a count of stones, and the count that brings it to a station")]
    public (Func<double, double> AtWidths, Func<double, double> WidthsAt) Bedding(int bed) {
        bool left = bed <= Ring.Count / 2;
        double divisions = 2d * int.Min(bed, Ring.Count - bed);
        return (widths => Station(left, divisions / widths), along => divisions / Station(left, along));
    }

    private static double Station(bool left, double towardCrown) => left ? towardCrown : 2d - towardCrown;

    public Complex Inner(double along) => Profile.Line.At(Cut(along));

    [Description("The compass center each joint runs from, with its foot on the soffit, where the center is in reach")]
    public Seq<(Complex At, Complex Foot)> JointCenters
        => Beds.Tail.Init.Choose(along => (Aim || Profile.Bedding.Bed(along).Arc.Map(index => Profile.Arcs[index])
                .Filter(arc => arc.Radius <= CompassStroke.Reach && !(Profile.Pointed && double.Abs(along - 1d) <= ArchProfile.Tolerance))
                .Map(arc => along > 1d ? -Complex.Conjugate(arc.Center) : arc.Center))
            .Map(aim => (aim, Inner(along)))).Strict();

    // --- [EXTRADOS]

    private OuterEdge Rim(double raised) => _rims.GetOrAdd(raised, Offset);

    private double RimStation(double along, double raised = 0d) {
        OuterEdge rim = Rim(raised);
        return along is 0d or 1d or 2d ? along * rim.End / 2d
            : rim.Arcs.Match(Some: chain => {
                (Complex origin, Complex normal) = Bed(along);
                Complex target = origin + normal * Thickness(along, raised);
                Option<ParameterSpan> half = (along < 1d ? ParameterSpan.Validated(0d, 0.5d) : ParameterSpan.Validated(0.5d, 1d)).ToOption();
                return (chain.ParametersAt(target).Head || chain.NearestCrossing(origin, normal, target, half).Map(static hit => hit.Station))
                    .Map(static parameter => 2d * parameter).IfNone(along);
            }, None: () => along < 1d ? along : rim.End - (2d - along));
    }

    private double Thickness(double along, double raised)
        => double.Lerp(Ring.Crown, Ring.Foot, double.Abs(1d - along)) + raised;

    private Option<(Func<double, Complex> At, Seq<double> Breaks)> TaperedHaunch(double raised, ArcCorner corner)
        => Profile.Bedding is ProfileLine.Struck { Half: { Arcs: [var before, var after] } half, Stations: [var station] }
            && Complex.Abs(before.Tangent(1d) - after.Tangent(0d)) > ArchProfile.Tolerance
            ? (half.Offset(Thickness(station, raised), corner).ToOption() ||
                half.Offset(Thickness(station, raised), ArcCorner.ByCurvature).ToOption()).Map<(Func<double, Complex>, Seq<double>)>(chain => {
                    double atTurn = Thickness(station, raised);
                    double blend = chain.Arcs.Count is 3 ? chain.Arcs[1].Length / (2d * chain.Length) : 0d;
                    double low = station * (1d - blend);
                    double high = station + (1d - station) * blend;
                    Complex Shift(CircularArc arc, double t, double along) => arc.At(t) + arc.Normal(t) * (Thickness(along, raised) - atTurn);
                    Complex At(double at) => at <= low ? Shift(chain.Arcs[0], at / low, station * (at / low))
                        : at < high ? chain.Arcs[1].At((at - low) / (high - low))
                        : Shift(chain.Arcs[^1], (at - high) / (1d - high), double.Lerp(station, 1d, (at - high) / (1d - high)));
                    return (At, blend > 0d ? Seq(low, high) : Seq(station));
                })
            : None;

    private OuterEdge Offset(double raised) {
        double height = Thickness(1d, raised);
        ArcCorner corner = Ring.Corner == ArcCorner.Extended && Profile.Pointed && Profile.Arcs is [.., { Sweep: > 0d } hollow]
            && hollow.Radius - height < double.Abs(hollow.Center.Real) ? ArcCorner.ByCurvature : Ring.Corner;
        Option<ArcChain> exact = Profile.Bedding is ProfileLine.Struck struck && Aim.IsNone && Ring.Taper is 1d
            ? struck.Whole.Bind(chain => chain.Offset(height, corner).ToOption() || chain.Offset(height, ArcCorner.ByCurvature).ToOption())
            : None;
        return exact.Match(
            Some: chain => new OuterEdge(Some(chain), along => chain.Locate(along / 2d).Point, 2d,
                toSeq(chain.Stations.Init.Map(static at => 2d * at).Filter(static at => double.Abs(at - 1d) > ArchProfile.Tolerance).Add(1d).Order()).Strict()),
            None: () => TracedRim(raised, height, corner));
    }

    private OuterEdge TracedRim(double raised, double height, ArcCorner corner) {
        Option<(Func<double, Complex> At, Seq<double> Breaks)> adjusted = TaperedHaunch(raised, corner);
        Seq<double> joins = adjusted.Map(static half => half.Breaks).IfNone(Profile.Bedding.Stations);
        return Profile.Pointed && Aim.IsNone ? Capped() : Reflected(1d, Edge, joins);

        Complex Edge(double along) => adjusted.Match(Some: half => half.At(along), None: () => OffsetAt(along));

        Complex OffsetAt(double along) {
            (Complex at, Complex outward) = Bed(along);
            return at + outward * (Aim.IsSome ? (height - at.Imaginary) / outward.Imaginary : Thickness(along, raised));
        }

        OuterEdge Capped() {
            Complex eave = Edge(1d);
            Complex crown = Profile.Bedding.At(1d);
            Option<ArcChain> crownPair = Profile.Bedding is ProfileLine.Struck { Half.Arcs: [.., var last] }
                ? ArcChain.Validated([last], ArchProfile.Tolerance).Bind(static side => side.Symmetric(Complex.Zero, Complex.ImaginaryOne))
                    .Bind(chain => chain.Offset(height, corner)).ToOption()
                : None;
            Complex apex = crownPair.Map(static chain => chain.Locate(0.5).Point).IfNone(crown + Complex.ImaginaryOne * height);
            Complex center = crownPair.Filter(static chain => int.IsEvenInteger(chain.Arcs.Count)).Map(static chain => chain.Arcs[chain.Arcs.Count / 2 - 1].Center).IfNone(crown);
            CircularArc cap = Complex.IsInfinity(center) ? CircularArc.Between(eave, apex) : new(center, eave, ((apex - center) / (eave - center)).Phase);
            return Reflected(2d, along => along <= 1d ? Edge(along) : cap.At(along - 1d), joins.Add(1d));
        }

        static OuterEdge Reflected(double crown, Func<double, Complex> half, Seq<double> breaks)
            => new(None, along => along <= crown ? half(along) : -Complex.Conjugate(half(2d * crown - along)),
                2d * crown, (breaks.Add(crown) + breaks.Rev().Map(join => 2d * crown - join)).Strict());
    }

    private Option<(double Inner, double Outer)> ResolveCrownCut() {
        double half = Ring.Joint / 2d;
        int leftStone = Ring.Count / 2 - 1;
        return Profile.Pointed && Aim.IsNone && Middle.IsNone && half > ArchProfile.Tolerance ? Opened(Spans[leftStone].From) : None;

        Option<(double Inner, double Outer)> Opened(double from) {
            double innerLo = Cut(from);
            OuterEdge rim = Rim(0d);
            double outerLo = RimStation(from);
            return Profile.Line.At(innerLo).Real < -half - ArchProfile.Tolerance
                && rim.At(outerLo).Real < -half - ArchProfile.Tolerance
                && Brent.TryFindRoot(t => Profile.Line.At(t).Real + half, innerLo, 1d, ArchProfile.Tolerance, 100, out double innerParam)
                && Brent.TryFindRoot(s => rim.At(s).Real + half, outerLo, rim.End / 2d, ArchProfile.Tolerance, 100, out double outerParam)
                && rim.At(outerParam).Imaginary > Profile.Line.At(innerParam).Imaginary + ArchProfile.Tolerance
                    ? Some((innerParam, outerParam)) : None;
        }
    }

    public Complex Outer(double along, double raised = 0d) => Rim(raised).At(RimStation(along, raised));

    private Seq<ArcVertex> Back(double from, double to, double raised, double tolerance) {
        OuterEdge rim = Rim(raised);
        return ArcPolygon.Traced(rim.At, ProfileLine.Broken(from, to, rim.Breaks), tolerance);
    }

    [Description("The back of the ring between two stations of the soffit, as the line it is drawn by")]
    public Seq<Complex> Extrados(double from, double to, double raised = 0d)
        => ArcPolygon.Flattened(Back(RimStation(to, raised), RimStation(from, raised), raised, Drawn), Drawn).Rev().Strict();

    // --- [OUTLINES]

    public Complex Haunch {
        get {
            Complex foot = Outer(0d);
            return foot.Real < ArchProfile.Foot.Real ? foot : ArchProfile.Foot - Ring.Foot;
        }
    }

    public Complex JambAt(double floor) {
        Complex haunch = Haunch;
        return new(floor > haunch.Imaginary ? double.Lerp(ArchProfile.Foot.Real, haunch.Real, floor / haunch.Imaginary) : haunch.Real, floor);
    }

    private Seq<(double From, double To, double Raised)> RoofParts
        => Middle.Filter(stone => Raised(stone) > 0d).Map(stone => {
            (double from, double to) = Spans[stone];
            return Seq((From: 0d, To: from, Raised: 0d), (From: from, To: to, Raised: Raised(stone)), (From: to, To: 2d, Raised: 0d));
        }).IfNone([(0d, 2d, 0d)]);

    [Description("The back of the ring from foot to foot, up and over a raised keystone")]
    public Seq<Complex> Roof => _roof.Value;

    public Seq<Complex> Outline(double floor) {
        Seq<Complex> jamb = floor < 0d ? [JambAt(floor), new(ArchProfile.Foot.Real, floor)] : [];
        return (Profile.Line.Sampled() + jamb.Rev().Map(static at => -Complex.Conjugate(at)) + Roof.Rev() + jamb + ArchProfile.Foot).Strict();
    }

    [Description("Outline of the ring and what it spans down to a floor, grown by the joint around it")]
    public ArcPolygon Opening(double joint, double tolerance, double floor = 0d) {
        Complex sill = floor < 0d ? JambAt(floor) : ArchProfile.Foot;
        return new ArcPolygon((Seq(new ArcVertex(sill), new ArcVertex(-Complex.Conjugate(sill)))
            + RoofParts.Rev().Bind(part => Back(RimStation(part.To, part.Raised), RimStation(part.From, part.Raised), part.Raised, tolerance))).Strict()).Inflated(joint);
    }

    // --- [UNITS]

    [Description("Every unit as it is laid, from the left foot: that jamb upward, each ring from the inner one, and the other jamb down. Edges follow the arch to the tolerance")]
    public Seq<MasonryUnit> Units(double tolerance, double floor = 0d)
        => (Jambs(floor, -1) + _laid.GetOrAdd(tolerance, held => (Spans.Map((_, stone) => Voussoir(stone, held))
            + toSeq(Range(1, Ring.Rings - 1)).Bind(ring => Outward(ring, held))).Strict()) + Jambs(floor, 1).Rev()).Strict();

    private MasonryUnit Voussoir(int stone, double tolerance) {
        MasonryUnit whole = Stone(stone, tolerance);
        double raised = Ring.Thick - Ring.Crown;
        return whole.Kind == UnitKind.Key || Ring is { Rings: 1, Rough: false } ? whole : Laid(whole.Address, whole.Edges.Intrados, Ring.Rings is 1 ? whole.Edges.Extrados
            : Back(RimStation(Spans[stone].To, raised), RimStation(Spans[stone].From, raised), raised, tolerance));
    }

    private Seq<MasonryUnit> Outward(int ring, double tolerance) {
        double low = ring * (Ring.Thick + Ring.Joint) - Ring.Crown;
        double high = ring == Ring.Rings - 1 ? 0d : low + Ring.Thick;
        bool circular = Rim(low).Arcs.IsSome;
        return Middle.Filter(_ => Ring.Keystone).Match(
            Some: key => Course(0d, Beds[key], key, static count => -count) + Course(Beds[key + 1], 2d, key, static _ => 1),
            None: () => Course(0d, 2d, Ring.Count, static count => -(count / 2)));

        Seq<MasonryUnit> Course(double from, double to, int below, Func<int, int> first) {
            (double start, double end) = (RimStation(from, low), RimStation(to, low));
            double length = ArcPolygon.Length(Back(start, end, low, tolerance));
            int nearest = int.Max(1, (int)double.Round(below * length / ArcPolygon.Length(Profile.Line.Traced(from, to, tolerance)), MidpointRounding.ToEven));
            int count = Profile.Pointed && !Ring.Keystone ? nearest | 1 : nearest;
            double half = Ring.Joint / (2d * length);
            return toSeq(Range(0, count)).Map(stone => {
                double left = At((double)stone / count + (stone is 0 && from is 0d ? 0d : half));
                double right = At((stone + 1d) / count - (stone == count - 1 && to is 2d ? 0d : half));
                return Laid(new UnitAddress(first(count) + stone, ring), Back(left, right, low, tolerance),
                    Back(RimStation(Bedded(right, low), high), RimStation(Bedded(left, low), high), high, tolerance));
            }).Strict();

            double At(double share) => circular ? double.Lerp(start, end, share) : RimStation(double.Lerp(from, to, share), low);
        }
    }

    private double Bedded(double station, double raised) {
        OuterEdge rim = Rim(raised);
        return station <= 0d ? 0d : station >= rim.End ? 2d
            : rim.Arcs.IsNone ? station < 1d ? station : double.Max(1d, station - rim.End + 2d)
            : Brent.TryFindRoot(along => RimStation(along, raised) - station, 0d, 2d, ArchProfile.Tolerance, 100, out double found) ? found : 1d;
    }

    private MasonryUnit Laid(UnitAddress address, Seq<ArcVertex> intrados, Seq<ArcVertex> extrados) {
        MasonryUnit cut = MasonryUnit.Of(UnitKind.Voussoir with { Projection = (address.Course - Ring.Rings + 1) * Ring.Step }, address, intrados, extrados);
        return Ring.Rough ? cut.Whole() : cut;
    }

    private Seq<MasonryUnit> Jambs(double floor, int side) {
        int rows = floor < 0d ? int.CreateSaturating(double.Clamp(double.Round(-floor / double.Max(Ring.Foot, Stones[0].Lengths.Extrados), MidpointRounding.ToEven),
            1d, ArchRing.MaximumStones)) : 0;
        double toe = JambAt(floor).Real;
        double top = double.Max(floor, Haunch.Imaginary);
        double gap = double.Min(Ring.Joint / 2d, double.Min(-floor, top - floor) / (3d * rows));
        return toSeq(Range(0, rows)).Map(row => {
            (double low, double high) = ((double)row / rows, (row + 1d) / rows);
            double bottom = row is 0 ? 0d : gap;
            (double innerFrom, double innerTo) = (double.Lerp(floor, 0d, low) + bottom, double.Lerp(floor, 0d, high) - gap);
            (double outerFrom, double outerTo) = (double.Lerp(floor, top, low) + bottom, double.Lerp(floor, top, high) - gap);
            Seq<Complex> corners = Seq(new Complex(ArchProfile.Foot.Real, innerFrom), new Complex(ArchProfile.Foot.Real, innerTo))
                + (outerTo > outerFrom ? Seq(new Complex(toe, outerTo)) : []) + new Complex(toe, outerFrom);
            return MasonryUnit.Of(UnitKind.Jamb, new UnitAddress(side, row - rows),
                new ArcPolygon(corners.Map(at => new ArcVertex(side < 0 ? at : -Complex.Conjugate(at))).Strict()), Complex.One);
        }).Strict();
    }

    // --- [STABILITY]

    [Description("The ring as blocks on their beds, each under its own weight and that of the wall above it. Gravity points straight down unless it is given")]
    public Fin<RigidBlockRing> Loaded(Option<WallLoad> wall = default, Option<Complex> gravity = default) {
        Complex pull = gravity.IfNone(new Complex(0d, -1d));
        return from projected in Fault.Unless(Complex.Abs(pull) > ArchProfile.Tolerance && Complex.IsFinite(pull), MasonryReason.GravityOutsideSection, pull)
               from toward in Fault.Unless(wall.IsNone || -pull.Imaginary > ArchProfile.Tolerance * Complex.Abs(pull), MasonryReason.WallGravityOutsideSection, pull)
               from above in wall.Map(load => load.Over(this, pull).MapFail(static error => Fault.Of(MasonryReason.LoadBroken, subject: null, inner: error))).IfNone(Seq<Seq<Load>>())
               from ring in RigidBlockRing.Of(Stones.Map(static stone => new Block(stone.Beds[0], stone.Beds[1], stone.Face.Flattened(Drawn)[0])).Strict(),
                   1d, ArchProfile.Tolerance, above, pull)
               select ring;
    }

    [Description("Where the thrust runs in the ring and how much room it has. A ring that falls has an answer too, and refuses in its Standing")]
    public Fin<RingStability> Assess(Option<WallLoad> wall = default, Option<Complex> gravity = default, CancellationToken token = default)
        => Loaded(wall, gravity).Bind(ring => ring.Assess(RingStability.Bands, token: token)
            .Map(assessment => new RingStability(assessment, ring, this, wall, gravity.Map(Complex.Abs).IfNone(1d))))
            .MapFail(static error => error.HasReason(StaticsReason.Unstable) ? Fault.Of(MasonryReason.Unstable, subject: null, inner: error) : error);

    [Description("Least thickness at the crown at which the ring stands, and at which its line keeps to the middle third, none where it does not within the crowns given")]
    public static (Option<double> Standing, Option<double> Central) LeastCrowns(ArchShape shape, ArchRing ring, ParameterSpan crowns,
        Option<WallLoad> wall = default, Option<Complex> gravity = default, CancellationToken token = default) {
        double least = shape.Type.HasSkewback ? double.Max(crowns.Start, shape.Profile.Rise + 2d * ArchProfile.Tolerance) : crowns.Start;
        double most = double.Min(crowns.End, shape.Profile.Thickest / double.Max(1d, ring.Taper));
        Func<double, Fin<RigidBlockRing>> loaded = memoUnsafe((double crown) => Of(shape, ring with { Crown = crown, Rings = 1 }).Bind(section => section.Loaded(wall, gravity)));
        Option<double> standing = Least(least, ThrustBand.Ring);
        return (standing, standing.Bind(low => Least(low, ThrustBand.MiddleThird)));

        Option<double> Least(double from, ThrustBand band)
            => ParameterSpan.Validated(from, most).Bind(span => RigidBlockRing.Critical(loaded, span, band, 1e-5, token)).ToOption();
    }
}
