using System.ComponentModel;
using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How far an edge runs from the soffit, square to it, at the crown and at the foot")]
internal sealed record RingDistance(double Crown, double Foot) {
    public static RingDistance Soffit { get; } = new(0d, 0d);

    public double At(double along) => double.Lerp(Crown, Foot, double.Abs(1d - along));

    public RingDistance Raised(double by) => new(Crown + by, Foot + by);
}

[Description("A bed from its place on the soffit, the crown for all that fan out from a point")]
internal sealed record RingBed(double Along, Complex At, Complex Outward) {
    public bool Left => Along < 1d || (Along is 1d && Outward.Real < 0d);

    public RingBed Mirrored() => new(2d - Along, -Complex.Conjugate(At), -Complex.Conjugate(Outward));
}

[Description("The lines a ring is cut along, its beds and its edges at any distance from the soffit. Stations run along the soffit, 0 at the left foot, 1 at the crown and 2 at the right foot")]
internal sealed class RingLines {
    private sealed record Edge(Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks);

    private readonly ArchProfile _profile;
    private readonly Option<Complex> _aim;
    private readonly ArcCorner _corner;
    private readonly Option<(double Limit, double Tilt)> _level;
    private readonly Func<double, double> _soffit;
    private readonly ICache<RingDistance, Edge> _edges;

    public RingLines(ArchShape shape, ArchRing ring) {
        (_profile, _aim, _corner) = (shape.Profile, shape.Type.Aim(ring.Slope), ring.Corner);
        _level = ring.Level > 0d && SpringsLevel ? Some(Leveled(ring.Level)) : None;
        _soffit = _profile is { Foiled: true, Line: ProfileLine.Struck { Half: var arcs } } ? Foiled(arcs, ring.Count) : identity;
        _edges = new ConcurrentLruBuilder<RingDistance, Edge>().WithCapacity(3 * ring.Orders.Sum(static order => order.Headers) + 3).WithAtomicGetOrAdd().Build();
    }

    private Func<double, double> Foiled(ArcChain arcs, int stones) {
        ICache<double, double> cache = new ConcurrentLruBuilder<double, double>().WithCapacity(int.Max(3, 4 * stones + arcs.Arcs.Count)).WithAtomicGetOrAdd().Build();
        return station => station is 0d or 1d or 2d ? station : cache.GetOrAdd(station, along => {
            RingBed bed = Bed(double.Min(along, 2d - along));
            double nearest = arcs.NearestCrossing(bed.At, bed.Outward, bed.At).Map(static hit => hit.Station).IfNone(bed.Along);
            return along > 1d ? 2d - nearest : nearest;
        });
    }

    // --- [BEDS]

    public RingBed Bed(double along) {
        (Complex at, Complex outward, _) = _profile.Bedding.Bed(along);
        return new(along, at, along is 1d ? Complex.ImaginaryOne
            : _aim.Map(aim => (at - aim) / Complex.Abs(at - aim)).IfNone(() => outward * Complex.FromPolarCoordinates(1d, along < 1d ? Lag(along) : -Lag(2d - along))));
    }

    private bool SpringsLevel => _profile.Bedding.Outward(0d).Imaginary <= ArchProfile.Tolerance;

    [Description("Shares of the rise up to which whole courses can lie level in a ring so many stones wide, from the first course up, each with its station. None on an arch that springs from a sloped bed")]
    public Seq<(double Share, double Station)> Levels(double widths) {
        return !SpringsLevel ? [] : toSeq(Range(1, int.Max(0, (int)double.Ceiling(widths / 2d) - 1))).Map(course => {
            double limit = Brent.FindRoot(along => Lying(along) - 2d * course / widths, 0d, 1d, ArchProfile.Tolerance);
            return (Share: _profile.Bedding.At(limit).Imaginary / _profile.Bedding.At(1d).Imaginary, Station: limit);
        }).Filter(static level => level.Share < 1d - ArchProfile.Tolerance).Strict();

        double Lying(double limit) {
            double height = _profile.Bedding.At(limit).Imaginary;
            return height / (height + _profile.Bedding.Length * (1d - limit) * Trig.Sinc(Square(limit) / double.Pi));
        }
    }

