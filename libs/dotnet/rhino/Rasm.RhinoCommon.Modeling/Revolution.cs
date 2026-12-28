using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union GeometricPrimitive(Rectangle3d, Box, Sphere, Cylinder, Cone, TruncatedCone, Torus, Revolution) {
    internal IO<T> Made<T>(Func<Rectangle3d, IO<T>> flat, Func<Box, IO<T>> box, Func<Revolution, IO<T>> round)
        => this switch {
            Rectangle3d { IsValid: true, X.IsSingleton: false, Y.IsSingleton: false } rectangle =>
                flat(new Rectangle3d(rectangle.Plane, Rising(rectangle.X), Rising(rectangle.Y))),
            Box { IsValid: true } solid => box(solid),
            Sphere sphere => round(new(sphere)),
            Cylinder cylinder => round(new(cylinder)),
            Cone cone => round(new(cone)),
            TruncatedCone cone => round(new(cone)),
            Torus torus => round(new(torus)),
            Revolution revolution => round(revolution),
            Rectangle3d or Box => IO.fail<T>(Fault.Of(RhinoReason.Invalid, Value)),
            null => IO.fail<T>(Fault.Of(RhinoReason.Missing, nameof(GeometricPrimitive))),
        };

    private static Interval Rising(Interval side) => new(side.Min, side.Max);
}

public sealed record TruncatedCone(Plane Plane, double Height, double BottomRadius, double TopRadius);

public readonly union RoundPrimitive(Sphere, Cylinder, Cone, TruncatedCone, Torus);

public sealed record Revolution(RoundPrimitive Primitive) {
    public Interval Angles { get; init; } = new(0d, double.Tau);

    public Option<Interval> ProfileAngles { get; init; }

    public Interval Wall { get; init; }

    internal bool IsEntire => this == new Revolution(Primitive);

    internal Fin<Option<(Sphere Sphere, T Cover)>> Covered<T>(Option<T> cover) where T : notnull
        => (Primitive, cover.ToSeq()) switch {
            (Sphere sphere, [var held, ..]) => Fault.Unless(IsEntire, RhinoReason.Unsupported, (held, this)).Map(_ => Some((sphere, held))),
            _ => Option<(Sphere Sphere, T Cover)>.None,
        };

    internal Fin<RevolvedRegion> Region(bool bottom, bool top)
        => from turned in Fault.Unless(Angles.IsValid && Angles.Length is > 0d and <= double.Tau + RhinoMath.SqrtEpsilon, RhinoReason.OutOfRange, Angles)
           from walled in Fault.Unless(Wall.IsValid && !Wall.IsDecreasing, RhinoReason.OutOfRange, Wall)
           from region in (Primitive, ProfileAngles.ToSeq()) switch {
               (Cylinder cylinder, []) => Between(cylinder.BasePlane, (cylinder.Radius, cylinder.Height1), (cylinder.Radius, cylinder.Height2), (bottom, top)),
               (Cone cone, []) => Between(cone.Plane, (cone.Radius, cone.Height), (0d, 0d), (bottom, top)),
               (TruncatedCone cone, []) => Between(cone.Plane, (cone.BottomRadius, 0d), (cone.TopRadius, cone.Height), (bottom, top)),
               (Sphere sphere, _) => Arced(sphere.EquatorialPlane, 0d, sphere.Radius, ProfileAngles.IfNone(new Interval(-double.Pi / 2d, double.Pi / 2d)), (bottom, top)),
               (Torus torus, _) => Arced(torus.Plane, torus.MajorRadius, torus.MinorRadius, ProfileAngles.IfNone(new Interval(0d, double.Tau)), (false, false)),
               (Cylinder or Cone or TruncatedCone, _) => Fault.Of(RhinoReason.Unsupported, (nameof(ProfileAngles), Primitive.Value)),
               (null, _) => Fault.Of(RhinoReason.Missing, nameof(RoundPrimitive)),
           }
           select region;

