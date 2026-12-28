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
internal sealed record RingBed(double Along, Complex At, Complex Outward, bool Left, bool Crown = false);

[Description("Beds on the soffit and the edges they cross. Stations run from 0 at the left foot through 1 at the crown to 2 at the right foot")]
internal sealed class RingLines {
    private sealed record Edge(Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks, double Left = 1d, double Right = 1d);

    private readonly ArchProfile _profile;
    private readonly Option<Complex> _aim;
    private readonly ArcCorner _corner;
    private readonly (Half Left, Half Right) _sides;
    private readonly Complex _axis;
    private readonly Func<double, double> _soffit;
    private readonly ICache<RingDistance, Edge> _edges;

    public RingLines(ArchShape shape, ArchRing ring) {
        (_profile, _aim, _corner) = (shape.Profile, shape.Type.Aim(ring.Slope), ring.Corner);
        ProfileLine line = _profile.Bedding;
        _sides = (new(line, left: true, ring.Level), new(line, left: false, ring.Level));
        Complex sum = line.Normal(1d, left: true) + line.Normal(1d, left: false);
        _axis = Complex.Abs(sum) > ArchProfile.Tolerance ? sum / Complex.Abs(sum) : Complex.ImaginaryOne;
        _soffit = _profile is { Foiled: true, Line.Level: ProfileLine.Struck { Half: var arcs } } ? Foiled(arcs, ring.Count) : identity;
        _edges = new ConcurrentLruBuilder<RingDistance, Edge>().WithCapacity(3 * ring.Orders.Sum(static order => order.Headers) + 3).WithAtomicGetOrAdd().Build();
    }

    private Func<double, double> Foiled(ArcChain arcs, int stones) {
        ICache<double, double> cache = new ConcurrentLruBuilder<double, double>().WithCapacity(int.Max(3, 4 * stones + arcs.Arcs.Count)).WithAtomicGetOrAdd().Build();
        return station => station is 0d or 1d or 2d ? station : cache.GetOrAdd(station, along => {
            RingBed bed = Bed(along);
            Complex Local(Complex at) {
                Complex level = ProfileLine.Inclined(at, -_profile.Line.Slope);
                return bed.Left ? level : -Complex.Conjugate(level);
            }
            Complex origin = Local(bed.At);
            return arcs.NearestCrossing(origin, Local(bed.Outward), origin).Map(hit => bed.Left ? hit.Station : 2d - hit.Station).IfNone(along);
        });
    }

    // --- [BEDS]

    private sealed class Half {
        private readonly ProfileLine _line;
        private readonly bool _left;
        private readonly double _foot;
        private readonly double _rise;
        private readonly double _length;
        private readonly Option<(double Limit, double Tilt, double Run)> _level;

        public Half(ProfileLine line, bool left, double level) {
            (_line, _left) = (line, left);
            _foot = At(0d).Imaginary;
            _rise = At(1d).Imaginary - _foot;
            _length = left ? line.Length : line.TotalLength - line.Length;
            _level = level > 0d && SpringsLevel ? Some(Leveled(level)) : None;
            Length = Packed(1d);
        }

        public double Length { get; }
        public bool SpringsLevel => _rise > ArchProfile.Tolerance && _line.Normal(0d, _left).Imaginary <= ArchProfile.Tolerance;
        public bool LeveledBed => _level.IsSome;
        private Complex At(double share) => _line.Side(share, _left).Point;
        private double Height(double share) => At(share).Imaginary - _foot;
        private double Measured(double share) => share is 1d ? _length : _line.Measured(share, _left);

        public (double Share, double Station) Course(double passed) {
            double limit = Brent.FindRoot(along => Lying(along) - passed, 0d, 1d, ArchProfile.Tolerance);
            return (Height(limit) / _rise, limit);

            double Lying(double along) {
                double height = Height(along);
                return height / (height + (_length - Measured(along)) * Trig.Sinc(Square(along) / double.Pi));
            }
        }