    private (double Limit, double Tilt) Leveled(double level) {
        double limit = Brent.FindRoot(along => _profile.Bedding.At(along).Imaginary - level * _profile.Bedding.At(1d).Imaginary, 0d, 1d, ArchProfile.Tolerance);
        return (limit, Square(limit));
    }

    [Description("Tilt out of level of a line square to the soffit of the left half")]
    private double Square(double along) => (-Complex.Conjugate(_profile.Bedding.Outward(along))).Phase;

    [Description("How much less a bed tilts than that line")]
    private double Lag(double along)
        => _level.Map(level => along <= level.Limit ? Square(along) : level.Tilt * (1d - along) / (1d - level.Limit)).IfNone(0d);

    // --- [THICKNESS]

    [Description("Thickness of the stones on the soffit from foot to foot, which is its length where every bed is square to it")]
    public double Length => 2d * Packed(1d);

    private double Packed(double along) => _level.Match(
        Some: level => {
            double left = (1d - along) / (1d - level.Limit);
            return along <= level.Limit ? _profile.Bedding.At(along).Imaginary
                : _profile.Bedding.At(level.Limit).Imaginary + _profile.Bedding.Length * (1d - level.Limit)
                    * (Trig.Sinc(level.Tilt / double.Pi) - left * Trig.Sinc(left * level.Tilt / double.Pi));
        },
        None: () => along * _profile.Bedding.Length);

    [Description("Station with that share of the stones of a half before it, 1 for the crown and 2 for the right foot, and the way back")]
    public double Reached(double passed)
        => _level.IsNone || passed is <= 0d or 1d or >= 2d ? passed : Brent.FindRoot(along => Passed(along) - passed, 0d, 2d, ArchProfile.Tolerance);

    public double Passed(double along) => _level.IsNone ? along : along <= 1d ? Packed(along) / Packed(1d) : 2d - Passed(2d - along);

    [Description("Thickness of the stones of an order from the left foot to a bed of the left half, at that distance from the soffit")]
    public double Laid(RingDistance distance, double along)
        => Packed(along) + (_aim.IsSome ? 0d : (distance.Foot + distance.At(along)) / 2d * (Square(along) - Lag(along) - Square(0d) + Lag(0d)));

    [Description("Thickness of the stones of an order from foot to foot, and the bed with so much of it before. The last beds under a point fan out from it")]
    public (double Girth, Func<double, RingBed> At) Beds(RingDistance distance) {
        Edge edge = EdgeAt(distance);
        (Complex crown, double apex) = (_profile.Bedding.At(1d), edge.End / 2d);
        double eave = _profile.Pointed && _aim.IsNone && distance != RingDistance.Soffit ? Station(distance, new RingBed(1d, crown, _profile.Bedding.Outward(1d))) : apex;
        double fan = eave < apex ? ArcPolygon.Length(Traced(distance, eave, apex, RingSection.Drawn)) : 0d;
        double square = Laid(distance, 1d);
        double half = square + fan;
        return (2d * half, laid => laid <= half ? Counted(laid) : Counted(2d * half - laid).Mirrored());

        RingBed Counted(double laid) => laid switch {
            <= ArchProfile.Tolerance => Bed(0d),
            _ when half - laid <= ArchProfile.Tolerance => Bed(1d),
            _ when laid <= square => Bed(Brent.FindRoot(along => Laid(distance, along) - laid, 0d, 1d, ArchProfile.Tolerance)),
            _ => Fanned(edge.At(double.Lerp(eave, apex, (laid - square) / fan)) - crown),
        };

        RingBed Fanned(Complex outward) => new(1d, crown, outward / Complex.Abs(outward));
    }

    // --- [EDGES]

    public Complex At(RingDistance distance, RingBed bed) => EdgeAt(distance).At(Station(distance, bed));

