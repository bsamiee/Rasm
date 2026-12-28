using System.Numerics;
using Rasm.Geometry.Sections;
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

    internal HashMap<int, Load> Over(RingSection section, Complex rise) {
        Complex horizontal = Complex.Conjugate(rise);
        Seq<(double From, double To, double Raised)> parts = section.RoofParts;
        Seq<Seq<Complex>> edges = section.Beds.Zip(section.Beds.Tail, (start, end) => section.RoofBetween(parts, start, end)).Strict();
        Seq<Option<Complex>> joints = edges.Zip(edges.Skip(1), static (left, right) =>
            from end in left.Last from start in right.Head select (end + start) / 2d).Strict();
        Seq<(int Owner, SectionSegment Edge)> roofs = edges.Zip(Option<Complex>.None.Cons(joints).Zip(joints.Add(None))).Map((row, stone) => {
            Seq<Complex> roof = row.Second.First.ToSeq() + row.First + row.Second.Second.ToSeq();
            return roof.Zip(roof.Tail, (first, last) => (Owner: stone, Edge: new SectionSegment(horizontal * first, horizontal * last)));
        }).Flatten().Strict();
        Seq<(int Owner, SectionSegment Edge)> exposed = SectionLoads.UpperEnvelope(roofs);
        Seq<SectionCover> cover = this switch {
            Uniform uniform => exposed.Head.Bind(first => exposed.Last.Map(last =>
                new SectionCover((first.Edge.Start.Real, uniform.Height, uniform.Depth), (last.Edge.End.Real, uniform.Height, uniform.Depth)))).ToSeq(),
            Profile profile => profile.Stations.Zip(profile.Stations.Tail, static (start, end) => new SectionCover(start, end)).Strict(),
        };
        return toHashMap(SectionLoads.Covered(exposed, cover).Map(row =>
            (row.Owner, new Load(rise * row.FirstMoment / row.Volume, new Complex(0d, -row.Volume)))));
    }
}