        private (double Limit, double Tilt, double Run) Leveled(double level) {
            double limit = Brent.FindRoot(along => Height(along) - level * _rise, 0d, 1d, ArchProfile.Tolerance);
            return (limit, Square(limit), _length - Measured(limit));
        }

        private double Square(double share) {
            Complex normal = _line.Normal(share, _left);
            return double.Atan2(normal.Imaginary, _left ? -normal.Real : normal.Real);
        }

        public double Lag(double share)
            => _level.Map(level => share <= level.Limit ? Square(share) : level.Tilt * (_length - Measured(share)) / level.Run).IfNone(0d);

        private double Packed(double share) => _level.Match(
            Some: level => {
                double remaining = _length - Measured(share);
                return share <= level.Limit ? Height(share)
                    : Height(level.Limit) + level.Run * Trig.Sinc(level.Tilt / double.Pi)
                        - remaining * Trig.Sinc(remaining / level.Run * level.Tilt / double.Pi);
            },
            None: () => Measured(share));

        public double Passed(double share) => _level.IsNone && _line.Slope is 0d ? share : Packed(share) / Length;

        public double Laid(RingDistance distance, double share)
            => Packed(share) + (distance.Foot + distance.At(share)) / 2d * (Square(share) - Lag(share) - Square(0d) + Lag(0d));
    }

    private Half Side(bool left) => left ? _sides.Left : _sides.Right;

    public RingBed Bed(double along) {
        bool left = along < 1d;
        (Complex at, Complex outward, _) = _profile.Bedding.Bed(along);
        return new(along, at, _aim.Map(aim => (at - aim) / Complex.Abs(at - aim)).IfNone(() => along is 1d ? _axis
            : outward * Complex.FromPolarCoordinates(1d, left ? _sides.Left.Lag(along) : -_sides.Right.Lag(2d - along))), left, along is 1d);
    }

    public Seq<(double Share, double Station)> Levels(double widths)
        => !_sides.Left.SpringsLevel || !_sides.Right.SpringsLevel ? []
            : toSeq(Range(1, int.Max(0, (int)double.Ceiling(widths / 2d) - 1))).Map(course => _sides.Left.Course(2d * course / widths))
                .Filter(static level => level.Share < 1d - ArchProfile.Tolerance).Strict();

    // --- [THICKNESS]

    public double Length => _sides.Left.Length + _sides.Right.Length;
    public double Shortest => double.Min(_sides.Left.Length, _sides.Right.Length);

    public double Reached(double passed)
        => passed is <= 0d or 1d or >= 2d || (_profile.Bedding.Slope is 0d && !Side(passed < 1d).LeveledBed) ? passed
            : Brent.FindRoot(along => Passed(along) - passed, passed < 1d ? 0d : 1d, passed < 1d ? 1d : 2d, ArchProfile.Tolerance);

    public double Passed(double along) => along <= 1d ? _sides.Left.Passed(along) : 2d - _sides.Right.Passed(2d - along);

    public double Joint(double passed, double half)
        => Reached(passed + half / Side(passed < 1d || (passed is 1d && half < 0d)).Length);

    public double Laid(RingDistance distance, double along)
        => Side(along <= 1d).Laid(_aim.IsSome ? RingDistance.Soffit : distance, along <= 1d ? along : 2d - along);