    [Description("The edge between two of its own stations as sides that follow it to the tolerance")]
    public Seq<ArcVertex> Traced(RingDistance distance, double from, double to, double tolerance) {
        Edge edge = EdgeAt(distance);
        return ArcPolygon.Traced(edge.At, ProfileLine.Broken(from, to, edge.Breaks), tolerance);
    }

    [Description("Where a bed meets an edge, as a station of that edge")]
    public double Station(RingDistance distance, RingBed bed) {
        Edge edge = EdgeAt(distance);
        return bed switch {
            { Along: 1d, Outward.Real: 0d } => edge.End / 2d,
            { Along: 0d or 2d } when _level.IsNone => bed.Along * edge.End / 2d,
            _ when distance == RingDistance.Soffit => _soffit(bed.Along),
            _ => edge.Arcs.Match(Some: chain => Struck(chain), None: () => Drawn()),
        };

        double Struck(ArcChain chain) {
            Complex target = bed.At + bed.Outward * distance.At(bed.Along);
            Option<ParameterSpan> half = (bed.Left ? ParameterSpan.Validated(0d, 0.5d) : ParameterSpan.Validated(0.5d, 1d)).ToOption();
            return (chain.ParametersAt(target).Head || chain.NearestCrossing(bed.At, bed.Outward, target, half).Map(static hit => hit.Station))
                .Map(static parameter => 2d * parameter).IfNone(bed.Along);
        }

        double Drawn() => bed.Along is not 1d && _level.IsNone ? bed.Left ? bed.Along : edge.End - (2d - bed.Along)
            : bed.Left ? Crossed(bed) : edge.End - Crossed(bed.Mirrored());

        double Crossed(RingBed left)
            => Brent.TryFindRoot(at => left.Outward.Cross(edge.At(at) - left.At), 0d, edge.End / 2d, ArchProfile.Tolerance, 100, out double found) ? found : left.Along;
    }

    [Description("Where the plumb joint over a point cuts two edges of the stone before it and of the one after it, none where that stone ends short of it")]
    public Option<((double Low, double High) Before, (double Low, double High) After)> CrownCut(RingDistance low, RingDistance high, RingBed bed, double half) {
        return _profile.Pointed && _aim.IsNone && half > ArchProfile.Tolerance
            ? Plumb(low).Bind(inner => Plumb(high)
                .Filter(outer => EdgeAt(high).At(outer).Imaginary > EdgeAt(low).At(inner).Imaginary + ArchProfile.Tolerance)
                .Map(outer => ((inner, outer), (EdgeAt(low).End - inner, EdgeAt(high).End - outer))))
            : None;

        Option<double> Plumb(RingDistance distance) {
            Edge edge = EdgeAt(distance);
            double start = Station(distance, bed);
            return edge.At(start).Real < -half - ArchProfile.Tolerance
                && Brent.TryFindRoot(at => edge.At(at).Real + half, start, edge.End / 2d, ArchProfile.Tolerance, 100, out double found) ? Some(found) : None;
        }
    }

    private Edge EdgeAt(RingDistance distance) => _edges.GetOrAdd(distance, Offset);

    private Edge Offset(RingDistance distance) {
        double height = distance.Crown;
        ArcCorner corner = _corner == ArcCorner.Extended && _profile.Pointed && _profile.Arcs is [.., { Sweep: > 0d } hollow]
            && hollow.Radius - height < double.Abs(hollow.Center.Real) ? ArcCorner.ByCurvature : _corner;
        Option<ArcChain> exact = _profile.Bedding is ProfileLine.Struck struck && _aim.IsNone && distance.Crown == distance.Foot && distance != RingDistance.Soffit
            ? struck.Whole.Bind(chain => chain.Offset(height, corner).ToOption() || chain.Offset(height, ArcCorner.ByCurvature).ToOption())
            : None;
        return distance == RingDistance.Soffit ? new Edge(None, _profile.Line.At, 2d, _profile.Line.Stations.Add(1d) + _profile.Line.Stations.Map(static station => 2d - station))
            : exact.Match(
                Some: chain => new Edge(Some(chain), along => chain.Locate(along / 2d).Point, 2d,
                    toSeq(chain.Stations.Init.Map(static at => 2d * at).Filter(static at => double.Abs(at - 1d) > ArchProfile.Tolerance).Add(1d).Order()).Strict()),
                None: () => Followed(distance, corner));
    }

