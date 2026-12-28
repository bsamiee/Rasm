using System.Numerics;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ArcTurn {
    public sealed record To(Complex Center, Complex End) : ArcTurn {
        public int Sense { get; init; }
    }

    public sealed record Tangent(Complex Center) : ArcTurn;

    public sealed record Reversed(Complex Center) : ArcTurn;

    public abstract Complex Center { get; init; }

    internal Fin<Option<CircularArc>> Resolve(Option<CircularArc> incoming, Complex start, Option<ArcTurn> next, double tolerance, int index) {
        Complex at = incoming.Map(static arc => arc.End).IfNone(start);
        Complex radial = at - Center;
        double radius = Complex.Abs(radial);
        return this switch {
            To to when to.Sense is < -1 or > 1 => new GeometryReason.Range<int>(to.Sense, index),
            To to when !(double.Abs((radial / 2d + (to.End - Center) / 2d)
                .Dot((to.End - at) / (radius / 2d + Complex.Abs(to.End - Center) / 2d))) <= tolerance)
                => new GeometryReason.Shape<(Complex, To)>((at, to), index),
            To to when Complex.Abs(to.End - at) <= tolerance => Option<CircularArc>.None,
            To to => Some(new CircularArc(Center, at,
                double.Atan2((radial / radius).Cross(to.End - at), (radial / radius).Dot(to.End - Center)) switch {
                    var sweep when sweep * to.Sense < 0d => sweep + to.Sense * double.Tau,
                    var sweep => sweep,
                })),
            Tangent or Reversed =>
                from prior in incoming.ToFin(new GeometryReason.Degenerate<Complex>(Center, index))
                from following in next.ToFin(new GeometryReason.Cardinality<Complex>(Center, index))
                let axis = following.Center - Center
                let reach = Complex.Abs(axis)
                let cross = radial.Cross(prior.Tangent(1d))
                from apart in guard<Error>(reach > tolerance && double.IsFinite(reach) && double.IsFinite(cross) && cross is not 0d,
                    () => new GeometryReason.Degenerate<(Complex, Complex)>((Center, following.Center), index)).ToFin()
                let travel = double.Sign(cross)
                let candidates = (this is Reversed, radius.CompareTo(reach)) switch {
                    (true, < 0) => Seq(radius),
                    (true, _) => [],
                    (false, > 0) => Seq(radius, -radius),
                    (false, _) => Seq(-radius),
                }
                from turn in toSeq(candidates.Map(along => travel * Euclid.Modulus((axis / reach * along / radial).Phase * travel, double.Tau))
                        .OrderBy(static sweep => double.Abs(sweep)))
                    .Head.ToFin(new GeometryReason.Degenerate<(Complex, Complex)>((Center, following.Center), index))
                select Some(new CircularArc(Center, at, turn)),
        };
    }
}
