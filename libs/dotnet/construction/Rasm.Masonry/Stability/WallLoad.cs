using System.Numerics;
using Rasm.Geometry.Statics;
using Rasm.Masonry.Arches;

namespace Rasm.Masonry.Stability;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record WallLoad {
    public sealed record Uniform(double Height, double Depth) : WallLoad;

    public sealed record Profile(Seq<(double At, double Height, double Depth)> Stations) : WallLoad;

    internal bool Valid => this switch {
        Uniform { Height: var height, Depth: > 0d and < double.PositiveInfinity } => double.IsFinite(height),
        Uniform => false,
        Profile { Stations: var stations } => stations.Count > 1
            && stations.ForAll(static station => double.IsFinite(station.At) && double.IsFinite(station.Height) && station.Depth is >= 0d and < double.PositiveInfinity)
            && stations.Zip(stations.Tail).ForAll(static pair => pair.First.At < pair.Second.At),
    };

    internal Fin<Seq<Option<Load>>> Over(RingSection section, Complex rise) {
        Seq<(double From, double To, double Raised)> parts = section.RoofParts;
        Seq<Seq<Complex>> edges = section.Beds.Zip(section.Beds.Tail, (start, end) => section.RoofBetween(parts, start, end)).Strict();
        Seq<Option<Complex>> joints = edges.Zip(edges.Skip(1), static (left, right) =>
            from end in left.Last from start in right.Head select (end + start) / 2d).Strict();
        Seq<Seq<Complex>> roofs = edges.Zip(Option<Complex>.None.Cons(joints).Zip(joints.Add(None)), (edge, ends) =>
            (ends.First.ToSeq() + edge + ends.Second.ToSeq()).Map(at => Complex.Conjugate(rise) * at).Strict()).Strict();
        Seq<double> along = roofs.Flatten().Map(static at => at.Real).Strict();
        return Load.Fill(roofs, this switch {
            Uniform uniform => Seq(along.Min(double.PositiveInfinity), along.Max(double.NegativeInfinity)).Map(at => (At: at, uniform.Height, uniform.Depth)),
            Profile profile => profile.Stations,
        }, 1d).Map(loads => loads.Map(load => load.Map(held => held with { At = rise * held.At })).Strict());
    }
}
