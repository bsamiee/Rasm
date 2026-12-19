using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json.Serialization;
using Arches.Profiles;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using MathNet.Numerics.Integration;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ArchRing(double Crown, double Depth) {
    internal const int MaximumStones = 99;

    public double Depth { get; init { field = value; Deepest = None; } } = Depth;

    [JsonIgnore]
    public Option<double> Deepest { get; init; }

    public ArcCorner Corner { get; init; } = ArcCorner.Extended;

    public double Taper { get; init; } = 1d;

    [JsonIgnore]
    [Display(Name = "Ring at the foot")]
    public double Foot { get => Crown * Taper; init => Taper = Crown > 0d ? value / Crown : 1d; }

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

    internal double BeddingAdjustment => Keystone ? KeyWidth - 1d : 0d;

    public double Projection { get; init; } = 0.25;

    [JsonIgnore]
    [Display(Name = "Above the ring")]
    public double KeyProjection { get => Keystone ? Crown * Projection : 0d; init => (Keystone, Projection) = (true, Crown > 0d ? value / Crown : 0d); }

    // --- [JAMBS]

    [Display(Name = "Jamb")]
    public double LeftJamb { get; init; }

    [Display(Name = "Jamb")]
    public double RightJamb { get; init; }

    [JsonIgnore]
    public bool Square => LeftJamb is 0d && RightJamb is 0d;

    public ArchRing Facing() => this with { Depth = 0d, LeftJamb = 0d, RightJamb = 0d };

    public double Splay(double depth) => depth * (double.Tan(LeftJamb) + double.Tan(RightJamb));

    public double Skew(double depth) => depth * (double.Tan(RightJamb) - double.Tan(LeftJamb)) / 2d;

    // --- [SIZE]

    private double MinimumCrown { get; init; }

    public static ArchRing Shares(ArchShape shape) {
        bool flat = shape.Type.Focus.IsSome;
        return new ArchRing(flat ? 0.1 : 1d / 12d, 0.25) { MinimumCrown = flat ? 0.22 : 0d, Deepest = Some(0.8) };
    }

    public ArchRing Sized(double span, double metres)
        => this with {
            Crown = double.Max(Crown * span, MinimumCrown / metres),
            MinimumCrown = 0d,
            Joint = Joint / metres,
            Depth = Deepest.Map(deepest => double.Min(Depth * span, deepest / metres)).IfNone(Depth * span),
        };

    public ArchRing Shared(double span, double metres) => this with { Crown = Crown / span, Joint = Joint * metres, Depth = Depth / span };

    public ArchRing Scaled(double along, double up, double through) => this with { Crown = Crown * up, Joint = Joint * along, Depth = Depth * through };
}

internal closed record WallFill {
    internal sealed record Uniform(double Height, double Depth) : WallFill;
    internal sealed record Profile(Seq<(double At, double Height, double Depth)> Stations) : WallFill;

    internal bool Valid => this switch {
        Uniform { Height: var height, Depth: > 0d and < double.PositiveInfinity } => double.IsFinite(height),
        Uniform => false,
        Profile { Stations: var stations } => stations.Count > 1
            && stations.ForAll(static station => double.IsFinite(station.At) && double.IsFinite(station.Height) && station.Depth is >= 0d and < double.PositiveInfinity)
            && stations.Zip(stations.Tail).ForAll(static pair => pair.First.At < pair.Second.At),
    };
}

internal sealed class RingSection {
    private readonly Lazy<Option<(double Inner, double Outer)>> _crownCut;
    private readonly Lazy<(Seq<double> Stations, Seq<Joint> Joints)> _sections;
    private readonly Lazy<Seq<(double InsideStart, double InsideEnd, double OutsideStart, double OutsideEnd)>> _stoneLimits;
    private readonly Lazy<Seq<(Seq<Complex> Inner, Seq<Complex> Outer)>> _stoneOutlines;
    private readonly Lazy<Seq<Seq<Complex>>> _stoneFaces;
    private readonly Lazy<(Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks)> _extrados;
    private readonly Lazy<(Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks)> _raisedExtrados;