    private Edge Followed(RingDistance distance, ArcCorner corner) {
        Option<(Func<double, Complex> At, Seq<double> Breaks)> adjusted = TaperedHaunch(distance, corner);
        Seq<double> joins = adjusted.Map(static half => half.Breaks).IfNone(_profile.Bedding.Stations);
        return _profile.Pointed && _aim.IsNone ? Capped() : Reflected(1d, Side, joins);

        Complex Side(double along) => adjusted.Match(Some: half => half.At(along), None: () => {
            (Complex at, Complex outward, _) = _profile.Bedding.Bed(along);
            return _aim.Match(
                Some: aim => at + (at - aim) * ((distance.Crown - at.Imaginary) / (at - aim).Imaginary),
                None: () => at + outward * distance.At(along));
        });

        Edge Capped() {
            Complex eave = Side(1d);
            Complex crown = _profile.Bedding.At(1d);
            Option<ArcChain> pair = _profile.Bedding is ProfileLine.Struck { Half.Arcs: [.., var last] }
                ? ArcChain.Validated([last], ArchProfile.Tolerance).Bind(static side => side.Symmetric(Complex.Zero, Complex.ImaginaryOne))
                    .Bind(chain => chain.Offset(distance.Crown, corner)).ToOption()
                : None;
            Complex apex = pair.Map(static chain => chain.Locate(0.5).Point).IfNone(crown + Complex.ImaginaryOne * distance.Crown);
            Complex center = pair.Filter(static chain => int.IsEvenInteger(chain.Arcs.Count)).Map(static chain => chain.Arcs[chain.Arcs.Count / 2 - 1].Center).IfNone(crown);
            CircularArc cap = Complex.IsInfinity(center) ? CircularArc.Between(eave, apex) : new(center, eave, ((apex - center) / (eave - center)).Phase);
            return Reflected(2d, along => along <= 1d ? Side(along) : cap.At(along - 1d), joins.Add(1d));
        }

        static Edge Reflected(double crown, Func<double, Complex> half, Seq<double> breaks)
            => new(None, along => along <= crown ? half(along) : -Complex.Conjugate(half(2d * crown - along)),
                2d * crown, (breaks.Add(crown) + breaks.Rev().Map(join => 2d * crown - join)).Strict());
    }

    private Option<(Func<double, Complex> At, Seq<double> Breaks)> TaperedHaunch(RingDistance distance, ArcCorner corner)
        => _profile.Bedding is ProfileLine.Struck { Half: { Arcs: [var before, var after] } half, Stations: [var station] }
            && Complex.Abs(before.Tangent(1d) - after.Tangent(0d)) > ArchProfile.Tolerance
            ? (half.Offset(distance.At(station), corner).ToOption() ||
                half.Offset(distance.At(station), ArcCorner.ByCurvature).ToOption()).Map<(Func<double, Complex>, Seq<double>)>(chain => {
                    double atTurn = distance.At(station);
                    double blend = chain.Arcs.Count is 3 ? chain.Arcs[1].Length / (2d * chain.Length) : 0d;
                    double low = station * (1d - blend);
                    double high = station + (1d - station) * blend;
                    Complex Shift(CircularArc arc, double t, double along) => arc.At(t) + arc.Normal(t) * (distance.At(along) - atTurn);
                    Complex At(double at) => at <= low ? Shift(chain.Arcs[0], at / low, station * (at / low))
                        : at < high ? chain.Arcs[1].At((at - low) / (high - low))
                        : Shift(chain.Arcs[^1], (at - high) / (1d - high), double.Lerp(station, 1d, (at - high) / (1d - high)));
                    return (At, blend > 0d ? Seq(low, high) : Seq(station));
                })
            : None;
}
