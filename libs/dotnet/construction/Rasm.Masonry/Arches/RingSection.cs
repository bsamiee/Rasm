using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class RingSection {
    private readonly Lazy<Option<(double Inner, double Outer)>> _crownCut;
    private readonly Lazy<(Seq<double> Stations, Seq<Joint> Joints)> _sections;
    private readonly Lazy<Seq<((double Inner, double Outer) Start, (double Inner, double Outer) End)>> _stoneLimits;
    private readonly Lazy<Seq<(Seq<Complex> Inner, Seq<Complex> Outer)>> _stoneOutlines;
    private readonly Lazy<Seq<Seq<Complex>>> _stoneFaces;
    private readonly Lazy<Seq<Complex>> _roof;
    private readonly ICache<double, (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks)> _rims;

    public ArchShape Shape { get; }

    public ArchRing Ring { get; }

    private ArchProfile Profile { get; }

    public Option<Complex> Aim { get; }

    public Option<int> Middle { get; }

    public double KeystoneLimit { get; }

    public double Widths => Ring.Widths;

    public Seq<double> Beds { get; }

    public Seq<(double From, double To)> Stones { get; }

    public bool JointsFit { get; }

    private Func<double, double> Cut { get; }

    public RingSection(ArchShape shape, ArchRing ring) {
        (Shape, Profile, Aim) = (shape, shape.Profile, shape.Type.Focus.Map(focus => focus(ring.Slope)));
        int count = ring.Count;
        double gap = ring.Joint / Length;
        Beds = count >= (ring.Keystone ? 3 : 1) && count <= ArchRing.MaximumStones
            ? toSeq(Range(0, count + 1)).Map(bed => Station(bed <= count / 2,
                2d * int.Min(bed, count - bed) / ring.Widths)).Strict()
            : [];
        Stones = Beds.Zip(Beds.Tail).Map((pair, stone) => (From: pair.First + (stone is 0 ? 0d : gap), To: pair.Second - (stone == count - 1 ? 0d : gap))).Strict();
        Middle = int.IsOddInteger(Stones.Count) ? Some(Stones.Count / 2) : None;
        KeystoneLimit = Middle.Map(stone => Profile.ThickestFrom(Stones[stone].From)).IfNone(double.PositiveInfinity);
        Ring = ring.Keystone && ring.Crown > 0d && ring.Crown + ring.KeyProjection > KeystoneLimit
            ? ring with { Projection = double.Max(0d, KeystoneLimit / ring.Crown - 1d) }
            : ring;
        JointsFit = Ring.Joint is >= 0d and < double.PositiveInfinity && !Stones.IsEmpty
            && Stones.ForAll(static stone => stone is { From: >= 0d, To: <= 2d } && stone.From < stone.To);
        _rims = new ConcurrentLruBuilder<double, (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks)>()
            .WithCapacity(2 * ring.Rings + 2).WithAtomicGetOrAdd().Build();
        Cut = Profile is { Foiled: true, Line: ProfileLine.Struck { Half: var arcs } } ? FoilCuts(arcs) : identity;

        _crownCut = new(ResolveCrownCut);
        _stoneLimits = new(() => Stones.Map((range, index) => Limits(range, index)).Strict());
        _sections = new(() => {
            Seq<double> stations = toSeq((ProfileLine.Sampling(0d, 2d, Profile.Bedding) + Beds).Distinct().Order()).Strict();
            return (stations, stations.Map(Across).Strict());
        });
        _stoneOutlines = new(() => Stones.Map((_, stone) => OutlineAt(stone)).Strict());
        _stoneFaces = new(() => StoneOutlines.Map(static edges => edges.Inner + edges.Outer.Rev() + edges.Inner[0]).Strict());
        _roof = new(() => RoofBetween(RoofParts, 0d, 2d));
    }

    private Func<double, double> FoilCuts(ArcChain arcs) {
        ICache<double, double> cache = new ConcurrentLruBuilder<double, double>()
            .WithCapacity(int.Max(3, 4 * Stones.Count + arcs.Arcs.Count)).WithAtomicGetOrAdd().Build();
        return station => station is 0d or 1d or 2d ? station : cache.GetOrAdd(station, along => {
            double share = double.Min(along, 2d - along);
            (Complex point, Complex outward) = Bed(share);
            double nearest = arcs.NearestCrossing(point, outward, point).Map(static hit => hit.Station).IfNone(share);
            return along > 1d ? 2d - nearest : nearest;
        });
    }

    public double Length => 2d * Profile.Bedding.Length;

    public Fin<RingSection> Accepted(double tolerance)
        => from width in Fault.Unless(Ring.Crown > tolerance && double.Max(Ring.Crown, Ring.Foot) <= Profile.Thickest * (1d + ArchProfile.Tolerance) && double.IsFinite(Ring.Foot),
               MasonryReason.HollowPassed, (Ring.Crown, Ring.Foot))
           from taper in Fault.Unless(Ring.Taper >= 0.25, MasonryReason.FootBreaks, Ring.Foot)
           from camber in Fault.Unless(Aim.IsNone || Ring.Crown > double.Abs(Shape.Rise), MasonryReason.CamberExposed, Ring.Crown)
           from count in Fault.Unless(Ring.Count >= (Ring.Keystone ? 3 : 1) && Ring.Count <= ArchRing.MaximumStones,
               Ring.Keystone ? MasonryReason.KeystoneAlone : MasonryReason.StonesThin, Ring.Count)
           from key in Fault.Unless(Ring.KeyProjection is >= 0d and < double.PositiveInfinity && (!Ring.Keystone || Ring.KeyWidth is >= 0.5 and <= 2d),
               MasonryReason.KeystoneWide, (Ring.KeyWidth, Ring.KeyProjection))
           from slope in Fault.Unless(Aim.IsNone || Ring.Slope is > 0d and < double.Pi / 2d, MasonryReason.AbutmentFlat, Ring.Slope)
           from beds in Fault.Unless(JointsFit, MasonryReason.JointsWide, Ring.Joint)
           from rings in Fault.Unless(Thick > tolerance, MasonryReason.RingsThin, (Ring.Rings, Ring.Crown))
           select this;

    // --- [STONES]

    public Seq<Joint> Sections => _sections.Value.Joints;

    public Seq<double> Stations => _sections.Value.Stations;

    public Joint Across(double along) => new(Inner(along), Outer(along));

    public double Raised(int stone) => Middle == Some(stone) ? Ring.KeyProjection : 0d;

    public ((double Inner, double Outer) Start, (double Inner, double Outer) End) StoneStations(int stone) => _stoneLimits.Value[stone];

    private ((double Inner, double Outer) Start, (double Inner, double Outer) End) Limits((double From, double To) range, int stone) {
        (double from, double to) = range;
        double raised = Raised(stone);
        double end = Rim(raised).End;
        double start = RimStation(from, raised);
        double stop = RimStation(to, raised);
        int side = stone - Ring.Count / 2;
        return _crownCut.Value.Filter(_ => side is -1 or 0).Match(
            Some: cut => side is -1 ? ((Cut(from), start), cut) : ((2d - cut.Inner, end - cut.Outer), (Cut(to), stop)),
            None: () => ((Cut(from), start), (Cut(to), stop)));
    }

    public (Joint Start, Joint End) StoneEnds(int stone) {
        ((double Inner, double Outer) start, (double Inner, double Outer) end) = StoneStations(stone);
        Func<double, Complex> at = Rim(Raised(stone)).At;
        return (new Joint(Profile.Line.At(start.Inner), at(start.Outer)), new Joint(Profile.Line.At(end.Inner), at(end.Outer)));
    }

    // --- [BEDS]

    public (Complex At, Complex Outward) Bed(double along) {
        (Complex point, Complex outward, _) = Profile.Bedding.Bed(along);
        return (point, Aim.Map(aim => (point - aim) / Complex.Abs(point - aim)).IfNone(outward));
    }

    public (Func<double, double> AtWidths, Func<double, double> WidthsAt) Bedding(int bed) {
        bool left = bed <= Ring.Count / 2;
        double divisions = 2d * int.Min(bed, Ring.Count - bed);
        return (widths => Station(left, divisions / widths), along => divisions / Station(left, along));
    }

    private static double Station(bool left, double towardCrown) => left ? towardCrown : 2d - towardCrown;

    public Option<(Complex At, int Arc)> Center(double along)
        => Profile.Bedding.Bed(along).Arc.Map(index => (along > 1d ? -Complex.Conjugate(Profile.Arcs[index].Center) : Profile.Arcs[index].Center, index));

    public Complex Inner(double along) => Profile.Line.At(Cut(along));

    public Seq<(Complex At, Complex Foot)> JointCenters
        => Beds.Tail.Init.Choose(along => (Aim || Center(along)
                .Filter(center => Profile.Arcs[center.Arc].Radius <= CompassStroke.Reach && !(Profile.Pointed && double.Abs(along - 1d) <= ArchProfile.Tolerance))
                .Map(static center => center.At))
            .Map(aim => (aim, Inner(along)))).Strict();

    // --- [EXTRADOS]

    public (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks) Rim(double raised)
        => _rims.GetOrAdd(raised, Offset);

    public double RimStation(double along, double raised = 0d) {
        (Option<ArcChain> arcs, _, double end, _) = Rim(raised);
        return along is 0d or 1d or 2d ? along * end / 2d
            : arcs.Match(Some: chain => {
                (Complex origin, Complex normal) = Bed(along);
                Complex target = origin + normal * Thickness(along, raised);
                Option<ParameterSpan> half = along < 1d ? ParameterSpan.Validated(0d, 0.5d).ToOption() : ParameterSpan.Validated(0.5d, 1d).ToOption();
                return (chain.ParametersAt(target).Head ||
                    chain.NearestCrossing(origin, normal, target, half).Map(static hit => hit.Station))
                    .Map(static parameter => 2d * parameter).IfNone(along);
            }, None: () => along < 1d ? along : end - (2d - along));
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
                    Complex Shift(CircularArc arc, double t, double along) => arc.Center + (arc.At(t) - arc.Center)
                        * (1d - double.Sign(arc.Sweep) * (Thickness(along, raised) - atTurn) / arc.Radius);
                    Complex At(double at) => at <= low ? Shift(chain.Arcs[0], at / low, station * (at / low))
                        : at < high ? chain.Arcs[1].At((at - low) / (high - low))
                        : Shift(chain.Arcs[^1], (at - high) / (1d - high), double.Lerp(station, 1d, (at - high) / (1d - high)));
                    return (At, blend > 0d ? Seq(low, high) : Seq(station));
                })
            : None;

    private (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks) Offset(double raised) {
        double height = Thickness(1d, raised);
        ArcCorner corner = Ring.Corner == ArcCorner.Extended && Profile.Pointed && Profile.Arcs is [.., { Sweep: > 0d } hollow]
            && hollow.Radius - height < double.Abs(hollow.Center.Real) ? ArcCorner.ByCurvature : Ring.Corner;
        Option<ArcChain> exact = Profile.Bedding is ProfileLine.Struck struck && Aim.IsNone && Ring.Taper is 1d
            ? struck.Whole.Bind(chain => chain.Offset(height, corner).ToOption() || chain.Offset(height, ArcCorner.ByCurvature).ToOption())
            : None;
        return exact.Match<(Option<ArcChain>, Func<double, Complex>, double, Seq<double>)>(
            Some: chain => (exact, along => chain.Locate(along / 2d).Point, 2d,
                toSeq(chain.Stations.Init.Map(static at => 2d * at).Filter(static at => double.Abs(at - 1d) > ArchProfile.Tolerance).Add(1d).Order()).Strict()),
            None: () => TracedRim(raised, height, corner));
    }

    private (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks) TracedRim(double raised, double height, ArcCorner corner) {
        Option<(Func<double, Complex> At, Seq<double> Breaks)> adjusted = TaperedHaunch(raised, corner);
        Seq<double> joins = adjusted.Map(static half => half.Breaks).IfNone(Profile.Bedding.Stations);
        return Profile.Pointed && Aim.IsNone ? Capped() : Reflected(1d, Edge, joins);

        Complex Edge(double along) => adjusted.Match(Some: half => half.At(along), None: () => OffsetAt(along));

        Complex OffsetAt(double along) {
            (Complex at, Complex outward) = Bed(along);
            return at + outward * (Aim.IsSome ? (height - at.Imaginary) / outward.Imaginary : Thickness(along, raised));
        }

        (Option<ArcChain>, Func<double, Complex>, double, Seq<double>) Capped() {
            Complex eave = Edge(1d);
            Complex crown = Profile.Bedding.At(1d);
            Option<ArcChain> crownPair = Profile.Bedding is ProfileLine.Struck { Half.Arcs: [.., var last], TangentEnd.IsNone: true }
                ? ArcChain.Validated([last, new CircularArc(-Complex.Conjugate(last.Center), last.End, last.Sweep)], ArchProfile.Tolerance)
                    .Bind(chain => chain.Offset(height, corner)).ToOption()
                : None;
            Complex center = crownPair.Filter(static chain => int.IsEvenInteger(chain.Arcs.Count))
                .Map(static chain => chain.Arcs[chain.Arcs.Count / 2 - 1].Center).IfNone(crown);
            Complex apex = crownPair.Map(static chain => chain.Locate(0.5).Point).IfNone(crown + Complex.ImaginaryOne * height);
            CircularArc cap = new(center, eave, ((apex - center) / (eave - center)).Phase);
            return Reflected(2d, along => along <= 1d ? Edge(along) : cap.At(along - 1d), joins.Add(1d));
        }

        static (Option<ArcChain>, Func<double, Complex>, double, Seq<double>) Reflected(double crown, Func<double, Complex> half, Seq<double> breaks)
            => (None, along => along <= crown ? half(along) : -Complex.Conjugate(half(2d * crown - along)),
                2d * crown, (breaks.Add(crown) + breaks.Rev().Map(join => 2d * crown - join)).Strict());
    }

    private Option<(double Inner, double Outer)> ResolveCrownCut() {
        double half = Ring.Joint / 2d;
        int leftStone = Stones.Count / 2 - 1;
        return Profile.Pointed && Aim.IsNone && Middle.IsNone && half > ArchProfile.Tolerance && leftStone >= 0
            ? Opened(Stones[leftStone].From) : None;

        Option<(double Inner, double Outer)> Opened(double from) {
            double innerLo = Cut(from);
            (_, Func<double, Complex> at, double end, _) = Rim(0d);
            double outerLo = RimStation(from);
            return Profile.Line.At(innerLo).Real < -half - ArchProfile.Tolerance
                && at(outerLo).Real < -half - ArchProfile.Tolerance
                && Brent.TryFindRoot(t => Profile.Line.At(t).Real + half, innerLo, 1d, ArchProfile.Tolerance, 100, out double innerParam)
                && Brent.TryFindRoot(s => at(s).Real + half, outerLo, end / 2d, ArchProfile.Tolerance, 100, out double outerParam)
                && at(outerParam).Imaginary > Profile.Line.At(innerParam).Imaginary + ArchProfile.Tolerance
                    ? Some((innerParam, outerParam)) : None;
        }
    }

    public Complex Outer(double along, double raised = 0d) {
        (_, Func<double, Complex> at, _, _) = Rim(raised);
        return at(RimStation(along, raised));
    }

    // --- [OUTLINES]

    public Seq<Complex> Extrados(double from, double to, double raised = 0d)
        => ExtradosBetween(RimStation(from, raised), RimStation(to, raised), raised);

    private Seq<Complex> ExtradosBetween(double start, double end, double raised) {
        (_, Func<double, Complex> point, double extent, Seq<double> breaks) = Rim(raised);
        return Panels(start, end, breaks).Bind(pair => {
            double distance = pair.Second - pair.First;
            int divisions = extent > 2d && pair.First is >= 1d and < 3d
                ? 12
                : int.Max(2, (int)double.Ceiling(distance * 72d));
            return toSeq(Generate.LinearSpaced(divisions + 1, pair.First, pair.Second)).Init;
        }).Add(end).Map(point).Strict();
    }

    private static Seq<(double First, double Second)> Panels(double first, double last, Seq<double> breaks) {
        Seq<double> stations = first.Cons(breaks.Filter(at => at - first > ArchProfile.Tolerance && last - at > ArchProfile.Tolerance)).Add(last).Strict();
        return stations.Zip(stations.Tail);
    }

    public Seq<(Seq<Complex> Inner, Seq<Complex> Outer)> StoneOutlines => _stoneOutlines.Value;

    public (Seq<Complex> Inner, Seq<Complex> Outer) StoneOutline(int stone) => StoneOutlines[stone];

    private (Seq<Complex> Inner, Seq<Complex> Outer) OutlineAt(int stone) {
        ((double Inner, double Outer) start, (double Inner, double Outer) end) = StoneStations(stone);
        return (Profile.Line.Sampled(start.Inner, end.Inner), ExtradosBetween(start.Outer, end.Outer, Raised(stone)));
    }

    public (double Inner, double Outer) EdgeLengths(int stone) {
        ((double Inner, double Outer) first, (double Inner, double Outer) last) = StoneStations(stone);
        (double start, double end) = (first.Outer, last.Outer);
        (Option<ArcChain> arcs, Func<double, Complex> at, _, Seq<double> breaks) = Rim(Raised(stone));
        double inside = double.Abs(last.Inner - first.Inner) * Profile.Line.Length;
        double outside = Aim.IsSome ? Complex.Abs(at(end) - at(start)) :
            arcs.Map(chain => double.Abs(end - start) * chain.Length / 2d)
                .IfNone(() => Panels(start, end, breaks).Sum(panel => LengthOfPanel(panel.First, panel.Second)));
        return (inside, outside);

        double LengthOfPanel(double first, double last)
            => Integrate.GaussKronrod(parameter => {
                double step = (last - first) * 1e-4;
                double low = double.Max(first, parameter - step);
                double high = double.Min(last, parameter + step);
                return Complex.Abs(at(high) - at(low)) / (high - low);
            }, first, last);
    }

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

    public Seq<(double From, double To, double Raised)> RoofParts
        => Middle.Filter(stone => Raised(stone) > 0d).Map(stone => {
            (double from, double to) = Stones[stone];
            return Seq((From: 0d, To: from, Raised: 0d), (From: from, To: to, Raised: Raised(stone)), (From: to, To: 2d, Raised: 0d));
        }).IfNone([(0d, 2d, 0d)]);

    public Seq<Complex> Roof => _roof.Value;

    internal Seq<Complex> RoofBetween(Seq<(double From, double To, double Raised)> parts, double start, double end)
        => parts.Bind(part => {
            double from = double.Max(start, part.From);
            double to = double.Min(end, part.To);
            return from < to ? Extrados(from, to, part.Raised) : [];
        }).Strict();

    public Seq<Complex> Outline(double floor) {
        Seq<Complex> jamb = floor < 0d ? [JambAt(floor), new(ArchProfile.Foot.Real, floor)] : [];
        return (Profile.Line.Sampled() + jamb.Rev().Map(static at => -Complex.Conjugate(at)) + Roof.Rev() + jamb + ArchProfile.Foot).Strict();
    }

    public Seq<Seq<Complex>> Faces => _stoneFaces.Value;

    public Seq<Seq<Complex>> FacesTo(double floor) => JointsFit ? Faces + JambFaces(floor) : [];

    public Seq<Seq<Complex>> JambFaces(double floor) {
        return floor < 0d ? Laid() : [];

        Seq<Seq<Complex>> Laid() {
            double reach = double.Max(Ring.Foot, EdgeLengths(0).Outer);
            int rows = int.CreateSaturating(double.Clamp(double.Round(-floor / reach, MidpointRounding.ToEven), 1d, ArchRing.MaximumStones));
            double toe = JambAt(floor).Real;
            double outerTop = double.Max(floor, Haunch.Imaginary);
            double gap = double.Min(Ring.Joint / 2d, double.Min(-floor, outerTop - floor) / (3d * rows));
            return from row in toSeq(Range(0, rows))
                   let baseShare = row / (double)rows
                   let topShare = (row + 1d) / rows
                   let bottom = row is 0 ? 0d : gap
                   let innerFrom = double.Lerp(floor, 0d, baseShare) + bottom
                   let outerFrom = double.Lerp(floor, outerTop, baseShare) + bottom
                   let innerTo = double.Lerp(floor, 0d, topShare) - gap
                   let outerTo = double.Lerp(floor, outerTop, topShare) - gap
                   from side in Seq(1d, -1d)
                   let start = new Complex(side * ArchProfile.Foot.Real, innerFrom)
                   let peak = outerTo > outerFrom ? Some(new Complex(side * toe, outerTo)) : None
                   select Seq(start, new Complex(side * ArchProfile.Foot.Real, innerTo)) + peak.ToSeq() + Seq(new Complex(side * toe, outerFrom), start);
        }
    }

    // --- [UNITS]

    private double Thick => (Ring.Crown - (Ring.Rings - 1) * Ring.Joint) / Ring.Rings;

    public Seq<MasonryUnit> Units(double floor = 0d)
        => JointsFit ? (Stones.Map((_, stone) => Voussoir(stone)) + toSeq(Range(1, Ring.Rings - 1)).Bind(Outward) + Jambs(floor)).Strict() : [];

    public UnitOutline Opening(double joint, double floor = 0d) {
        Complex sill = floor < 0d ? JambAt(floor) : ArchProfile.Foot;
        return new UnitOutline((Seq(new UnitCorner(sill), new UnitCorner(-Complex.Conjugate(sill)))
            + RoofParts.Rev().Bind(part => Back(RimStation(part.To, part.Raised), RimStation(part.From, part.Raised), part.Raised))).Strict()).Grown(joint);
    }

    private MasonryUnit Voussoir(int stone) {
        ((double Inner, double Outer) start, (double Inner, double Outer) end) = StoneStations(stone);
        bool key = Ring.Keystone && Middle == Some(stone);
        double raised = Thick - Ring.Crown;
        return Shaped(key, new UnitAddress(stone - Ring.Count / 2, 0), Soffit(start.Inner, end.Inner), key || Ring.Rings is 1
            ? Back(end.Outer, start.Outer, Raised(stone)) : Back(RimStation(Stones[stone].To, raised), RimStation(Stones[stone].From, raised), raised));
    }

    private Seq<MasonryUnit> Outward(int ring) {
        double low = ring * (Thick + Ring.Joint) - Ring.Crown;
        double high = ring == Ring.Rings - 1 ? 0d : low + Thick;
        bool circular = Rim(low).Arcs.IsSome;
        return Middle.Filter(_ => Ring.Keystone).Match(
            Some: key => Laid(0d, Beds[key], key, static count => -count) + Laid(Beds[key + 1], 2d, key, static _ => 1),
            None: () => Laid(0d, 2d, Ring.Count, static count => -(count / 2)));

        Seq<MasonryUnit> Laid(double from, double to, int below, Func<int, int> first) {
            (double start, double end) = (RimStation(from, low), RimStation(to, low));
            double length = Measured(ExtradosBetween(start, end, low));
            int nearest = int.Max(1, (int)double.Round(below * length / Measured(Profile.Line.Sampled(from, to))));
            int count = Profile.Pointed && !Ring.Keystone ? nearest | 1 : nearest;
            double half = Ring.Joint / (2d * length);
            return toSeq(Range(0, count)).Map(stone => {
                double left = At((double)stone / count + (stone is 0 && from is 0d ? 0d : half));
                double right = At((stone + 1d) / count - (stone == count - 1 && to is 2d ? 0d : half));
                return Shaped(key: false, new UnitAddress(first(count) + stone, ring), Back(left, right, low),
                    Back(RimStation(Bedded(right, low), high), RimStation(Bedded(left, low), high), high));
            }).Strict();

            double At(double share) => circular ? double.Lerp(start, end, share) : RimStation(double.Lerp(from, to, share), low);
        }
    }

    private double Bedded(double station, double raised) {
        (Option<ArcChain> arcs, _, double end, _) = Rim(raised);
        return station <= 0d ? 0d : station >= end ? 2d
            : arcs.IsNone ? station < 1d ? station : double.Max(1d, station - end + 2d)
            : Brent.TryFindRoot(along => RimStation(along, raised) - station, 0d, 2d, ArchProfile.Tolerance, 100, out double found) ? found : 1d;
    }

    private static double Measured(Seq<Complex> points) => points.Zip(points.Tail, static (from, to) => Complex.Abs(to - from)).Sum(static length => length);

    private MasonryUnit Shaped(bool key, UnitAddress address, Seq<UnitCorner> front, Seq<UnitCorner> back) {
        (Complex left, Complex right) = (front[0].Place, front[^1].Place);
        (Complex first, Complex last) = (back[^1].Place - left, back[0].Place - right);
        Complex sum = first / Complex.Abs(first) + last / Complex.Abs(last);
        Complex along = sum / Complex.Abs(sum);
        Complex reach = along * double.Min((Complex.Conjugate(along) * first).Real, (Complex.Conjugate(along) * last).Real);
        return MasonryUnit.Of(key ? UnitKind.Key : UnitKind.Voussoir with { Projection = (address.Course - Ring.Rings + 1) * Ring.Step }, address,
            new UnitOutline(Ring.Rough && !key ? Seq(left, right, right + reach, left + reach).Map(static at => new UnitCorner(at)).Strict() : (front + back).Strict()), along);
    }

    private Seq<MasonryUnit> Jambs(double floor) {
        Seq<Seq<Complex>> faces = JambFaces(floor).Strict();
        int courses = faces.Count / 2;
        return faces.Map((face, index) => {
            bool left = int.IsEvenInteger(index);
            Seq<UnitCorner> corners = face.Init.Map(static at => new UnitCorner(at)).Strict();
            return MasonryUnit.Of(UnitKind.Jamb, new UnitAddress(left ? -1 : 1, index / 2 - courses), new UnitOutline(left ? corners : corners.Rev().Strict()), Complex.One);
        });
    }

    private Seq<UnitCorner> Soffit(double from, double to)
        => UnitOutline.Traced(Profile.Line.At, Paced(from, to, Profile.Line.Stations.Add(1d) + Profile.Line.Stations.Rev().Map(static at => 2d - at),
            circular: Profile.Line is ProfileLine.Struck or ProfileLine.Level or ProfileLine.Camber));

    private Seq<UnitCorner> Back(double from, double to, double raised) {
        (Option<ArcChain> arcs, Func<double, Complex> at, _, Seq<double> breaks) = Rim(raised);
        return UnitOutline.Traced(at, Paced(from, to, breaks, circular: arcs.IsSome));
    }

    private static Seq<double> Paced(double from, double to, Seq<double> breaks, bool circular) {
        double low = double.Min(from, to);
        Seq<double> stations = Panels(low, double.Max(from, to), breaks).Bind(panel => toSeq(Generate.LinearSpaced(
            circular ? 2 : (int)double.Ceiling((panel.Second - panel.First) * 12d) + 1, panel.First, panel.Second)).Tail);
        return (from <= to ? low.Cons(stations) : stations.Rev().Add(low)).Strict();
    }
}