    private Fin<RevolvedRegion> Between(Plane frame, (double Radius, double Height) bottom, (double Radius, double Height) top, (bool Bottom, bool Top) caps) {
        bool rising = bottom.Height < top.Height;
        ((double Radius, double Height) low, (double Radius, double Height) high) = rising ? (bottom, top) : (top, bottom);
        double slant = double.Hypot(high.Radius - low.Radius, high.Height - low.Height) / (high.Height - low.Height);
        return Offset(frame, low.Radius >= 0d && high.Radius >= 0d && double.IsFinite(slant),
            by => new Profile.Straight(new(low.Radius + slant * by, low.Height), new(high.Radius + slant * by, high.Height)),
            rising ? caps : (caps.Top, caps.Bottom));
    }

    private Fin<RevolvedRegion> Arced(Plane frame, double distance, double radius, Interval angles, (bool Bottom, bool Top) caps)
        => Offset(frame,
            radius > 0d && double.IsFinite(distance + radius) && angles.IsValid && angles.Length is > 0d and <= double.Tau + RhinoMath.SqrtEpsilon
                && (distance is 0d ? double.Max(-angles.T0, angles.T1) <= double.Pi / 2d + RhinoMath.SqrtEpsilon : distance > radius + Wall.T1),
            by => new Profile.Round(new(distance, 0d), double.Max(0d, radius + by), angles), caps);

    private Fin<RevolvedRegion> Offset(Plane frame, bool valid, Func<double, Profile> profile, (bool Start, bool End) caps)
        => from sound in Fault.Unless(frame.IsValid && valid, RhinoReason.Invalid, this)
           let outer = profile(Wall.T1)
           from present in Fault.Unless(outer.HasArea, RhinoReason.OutOfRange, this)
           select new RevolvedRegion(frame, Angles, outer, Conversions.Present(!Wall.IsSingleton, profile(Wall.T0)), caps);
}

internal closed record Profile {
    internal sealed record Straight(Point2d From, Point2d To) : Profile;

    internal sealed record Round(Point2d Center, double Radius, Interval Angles) : Profile;

    internal bool IsLoop => this is Round round && RevolvedRegion.Closes(round.Angles);

    internal bool HasArea => Length > 0d && Reach > RhinoMath.ZeroTolerance;

    internal double Turn => this switch { Straight => 0d, Round round => round.Angles.Length };

    internal double Length => this switch { Straight line => line.From.DistanceTo(line.To), Round round => round.Radius * round.Angles.Length };

    internal double Reach => this switch { Straight line => double.Max(line.From.X, line.To.X), Round round => round.Center.X + round.Radius };

    internal Option<double> Crossing
        => this is Straight { From.X: var start, To.X: var end } && start < 0d != end < 0d ? Some(start / (start - end)) : None;

    internal (double Start, double End) Extent
        => (this, Crossing.ToSeq()) switch {
            (Straight { From.X: < 0d }, [var at, ..]) => (at, 1d),
            (Straight, [var at, ..]) => (0d, at),
            (Straight or Round, _) => (0d, 1d),
        };

    internal Point2d At(double share) {
        Point2d at = this switch {
            Straight { From: var start, To: var end } => new Point2d(double.Lerp(start.X, end.X, share), double.Lerp(start.Y, end.Y, share)),
            Round round => round.Center + round.Radius * Direction(round.Angles.ParameterAt(IsLoop && share is 1d ? 0d : share)),
        };
        return new Point2d(at.X > RhinoMath.ZeroTolerance ? at.X : 0d, at.Y);
    }

    internal Vector2d Normal(double share)
        => this switch {
            Straight { From: var start, To: var end } => new Vector2d(end.Y - start.Y, start.X - end.X) / Length,
            Round round => Direction(round.Angles.ParameterAt(share)),
        };

    internal Curve Drawn(Plane section, (double Start, double End) part) {
        (Point2d start, Point2d end) = (At(part.Start), At(part.End));
        return this switch {
            Straight => new LineCurve(section.PointAt(start.X, start.Y), section.PointAt(end.X, end.Y)),
            Round { Center: var center, Radius: var radius, Angles: var angles } => new ArcCurve(new Arc(
                new Circle(new Plane(section.PointAt(center.X, center.Y), section.XAxis, section.YAxis), radius),
                new Interval(angles.ParameterAt(part.Start), angles.ParameterAt(part.End)))),
        };
    }

    private static Vector2d Direction(double angle) {
        (double sin, double cos) = double.SinCos(angle);
        return new Vector2d(cos, sin);
    }
}

internal sealed record RevolvedRegion(Plane Frame, Interval Angles, Profile Outer, Option<Profile> Inner, (bool Start, bool End) Caps) {
    internal bool IsWhole => Closes(Angles);