    public RingSection(ArchShape shape, ArchRing ring) {
        (Shape, Profile, Aim) = (shape, shape.Profile, shape.Type.Focus.Map(focus => focus(ring.Slope)));
        (int side, int middle) = int.DivRem(ring.Count, 2);
        double half = (ring.Count + ring.BeddingAdjustment) / 2d;
        Seq<double> left = toSeq(Range(0, side + 1)).Map(stone => stone / half).Strict();
        double gap = ring.Joint / Length;
        Beds = (left + (middle is 0 ? left.Init : left).Rev().Map(static along => 2d - along)).Strict();
        Stones = Beds.Zip(Beds.Tail).Map((pair, stone) => (From: pair.First + (stone is 0 ? 0d : gap), To: pair.Second - (stone == ring.Count - 1 ? 0d : gap))).Strict();
        Middle = middle is 0 ? None : Some(side);
        KeystoneLimit = Middle.Map(stone => Profile.ThickestFrom(Stones[stone].From)).IfNone(double.PositiveInfinity);
        Ring = ring.Keystone && ring.Crown > 0d && ring.Crown + ring.KeyProjection > KeystoneLimit
            ? ring with { Projection = double.Max(0d, KeystoneLimit / ring.Crown - 1d) }
            : ring;
        _extrados = new(() => Offset(0d));
        _raisedExtrados = new(() => Offset(Ring.KeyProjection));
        Cut = Profile is { Foiled: true, Line: ProfileLine.Struck { Half: var arcs } } ? FoilCuts(arcs) : identity;

        _crownCut = new(ResolveCrownCut);
        _stoneLimits = new(() => Stones.Map((range, index) => Limits(range, index)).Strict());
        _sections = new(() => {
            Seq<double> stations = toSeq(Generate.LinearSpaced(145, 0d, 2d).Concat(Beds)
                .Concat(Profile.Bedding.Stations.SelectMany(static station => Seq(station, 2d - station)))
                .Distinct().Order()).Strict();
            return (stations, stations.Map(Across).Strict());
        });
        _stoneOutlines = new(() => toSeq(Range(0, Ring.Count)).Map(OutlineAt).Strict());
        _stoneFaces = new(() => StoneOutlines.Map(static edges => edges.Inner + edges.Outer.Rev() + edges.Inner[0]).Strict());
    }

    private Func<double, double> FoilCuts(ArcChain arcs) {
        BitFaster.Caching.ICache<double, double> cache = new ConcurrentLruBuilder<double, double>()
            .WithCapacity(4 * Ring.Count + arcs.Arcs.Count).WithAtomicGetOrAdd().Build();
        return station => station is 0d or 1d or 2d ? station : cache.GetOrAdd(station, along => {
            double share = double.Min(along, 2d - along);
            (Complex point, Complex outward) = Bed(share);
            double nearest = arcs.Crossings(point, outward).DefaultIfEmpty(share).MinBy(crossing => Complex.Abs(arcs.At(crossing).Point - point));
            return along > 1d ? 2d - nearest : nearest;
        });
    }

    public ArchShape Shape { get; }

    public ArchRing Ring { get; }

    private ArchProfile Profile { get; }

    public double Length => 2d * Profile.Bedding.Length;

    public Option<Complex> Aim { get; }

    // --- [STONES]

    public Option<int> Middle { get; }

    public double KeystoneLimit { get; }

    public Seq<double> Beds { get; }

    public Seq<Joint> Sections => _sections.Value.Joints;

    internal Seq<double> Stations => _sections.Value.Stations;

    public Joint Across(double along) => new(Inner(along), Outer(along));

    public Seq<(double From, double To)> Stones { get; }

    public double Raised(int stone) => Middle == Some(stone) ? Ring.KeyProjection : 0d;

    private (double InsideStart, double InsideEnd, double OutsideStart, double OutsideEnd) Limits((double From, double To) range, int stone) {
        (double from, double to) = range;
        double raised = Raised(stone);
        double end = Rim(raised).End;
        double start = RimStation(from, raised);
        double stop = RimStation(to, raised);
        int side = stone - Ring.Count / 2;
        return _crownCut.Value.Filter(_ => side is -1 or 0).Match(
            Some: cut => side is -1
                ? (Cut(from), cut.Inner, start, cut.Outer)
                : (2d - cut.Inner, Cut(to), end - cut.Outer, stop),
            None: () => (Cut(from), Cut(to), start, stop));
    }

