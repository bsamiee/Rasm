using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry.Arches;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RingUnits {
    private const double ArcsPerHalf = 12d;

    extension(RingSection section) {
        public Seq<MasonryUnit> Units(double floor = 0d)
            => section.JointsFit ? (section.Stones.Map((_, stone) => section.Voussoir(stone)) + section.Jambs(floor)).Strict() : [];

        public UnitOutline Opening(double joint, double floor = 0d) {
            Complex sill = floor < 0d ? section.JambAt(floor) : ArchProfile.Foot;
            return new UnitOutline((Seq(new UnitCorner(sill), new UnitCorner(-Complex.Conjugate(sill)))
                + section.RoofParts.Rev().Bind(part => section.Back(section.RimStation(part.To, part.Raised), section.RimStation(part.From, part.Raised), part.Raised)))
                .Strict()).Grown(joint);
        }

        private MasonryUnit Voussoir(int stone) {
            ((double Inner, double Outer) start, (double Inner, double Outer) end) = section.StoneStations(stone);
            (Joint first, Joint last) = section.StoneEnds(stone);
            Complex along = first.Span / Complex.Abs(first.Span) + last.Span / Complex.Abs(last.Span);
            return MasonryUnit.Of(section.Ring.Keystone && section.Middle == Some(stone) ? UnitKind.Key : UnitKind.Voussoir,
                new UnitAddress(stone - section.Ring.Count / 2, 0),
                new UnitOutline((section.Soffit(start.Inner, end.Inner) + section.Back(end.Outer, start.Outer, section.Raised(stone))).Strict()),
                along / Complex.Abs(along));
        }

        private Seq<MasonryUnit> Jambs(double floor) {
            Seq<Seq<Complex>> faces = section.JambFaces(floor).Strict();
            int courses = faces.Count / 2;
            return faces.Map((face, index) => {
                bool left = int.IsEvenInteger(index);
                Seq<UnitCorner> corners = face.Init.Map(static at => new UnitCorner(at)).Strict();
                return MasonryUnit.Of(UnitKind.Jamb, new UnitAddress(left ? -1 : 1, index / 2 - courses), new UnitOutline(left ? corners : corners.Rev().Strict()), Complex.One);
            });
        }

        // --- [EDGES]

        private Seq<UnitCorner> Soffit(double from, double to) {
            ProfileLine line = section.Shape.Profile.Line;
            return UnitOutline.Traced(line.At, Stations(from, to, line.Stations.Add(1d) + line.Stations.Map(static at => 2d - at),
                circular: line is ProfileLine.Struck or ProfileLine.Level or ProfileLine.Camber));
        }

        private Seq<UnitCorner> Back(double from, double to, double raised) {
            (Option<ArcChain> arcs, Func<double, Complex> at, _, Seq<double> breaks) = section.Rim(raised);
            return UnitOutline.Traced(at, Stations(from, to, breaks, circular: arcs.IsSome));
        }
    }

    private static Seq<double> Stations(double from, double to, Seq<double> breaks, bool circular) {
        (double low, double high) = (double.Min(from, to), double.Max(from, to));
        Seq<double> joins = low.Cons(toSeq(breaks.Filter(at => at - low > ArchProfile.Tolerance && high - at > ArchProfile.Tolerance).Order())).Add(high).Strict();
        Seq<double> stations = joins.Zip(joins.Tail).Bind(panel => toSeq(Generate.LinearSpaced(
            circular ? 2 : (int)double.Ceiling((panel.Second - panel.First) * ArcsPerHalf) + 1, panel.First, panel.Second)).Tail);
        return (from <= to ? low.Cons(stations) : stations.Rev().Add(low)).Strict();
    }
}
