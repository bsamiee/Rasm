using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RingDistance(double Crown, double Foot) {
    public static RingDistance Soffit { get; } = new(0d, 0d);

    public double At(double along) => double.Lerp(Crown, Foot, double.Abs(1d - along));
    public RingDistance Raised(double by) => new(Crown + by, Foot + by);
}

internal sealed record RingBed(double Along, Complex At, Complex Outward, bool Left, bool Crown = false);

internal sealed class RingLines {
    private sealed record Edge(Option<ArcChain> Arcs, Func<double, Complex> At, double End, Seq<double> Breaks, double Left = 1d, double Right = 1d);

    private sealed record Half(double Length, bool SpringsLevel, bool LeveledBed,
        Func<double, (double Share, double Station)> Course, Func<double, double> Lag, Func<double, double> Passed, Func<RingDistance, double, double> Laid) {
        public static Half Of(ProfileLine line, bool left, double level) {
            (Complex spring, Complex normal, _) = line.Side(0d, left);
            double rise = Height(1d);
            double length = left ? line.Length : line.TotalLength - line.Length;
            bool springs = rise > ArchProfile.Tolerance && normal.Imaginary <= ArchProfile.Tolerance;
            bool leveled = level > 0d && springs;
            double limit = leveled ? Brent.FindRoot(share => Height(share) - level * rise, 0d, 1d, ArchProfile.Tolerance) : 0d;
            double initial = Square(0d);
            double tilt = leveled ? Square(limit) : 0d;
            double run = length - Measured(limit);
            double total = leveled ? Height(limit) + run * Trig.Sinc(tilt / double.Pi) : length;
            double packed = Packed(1d);
            return new(packed, springs, leveled, Course, Lag, share => !leveled && line.Slope is 0d ? share : Packed(share) / packed,
                (distance, share) => Packed(share) + (distance.Foot + distance.At(share)) / 2d * (Square(share) - Lag(share) - initial + (leveled ? initial : 0d)));

            (double Share, double Station) Course(double passed) {
                double at = Brent.FindRoot(share => Lying(share) - passed, 0d, 1d, ArchProfile.Tolerance);
                return (Height(at) / rise, at);
            }

            double Lying(double share) {
                double height = Height(share);
                return height / (height + (length - Measured(share)) * Trig.Sinc(Square(share) / double.Pi));
            }

            double Packed(double share) {
                double measured = Measured(share);
                double remaining = length - measured;
                return !leveled ? measured : share <= limit ? Height(share) : total - remaining * Trig.Sinc(remaining / run * tilt / double.Pi);
            }

            double Square(double share) {
                Complex outward = share is 0d ? normal : line.Normal(share, left);
                return double.Atan2(outward.Imaginary, left ? -outward.Real : outward.Real);
            }

            double Lag(double share) => !leveled ? 0d : share <= limit ? Square(share) : tilt * (length - Measured(share)) / run;
            double Height(double share) => line.Side(share, left).Point.Imaginary - spring.Imaginary;
            double Measured(double share) => share is 1d ? length : line.Measured(share, left);
        }
    }

    private readonly ArchProfile _profile;
    private readonly Option<Complex> _aim;
    private readonly ArcCorner _corner;
    private readonly (Half Left, Half Right) _sides;
    private readonly Complex _axis;
    private readonly Func<double, double> _soffit;
    private readonly ICache<RingDistance, Edge> _edges;

    public RingLines(ArchProfile profile, Option<Complex> aim, ArchRing ring) {
        (_profile, _aim, _corner) = (profile, aim, ring.Corner);
        ProfileLine line = _profile.Bedding;
        _sides = (Half.Of(line, left: true, ring.Level), Half.Of(line, left: false, ring.Level));
        Complex sum = line.Normal(1d, left: true) + line.Normal(1d, left: false);
        _axis = Complex.Abs(sum) > ArchProfile.Tolerance ? sum / Complex.Abs(sum) : Complex.ImaginaryOne;
        _soffit = _profile is { Foiled: true, Line.Level: ProfileLine.Struck { Half: var arcs } } ? Foiled(arcs, ring.Count) : identity;
        _edges = new ConcurrentLruBuilder<RingDistance, Edge>().WithCapacity(3 * ring.Orders.Sum(static order => order.Headers) + 3).WithAtomicGetOrAdd().Build();
    }