    internal bool HasCavity => IsWhole && Inner.Exists(static inner => inner.HasArea) && Rims.IsEmpty;

    internal double Thickness => Inner.IsSome ? double.Max(Across(0d).Length, Across(1d).Length) : 0d;

    internal Seq<(Profile Edge, bool Flipped, bool IsRim)> Sides
        => ((Edge: Outer, Flipped: false, IsRim: false).Cons(Inner.Filter(static inner => inner.HasArea).ToSeq().Map(static inner => (Edge: inner, Flipped: true, IsRim: false)))
            + Rims.Filter(static rim => !rim.IsDisc).Map(static rim => (rim.Edge, rim.Flipped, IsRim: true))).Strict();

    internal Seq<(Profile Edge, bool Flipped, bool IsDisc)> Rims
        => Outer.IsLoop ? [] : Seq((At: 0d, Capped: Caps.Start), (At: 1d, Capped: Caps.End))
            .Filter(end => Inner.IsSome || (IsWhole && end.Capped))
            .Map(end => (Edge: Across(end.At), Flipped: end.At is 0d))
            .Filter(static rim => rim.Edge.HasArea)
            .Map(rim => (rim.Edge, rim.Flipped, IsDisc: IsWhole && rim.Edge.At(1d).X is 0d && rim.Edge.At(1d).Y == rim.Edge.At(0d).Y)).Strict();

    internal Seq<(double Turn, double Facing, Profile Inner)> Ends
        => IsWhole ? [] : Inner.ToSeq().Bind(static inner => Seq((Turn: 0d, Facing: -1d, Inner: inner), (Turn: 1d, Facing: 1d, Inner: inner)));

    internal static bool Closes(Interval angles) => angles.Length >= double.Tau - RhinoMath.SqrtEpsilon;

    internal static Seq<double> Shares(int count) => toSeq(Range(0, count + 1)).Map(index => (double)index / count).Strict();

    internal Seq<double> Stations(int count) {
        Seq<double> crossings = (Outer.Crossing.ToSeq() + Inner.Bind(static inner => inner.Crossing).ToSeq())
            .Filter(static at => at is > RhinoMath.SqrtEpsilon and < 1d - RhinoMath.SqrtEpsilon).Strict();
        return toSeq((crossings + Shares(count).Filter(share => !crossings.Exists(at => double.Abs(at - share) <= RhinoMath.SqrtEpsilon))).Order()).Strict();
    }

    internal Profile Across(double share)
        => new Profile.Straight(Outer.At(share), Inner.Match(Some: inner => inner.At(share), None: () => new Point2d(0d, Outer.At(share).Y)));

    internal Seq<Profile> Boundary(Profile inner)
        => Seq(Outer, inner).Filter(static edge => edge.Length > 0d) + (Outer.IsLoop ? [] : Seq(0d, 1d).Bind(end => Closing(inner, end)));

    private Seq<Profile> Closing(Profile inner, double end) {
        Point2d Last(Profile edge) => edge.At(end is 0d ? edge.Extent.Start : edge.Extent.End);
        Point2d outside = Last(Outer);
        Seq<Point2d> corners = outside.X > 0d ? Seq(outside, inner.At(end), Last(inner)) : Seq(outside, Last(inner));
        return corners.Zip(corners.Tail).Map(static Profile (pair) => new Profile.Straight(pair.First, pair.Second)).Filter(static edge => edge.Length > 0d);
    }

    internal Plane Section(double turn) => new(Frame.Origin, Direction(turn, new Vector2d(1d, 0d)), Frame.ZAxis);

    internal Point3d Point(double turn, Point2d at) {
        (double sin, double cos) = double.SinCos(Angle(turn));
        return Frame.PointAt(at.X * cos, at.X * sin, at.Y);
    }

    internal Vector3d Direction(double turn, Vector2d inSection, double around = 0d) {
        (double sin, double cos) = double.SinCos(Angle(turn));
        return (inSection.X * cos - around * sin) * Frame.XAxis + (inSection.X * sin + around * cos) * Frame.YAxis + inSection.Y * Frame.ZAxis;
    }

    private double Angle(double turn) => Angles.ParameterAt(IsWhole && turn is 1d ? 0d : turn);
}