    public (Joint Start, Joint End) StoneEnds(int stone) {
        (double from, double to, double start, double stop) = _stoneLimits.Value[stone];
        Func<double, Complex> at = Rim(Raised(stone)).At;
        return (new Joint(Profile.Line.At(from), at(start)), new Joint(Profile.Line.At(to), at(stop)));
    }

    // --- [BEDS]

    public (Complex At, Complex Outward) Bed(double along) {
        (Complex point, Complex outward, _) = Profile.Bedding.Bed(along);
        return (point, Aim.Map(aim => (point - aim) / Complex.Abs(point - aim)).IfNone(outward));
    }

    public Option<(Complex At, int Arc)> Center(double along)
        => Profile.Bedding.Bed(along).Arc.Map(index => (along > 1d ? -Complex.Conjugate(Profile.Arcs[index].Center) : Profile.Arcs[index].Center, index));

    private Func<double, double> Cut { get; }

    public Complex Inner(double along) => Profile.Line.At(Cut(along));

    // --- [EXTRADOS]

    public (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks) Rim(double raised)
        => raised is 0d ? _extrados.Value : raised == Ring.KeyProjection ? _raisedExtrados.Value : Offset(raised);

    public double RimStation(double along, double raised = 0d) {
        (Option<ArcChain> arcs, _, double end, _) = Rim(raised);
        return along is 0d or 1d or 2d ? along * end / 2d
            : arcs.Match(Some: chain => {
                (Complex origin, Complex normal) = Bed(along);
                Complex target = origin + normal * Thickness(along, raised);
                bool left = along < 1d;
                return (chain.ParametersAt(target).Head ||
                    toSeq(chain.Crossings(origin, normal)
                        .Where(parameter => left ? parameter <= 0.5 : parameter >= 0.5)
                        .OrderBy(parameter => Complex.Abs(chain.At(parameter).Point - target))).Head)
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
            ? struck.Whole.Bind(whole => whole.ToOption()
                .Bind(chain => chain.Offset(height, corner).ToOption() || chain.Offset(height, ArcCorner.ByCurvature).ToOption()))
            : None;
        return exact.Match<(Option<ArcChain>, Func<double, Complex>, double, Seq<double>)>(
            Some: chain => (exact, along => chain.At(along / 2d).Point, 2d, chain.Stations.Init.Map(static at => 2d * at).Strict()),
            None: () => TracedRim(raised, height, corner));
    }

    private (Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks) TracedRim(double raised, double height, ArcCorner corner) {
        Option<(Func<double, Complex> At, Seq<double> Breaks)> adjusted = TaperedHaunch(raised, corner);
        Seq<double> joins = adjusted.Map(static half => half.Breaks).IfNone(Profile.Bedding.Stations);
        Complex Edge(double along) {
            (Complex at, Complex outward) = Bed(along);
            return adjusted.Match(
                Some: half => along <= 1d ? half.At(along) : -Complex.Conjugate(half.At(2d - along)),
                None: () => at + outward * (Aim.IsSome ? (height - at.Imaginary) / outward.Imaginary : Thickness(along, raised)));
        }

        return Profile.Pointed && Aim.IsNone ? Rounded()
            : (None, Edge, 2d, (joins.Add(1d) + joins.Rev().Map(static join => 2d - join)).Strict());

        (Option<ArcChain>, Func<double, Complex>, double, Seq<double>) Rounded() {
            Complex eave = Edge(1d);
            Complex crown = Profile.Bedding.At(1d);
            Option<ArcChain> crownPair = Profile.Bedding is ProfileLine.Struck { Half.Arcs: [.., var last], TangentEnd.IsNone: true }
                ? ArcChain.Validated([last, new CircularArc(-Complex.Conjugate(last.Center), last.End, last.Sweep)], ArchProfile.Tolerance)
                    .Bind(chain => chain.Offset(height, corner)).ToOption()
                : None;
            Complex center = crownPair.Filter(static chain => int.IsEvenInteger(chain.Arcs.Count))
                .Map(static chain => chain.Arcs[chain.Arcs.Count / 2 - 1].Center).IfNone(crown);
            Complex apex = crownPair.Map(static chain => chain.At(0.5).Point).IfNone(crown + Complex.ImaginaryOne * height);
            CircularArc cap = new(center, eave, ((apex - center) / (eave - center)).Phase);
            return (None, along => along switch {
                <= 1d => Edge(along),
                <= 2d => cap.At(along - 1d),
                <= 3d => -Complex.Conjugate(cap.At(3d - along)),
                _ => Edge(along - 2d),
            }, 4d, (joins + Seq(1d, 2d, 3d) + joins.Rev().Map(static join => 4d - join)).Strict());
        }
    }

    private Option<(double Inner, double Outer)> ResolveCrownCut() {
        double half = Ring.Joint / 2d;
        int leftStone = Ring.Count / 2 - 1;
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
        Seq<double> stops = start.Cons(breaks.Filter(at => start < at && at < end)).Add(end).Strict();
        return stops.Zip(stops.Tail).Bind(pair => {
            double distance = pair.Second - pair.First;
            int divisions = extent > 2d && pair.First is >= 1d and < 3d
                ? 12
                : int.Max(2, (int)double.Ceiling(distance * 72d));
            return toSeq(Generate.LinearSpaced(divisions + 1, pair.First, pair.Second)).Init;
        }).Add(end).Map(point).Strict();
    }

    public Seq<(Seq<Complex> Inner, Seq<Complex> Outer)> StoneOutlines => _stoneOutlines.Value;

    public (Seq<Complex> Inner, Seq<Complex> Outer) StoneOutline(int stone) => StoneOutlines[stone];

    private (Seq<Complex> Inner, Seq<Complex> Outer) OutlineAt(int stone) {
        (double from, double to, double start, double end) = _stoneLimits.Value[stone];
        return (Profile.Line.Sampled(from, to), ExtradosBetween(start, end, Raised(stone)));
    }

    public (double Inner, double Outer) EdgeLengths(int stone) {
        (double from, double to, double start, double end) = _stoneLimits.Value[stone];
        (Option<ArcChain> arcs, Func<double, Complex> at, _, Seq<double> breaks) = Rim(Raised(stone));
        double inside = double.Abs(to - from) * Profile.Line.Length;
        double outside = Aim.IsSome ? Complex.Abs(at(end) - at(start)) :
            arcs.Map(chain => double.Abs(end - start) * chain.Length / 2d)
                .IfNone(() => {
                    Seq<double> stops = start.Cons(breaks.Filter(knot => start < knot && knot < end)).Add(end).Strict();
                    return Enumerable.Sum(stops.Zip(stops.Tail, LengthOfPanel));
                });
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
            return foot.Real < Strokes.Foot.Real ? foot : Strokes.Foot - Ring.Foot;
        }
    }

    public Complex JambAt(double floor) {
        Complex haunch = Haunch;
        return new(floor > haunch.Imaginary ? double.Lerp(Strokes.Foot.Real, haunch.Real, floor / haunch.Imaginary) : haunch.Real, floor);
    }

    public Seq<(double From, double To, double Raised)> RoofParts
        => Middle.Filter(stone => Raised(stone) > 0d).Map(stone => {
            (double from, double to) = Stones[stone];
            return Seq((From: 0d, To: from, Raised: 0d), (From: from, To: to, Raised: Raised(stone)), (From: to, To: 2d, Raised: 0d));
        }).IfNone([(0d, 2d, 0d)]);

    public Seq<Complex> Roof => RoofParts.Bind(part => Extrados(part.From, part.To, part.Raised)).Strict();

    public Seq<Complex> Outline(double floor) {
        Seq<Complex> jamb = floor < 0d ? [JambAt(floor), new(Strokes.Foot.Real, floor)] : [];
        return (Profile.Line.Sampled() + jamb.Rev().Map(static at => -Complex.Conjugate(at)) + Roof.Rev() + jamb + Strokes.Foot).Strict();
    }

    public Seq<Seq<Complex>> Faces => _stoneFaces.Value;

    public Seq<Complex> Face(int stone) => Faces[stone];

    // --- [LOADS]

    public Fin<MasonryRing> Masonry(Option<double> top, CancellationToken token = default)
        => Masonry(top.Map<WallFill>(static height => new WallFill.Uniform(height, 1d)), new Complex(0d, Shape.Rise < 0d ? 1d : -1d), token);

    public Fin<MasonryRing> Masonry(Option<WallFill> wall, Complex gravity, CancellationToken token = default)
        => from projected in Fault.Unless(Complex.Abs(gravity) > ArchProfile.Tolerance && Complex.IsFinite(gravity), ArchReason.GravityOutsideSection, gravity)
           from loaded in Fault.Unless(wall.ForAll(static fill => fill.Valid),
               ArchReason.Degenerate, wall)
           from active in guard<Error>(!token.IsCancellationRequested, static () => Errors.Cancelled).ToFin()
           let rise = Complex.ImaginaryOne * gravity / Complex.Abs(gravity)
           let fill = wall.Filter(_ => rise.Real > ArchProfile.Tolerance)
               .Map(spandrel => WallLoads(rise, spandrel)).IfNone(HashMap<int, Load>())
           from blocks in Faces.Map((face, index) =>
               from ready in guard<Error>(!token.IsCancellationRequested, static () => Errors.Cancelled).ToFin()
               from stone in Load.Region(face, 1d)
               let loads = fill.Find(index).ToSeq().Add(stone)
               select toSeq(loads.OrderBy(load => (Complex.Conjugate(rise) * load.At).Real))
                   .Map(load => load with { Force = -load.Force.Imaginary * gravity }).Strict()).Traverse(identity).As()
           let beds = Beds.Map(Across).Strict()
           let ends = toSeq(Range(0, Ring.Count)).Map(StoneEnds).Strict()
           let left = Option<Joint>.None.Cons(ends.Map(static stone => Some(stone.End)))
           let right = ends.Map(static stone => Some(stone.Start)).Add(None)
           let faces = beds.Zip(left.Zip(right), static (bed, sides) => (sides.First.ToSeq() + sides.Second.ToSeq())
               .Filter(face => face != bed).Distinct().Strict()).Strict()
           from ring in MasonryRing.Validated(beds, blocks, ArchProfile.Tolerance, faces)
           select ring;

    private HashMap<int, Load> WallLoads(Complex rise, WallFill fill) {
        Complex horizontal = Complex.Conjugate(rise);
        Seq<WallPanel> panels = toSeq(StoneOutlines.SelectMany((outline, stone) => {
            Seq<Complex> before = stone > 0 ? [(StoneOutlines[stone - 1].Outer[^1] + outline.Outer[0]) / 2d] : [];
            Seq<Complex> after = stone + 1 < Ring.Count ? [(outline.Outer[^1] + StoneOutlines[stone + 1].Outer[0]) / 2d] : [];
            Seq<Complex> roof = before + outline.Outer + after;
            return roof.Zip(roof.Tail, (first, last) => new WallPanel(stone, horizontal * first, horizontal * last));
        }).Where(static panel => panel.Start.Real < panel.End.Real)).Strict();
        Seq<(double At, Seq<(WallPanel Panel, bool Enter)> Edges)> events = toSeq(panels
            .SelectMany(static panel => new[] { (At: panel.Start.Real, Panel: panel, Enter: true), (At: panel.End.Real, Panel: panel, Enter: false) })
            .GroupBy(static edge => edge.At).OrderBy(static sweep => sweep.Key)
            .Select(static sweep => (sweep.Key, toSeq(sweep.Select(static edge => (edge.Panel, edge.Enter))).Strict()))).Strict();
        Seq<(double At, HashSet<WallPanel> Active)> spans = events
            .Scan((At: 0d, Active: HashSet<WallPanel>()), static (prior, station) => (station.At,
                station.Edges.Fold(prior.Active, static (active, edge) => edge.Enter ? active.Add(edge.Panel) : active.Remove(edge.Panel))))
            .Tail.Strict();
        Seq<WallPanel> roof = spans.Zip(spans.Tail)
            .Bind(pair => TopPanels(pair.First.Active, pair.First.At, pair.Second.At)).Strict();
        Seq<(int Stone, double Volume, Complex Moment)> strips = fill switch {
            WallFill.Uniform uniform => roof.Choose(panel => WallStrip(panel, new WallSurface(
                (panel.Start.Real, uniform.Height, uniform.Depth), (panel.End.Real, uniform.Height, uniform.Depth)))),
            WallFill.Profile profile => ProfileStrips(roof, profile),
        };
        return toHashMap(strips
            .GroupBy(static strip => strip.Stone)
            .Select(group => {
                double volume = group.Sum(static part => part.Volume);
                Complex center = group.Select(static part => part.Moment).Aggregate(static (sum, part) => sum + part) / volume;
                return (group.Key, new Load(rise * center, new Complex(0d, -volume)));
            }));
    }

    private static Seq<(int Stone, double Volume, Complex Moment)> ProfileStrips(Seq<WallPanel> roof, WallFill.Profile profile) {
        Seq<WallSurface> surfaces = profile.Stations.Zip(profile.Stations.Tail, static (start, end) => new WallSurface(start, end)).Strict();
        return roof.Bind(panel => toSeq(surfaces.SkipWhile(surface => surface.End.At <= panel.Start.Real)
            .TakeWhile(surface => surface.Start.At < panel.End.Real)).Choose(surface => WallStrip(panel, surface)));
    }

    private readonly record struct WallSurface((double At, double Height, double Depth) Start, (double At, double Height, double Depth) End) {
        internal (double Height, double Depth) At(double position) {
            double share = (position - Start.At) / (End.At - Start.At);
            return (double.Lerp(Start.Height, End.Height, share), double.Lerp(Start.Depth, End.Depth, share));
        }
    }

    private readonly record struct WallPanel(int Stone, Complex Start, Complex End) {
        public double Height(double at) => double.Lerp(Start.Imaginary, End.Imaginary, (at - Start.Real) / (End.Real - Start.Real));
    }

    private static Seq<WallPanel> TopPanels(HashSet<WallPanel> active, double start, double end) {
        Seq<WallPanel> panels = toSeq(active).Strict();
        Seq<double> cuts = toSeq(panels.SelectMany((first, index) => panels.Skip(index + 1).Choose(second => {
            double low = first.Height(start) - second.Height(start);
            double high = first.Height(end) - second.Height(end);
            return low * high < 0d ? Some(double.Lerp(start, end, low / (low - high))) : None;
        })).Append(start).Append(end).Distinct().Order()).Strict();
        return panels.IsEmpty ? [] : cuts.Zip(cuts.Tail, (first, last) => {
            WallPanel panel = panels.MaxBy(candidate => (candidate.Height(double.Lerp(first, last, 0.5d)), -candidate.Stone));
            return new WallPanel(panel.Stone, new Complex(first, panel.Height(first)), new Complex(last, panel.Height(last)));
        }).Strict();
    }

    private static readonly GaussLegendreRule s_strip = new(0d, 1d, 2);

    private static Option<(int Stone, double Volume, Complex Moment)> WallStrip(WallPanel panel, WallSurface surface) {
        double from = double.Max(panel.Start.Real, surface.Start.At);
        double to = double.Min(panel.End.Real, surface.End.At);
        double h0 = surface.At(from).Height - panel.Height(from);
        double h1 = surface.At(to).Height - panel.Height(to);
        double Crossing() => double.Lerp(from, to, h0 / (h0 - h1));
        return (h0, h1) switch {
            ( <= 0d, <= 0d) => None,
            ( < 0d, > 0d) => Filled(Crossing(), to),
            ( > 0d, < 0d) => Filled(from, Crossing()),
            _ => Filled(from, to),
        };

        Option<(int Stone, double Volume, Complex Moment)> Filled(double start, double end) {
            (double first, Complex a) = Sample(0);
            (double second, Complex b) = Sample(1);
            double volume = first + second;
            return volume is > 0d and < double.PositiveInfinity ? Some((panel.Stone, volume, a + b)) : None;

            (double Volume, Complex Moment) Sample(int sample) {
                double at = double.Lerp(start, end, s_strip.GetAbscissa(sample));
                (double crest, double depth) = surface.At(at);
                double baseHeight = panel.Height(at);
                double weight = (end - start) * (crest - baseHeight) * depth * s_strip.GetWeight(sample);
                return (weight, weight * new Complex(at, double.Lerp(baseHeight, crest, 0.5d)));
            }
        }
    }
}