    public double Length => _sides.Left.Length + _sides.Right.Length;
    public double Shortest => double.Min(_sides.Left.Length, _sides.Right.Length);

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

    private Half Side(bool left) => left ? _sides.Left : _sides.Right;

    // --- [BEDS]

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

    public double Reached(double passed)
        => passed is <= 0d or 1d or >= 2d || (_profile.Bedding.Slope is 0d && !Side(passed < 1d).LeveledBed) ? passed
            : Brent.FindRoot(along => Passed(along) - passed, passed < 1d ? 0d : 1d, passed < 1d ? 1d : 2d, ArchProfile.Tolerance);

    public double Passed(double along) => along <= 1d ? _sides.Left.Passed(along) : 2d - _sides.Right.Passed(2d - along);

    public double Joint(double passed, double half)
        => Reached(passed + half / Side(passed < 1d || (passed is 1d && half < 0d)).Length);

    public double Laid(RingDistance distance, double along)
        => Side(along <= 1d).Laid(_aim.IsSome ? RingDistance.Soffit : distance, along <= 1d ? along : 2d - along);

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
            double Along(double share) => Side(left).Laid(_aim.IsSome ? RingDistance.Soffit : distance, share);
            double square = Along(1d);
            double half = square + fan;
            return (half, laid => laid switch {
                <= ArchProfile.Tolerance => Bed(left ? 0d : 2d),
                _ when half - laid <= ArchProfile.Tolerance => Bed(1d),
                _ when laid <= square => Bed(StationOf(Brent.FindRoot(share => Along(share) - laid, 0d, 1d, ArchProfile.Tolerance))),
                _ => Fanned(edge.At(double.Lerp(eave, apex, (laid - square) / fan)) - crown),
            });

            double StationOf(double share) => left ? share : 2d - share;
            RingBed Fanned(Complex outward) => new(1d, crown, outward / Complex.Abs(outward), left);
        }
    }

    // --- [EDGES]

    public Joint Across(RingDistance low, RingDistance high, double along) {
        RingBed bed = Bed(along);
        return new(At(low, bed), At(high, bed));
    }

    public Complex At(RingDistance distance, RingBed bed) => EdgeAt(distance).At(Station(distance, bed));

    public Seq<ArcVertex> Traced(RingDistance distance, double from, double to, double tolerance) {
        Edge edge = EdgeAt(distance);
        return ArcPolygon.Traced(edge.At, ProfileLine.Broken(from, to, edge.Breaks), tolerance);
    }

    public double Station(RingDistance distance, RingBed bed) {
        Edge edge = EdgeAt(distance);
        return bed switch {
            { Crown: true } => edge.End / 2d,
            { Along: 0d or 2d } => bed.Along * edge.End / 2d,
            _ when distance == RingDistance.Soffit => _soffit(bed.Along),
            _ => edge.Arcs.Match(Some: Struck, None: Drawn),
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
        return distance == RingDistance.Soffit ? new Edge(None, _profile.Line.At, 2d, _profile.Line.Breaks)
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
        Option<ArcChain> pair = middle is 2d && line is ProfileLine.Struck { Half.Arcs: [.., var last] }
            ? ArcChain.Validated([last], ArchProfile.Tolerance).Bind(static side => side.Symmetric(Complex.Zero, Complex.ImaginaryOne))
                .Bind(chain => chain.Offset(distance.Crown, corner)).ToOption()
            : None;
        bool extend = line.Slope is not 0d && corner != ArcCorner.Round && (corner == ArcCorner.Extended || line.Level.Arcs is [.., { Sweep: <= 0d }]);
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
            return middle is 2d ? Capped() : SideAt;

            Func<double, Complex> Capped() {
                Complex eave = SideAt(1d);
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