    [Description("Thickness of the stones of an order from foot to foot, and the bed with so much of it before. The last beds under a point fan out from it")]
    public (double Girth, Func<double, RingBed> At) Beds(RingDistance distance) {
        Edge edge = EdgeAt(distance);
        (Complex crown, double apex) = (_profile.Bedding.At(1d), edge.End / 2d);
        (double left, Func<double, RingBed> before) = Counted(left: true);
        (double right, Func<double, RingBed> after) = Counted(left: false);
        double girth = left + right;
        return (girth, laid => laid <= left ? before(laid) : after(girth - laid));

        (double Length, Func<double, RingBed> At) Counted(bool left) {
            double eave = _profile.Pointed && _aim.IsNone && distance != RingDistance.Soffit
                ? Station(distance, new RingBed(1d, crown, _profile.Bedding.Normal(1d, left), left)) : apex;
            double fan = double.Abs(eave - apex) > ArchProfile.Tolerance ? ArcPolygon.Length(Traced(distance, eave, apex, RingSection.Drawn)) : 0d;
            double square = Side(left).Laid(_aim.IsSome ? RingDistance.Soffit : distance, 1d);
            double half = square + fan;
            return (half, laid => laid switch {
                <= ArchProfile.Tolerance => Bed(left ? 0d : 2d),
                _ when half - laid <= ArchProfile.Tolerance => Bed(1d),
                _ when laid <= square => Bed(StationOf(Brent.FindRoot(share => Side(left).Laid(_aim.IsSome ? RingDistance.Soffit : distance, share) - laid, 0d, 1d, ArchProfile.Tolerance))),
                _ => Fanned(edge.At(double.Lerp(eave, apex, (laid - square) / fan)) - crown),
            });

            double StationOf(double share) => left ? share : 2d - share;
            RingBed Fanned(Complex outward) => new(1d, crown, outward / Complex.Abs(outward), left);
        }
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
            { Crown: true } => edge.End / 2d,
            { Along: 0d or 2d } => bed.Along * edge.End / 2d,
            _ when distance == RingDistance.Soffit => _soffit(bed.Along),
            _ => edge.Arcs.Match(Some: chain => Struck(chain), None: () => Drawn()),
        };

        double Struck(ArcChain chain) {
            Complex target = bed.At + bed.Outward * distance.At(bed.Along);
            Option<ParameterSpan> half = (bed.Left ? ParameterSpan.Validated(0d, 0.5d) : ParameterSpan.Validated(0.5d, 1d)).ToOption();
            return (chain.ParametersAt(target).Head || chain.NearestCrossing(bed.At, bed.Outward, target, half).Map(static hit => hit.Station))
                .Map(static parameter => 2d * parameter).IfNone(bed.Along);
        }

        double Drawn() {
            double near = bed.Left ? double.Min(bed.Along / edge.Left, 1d) : edge.End - double.Min((2d - bed.Along) / edge.Right, 1d);
            return bed.Along is not 1d && !Side(bed.Left).LeveledBed ? near
                : Brent.TryFindRoot(at => bed.Outward.Cross(edge.At(at) - bed.At), bed.Left ? 0d : edge.End / 2d,
                    bed.Left ? edge.End / 2d : edge.End, ArchProfile.Tolerance, 100, out double found) ? found : near;
        }
    }

    [Description("Where each face of the crown joint meets the two edges of its stone")]
    public Option<(double Low, double High)> CrownCut(RingDistance low, RingDistance high, RingBed bed, double half) {
        Complex crown = _profile.Bedding.At(1d);
        return _profile.Pointed && _aim.IsNone && half > ArchProfile.Tolerance
            ? from inner in Crossed(low)
              from outer in Crossed(high)
              where _axis.Dot(EdgeAt(high).At(outer) - EdgeAt(low).At(inner)) > ArchProfile.Tolerance
              select (inner, outer)
            : None;

        Option<double> Crossed(RingDistance distance) {
            Edge edge = EdgeAt(distance);
            double start = Station(distance, bed);
            double Apart(double at) => (bed.Left ? 1d : -1d) * _axis.Cross(edge.At(at) - crown) - half;
            return Apart(start) > ArchProfile.Tolerance && Brent.TryFindRoot(Apart, double.Min(start, edge.End / 2d), double.Max(start, edge.End / 2d),
                ArchProfile.Tolerance, 100, out double found) ? Some(found) : None;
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
        ProfileLine line = _profile.Bedding;
        Option<(Func<double, Complex> At, Seq<double> Breaks)> adjusted = TaperedHaunch(distance, corner);
        Seq<double> joins = adjusted.Map(static half => half.Breaks).IfNone(line.Stations);
        Complex crown = line.At(1d);
        bool point = _profile.Pointed && _aim.IsNone;
        double middle = point && distance.Crown > 0d ? 2d : 1d;
        Func<double, Complex> before = EdgeOf(left: true);
        Func<double, Complex> after = EdgeOf(left: false);
        Seq<double> cuts = middle is 2d ? joins.Add(1d) : joins;
        return point && distance.Crown < 0d ? Inset() : new(None, along => along <= middle ? before(along) : after(2d * middle - along),
            2d * middle, (cuts.Add(middle) + cuts.Rev().Map(join => 2d * middle - join)).Strict());

        Edge Inset() {
            double Trim(Func<double, Complex> at)
                => Brent.TryFindRoot(share => _axis.Cross(at(share) - crown), 0d, 1d, ArchProfile.Tolerance, 100, out double found) ? found : 1d;

            double[] Gap(double[] shares) {
                Complex delta = before(double.Clamp(shares[0], 0d, 1d)) - after(double.Clamp(shares[1], 0d, 1d));
                return [delta.Real, delta.Imaginary];
            }

            double[] start = [Trim(before), Trim(after)];
            double[] meeting = Broyden.TryFindRoot(Gap, start, ArchProfile.Tolerance, 100, out double[] match) && match is [> 0d and <= 1d, > 0d and <= 1d] ? match : start;
            (double left, double right) = (meeting[0], meeting[1]);
            return new(None, along => along <= 1d ? before(along * left) : after((2d - along) * right), 2d,
                (joins.Filter(at => at < left).Map(at => at / left).Add(1d) + joins.Rev().Filter(at => at < right).Map(at => 2d - at / right)).Strict(), left, right);
        }

        Func<double, Complex> EdgeOf(bool left) {
            Complex SideAt(double share) => adjusted.Match(Some: half => left ? half.At(share) : -Complex.Conjugate(half.At(share)), None: () => {
                (Complex at, Complex outward, _) = line.Side(share, left);
                return _aim.Match(
                    Some: aim => at + (at - aim) * ((distance.Crown - at.Imaginary + line.Slope * at.Real) / (at.Imaginary - aim.Imaginary - line.Slope * at.Real)),
                    None: () => at + outward * distance.At(share));
            });
            return point && distance.Crown > 0d ? Capped() : SideAt;

            Func<double, Complex> Capped() {
                Complex eave = SideAt(1d);
                Option<ArcChain> pair = line is ProfileLine.Struck { Half.Arcs: [.., var last] }
                    ? ArcChain.Validated([last], ArchProfile.Tolerance).Bind(static side => side.Symmetric(Complex.Zero, Complex.ImaginaryOne))
                        .Bind(chain => chain.Offset(distance.Crown, corner)).ToOption()
                    : None;
                bool extend = line.Slope is not 0d && corner != ArcCorner.Round && (corner == ArcCorner.Extended || line.Level.Arcs is [.., { Sweep: <= 0d }]);
                double reach = _axis.Dot(line.Normal(1d, left));
                Complex tip = crown + _axis * (extend && reach > ArchProfile.Tolerance ? distance.Crown / reach : distance.Crown);
                Complex apex = pair.Map(static chain => chain.Locate(0.5).Point).IfNone(tip);
                Complex center = pair.Filter(static chain => int.IsEvenInteger(chain.Arcs.Count)).Map(chain => chain.Arcs[chain.Arcs.Count / 2 - (left ? 1 : 0)].Center).IfNone(crown);
                CircularArc cap = extend || Complex.IsInfinity(center) ? CircularArc.Between(eave, apex) : new(center, eave, ((apex - center) / (eave - center)).Phase);
                return along => along <= 1d ? SideAt(along) : cap.At(along - 1d);
            }
        }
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
