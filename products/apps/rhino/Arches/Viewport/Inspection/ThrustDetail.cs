using System.Numerics;
using Arches.Viewport.Drawing;
using Rasm.Geometry.Statics;
using Rasm.Masonry.Arches;
using Rasm.Masonry.Stability;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing.Quantities;
using Rhino.Geometry.Intersect;

namespace Arches.Viewport.Inspection;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ThrustDetail {
    internal static Seq<DetailMark> At(Arch arch, Func<Complex, Point2d> face, Joint bed, string label, double radius,
        ColorBinding paper, Option<(RingStability Solution, BedThrust Bed)> selected = default) {
        (Point2d a, Point2d b) = (face(bed.Intrados), face(bed.Extrados));
        double thickness = Complex.Abs(bed.Span) * arch.Length;
        double margin = 0.58d * radius;
        Option<Fin<RingStability>> solution = selected.Map(static held => Fin.Succ(held.Solution)) | ThrustSolutions.Known(arch);
        return a.DistanceTo(b) >= 1d ? solution.Map(result => result.Match(Succ: Traced, Fail: error => Seq<DetailMark>(
                new DetailMark.Label(new Point2d(0d, -margin), ThrustSolutions.Unavailable(arch, error), ThrustDrawing.Ink(BedPressure.Departure), 10.5d))))
            .IfNone(() => Seq<DetailMark>(ArchDetail.Lettered(new Point2d(0d, -margin), "Calculating thrust", 10.5d)))
            .Add(ArchDetail.Measured(a, b, 14d, Readout.Of($"{label}  {Readout.Length(thickness)}"), active: selected.IsNone) with { CaptionAngle = 0d })
            : [];

        Seq<DetailMark> Traced(RingStability standing) {
            Seq<DetailMark> bands = standing.Thirds.Map<DetailMark>(band => {
                ColorBinding ink = ThrustDrawing.Ink(band.Pressure);
                return new DetailMark.Path((band.Inside + band.Outside.Rev()).Map(face), ink, 0.65d) {
                    Closed = true, Fill = GuideDrawing.Faded(ink, 0.16d), Hatch = (7d, 0.55d, GuideDrawing.Faded(ink, 0.36d)),
                };
            });
            Seq<DetailMark> traces = standing.Traces.Bind(segment => {
                Seq<Point2d> path = segment.Points.Map(face).Strict();
                Option<DashPattern> dash = ThrustDrawing.Dash(segment.Pressure);
                return Seq<DetailMark>(new DetailMark.Path(path, paper, 3.9d) { Dash = dash },
                    new DetailMark.Path(path, ThrustDrawing.Ink(segment.Pressure), 2.25d) { Dash = dash });
            });
            Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> crossing = selected.Match(
                Some: held => Some(((1d + held.Bed.Governing.Eccentricity) / 2d, held.Bed.Pressure, Some(held.Bed.Governing))),
                None: () => Crossing(standing, bed));
            return bands + traces + crossing.ToSeq().Bind(row => Contact(row.At, row.Pressure, row.Exact, standing.Weight));
        }

        Seq<DetailMark> Contact(double at, BedPressure pressure, Option<JointThrust> exact, double weight) {
            ColorBinding ink = ThrustDrawing.Ink(pressure);
            double clamped = double.IsFinite(at) ? double.Clamp(at, 0d, 1d) : 0.5d;
            Point2d edge = face(bed.Intrados + bed.Span * clamped);
            double clearance = exact.Map(joint => joint.EdgeClearance * arch.Length).IfNone(() => double.Min(at, 1d - at) * thickness);
            Readout words = ThrustReadout.Contact(exact.Map(static joint => joint.Normal).IfNone(1d), clearance, 2d * at - 1d);
            Point2d resultant = double.IsFinite(at) ? face(bed.Intrados + bed.Span * at) : edge;
            bool showDeparture = pressure is BedPressure.Departure && resultant.IsValid && resultant.DistanceTo(Point2d.Origin) < 0.78d * radius
                && resultant.DistanceTo(edge) >= 2d;
            Point2d hit = showDeparture ? resultant : edge;
            Seq<DetailMark> marker = pressure switch {
                BedPressure.Departure => [new DetailMark.Path([hit + new Vector2d(-3d, -3d), hit + new Vector2d(3d, 3d)], ink, 1.9d),
                    new DetailMark.Path([hit + new Vector2d(-3d, 3d), hit + new Vector2d(3d, -3d)], ink, 1.9d)],
                BedPressure.Central => [new DetailMark.Dot(hit, 4.35d, paper), new DetailMark.Dot(hit, 2.95d, ink)],
                BedPressure.Eccentric or BedPressure.Edge => [new DetailMark.Dot(hit, 4.35d, paper), new DetailMark.Dot(hit, 3.4d, ink), new DetailMark.Dot(hit, 1.9d, paper)],
            };
            static Readout Force(double share) => Readout.Of(share, Scale.Percent.Notation);
            return (showDeparture ? [new DetailMark.Path([edge, hit], ink, 1.15d) { Dash = DashPattern.Of(2d, 2d) }, .. marker] : marker)
                .Add(new DetailMark.Label(new Point2d(0d, -margin), words, ink, 11d))
                + exact.Map<DetailMark>(joint => ArchDetail.Lettered(new Point2d(0d, margin),
                    Readout.Of($"Normal {Force(joint.Normal / weight)}   Shear {Force(joint.Shear / weight)}"), 10.5d)).ToSeq();
        }
    }

    private static Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> Crossing(RingStability standing, Joint bed) {
        static Point3d Point(Complex point) => new(point.Real, point.Imaginary, 0d);
        Line bedLine = new(Point(bed.Intrados), Point(bed.Extrados));
        return standing.Traces.Bind(span => span.Points.Zip(span.Points.Tail)
            .Choose(pair => Intersection.LineLine(bedLine, new Line(Point(pair.First), Point(pair.Second)), out double at, out double station)
                && double.IsFinite(at) && station is >= -ArchProfile.Tolerance and <= 1d + ArchProfile.Tolerance
                    ? Some((At: at, span.Pressure, Exact: Option<JointThrust>.None)) : None))
            .Map(static row => Some(row)).DefaultIfEmpty(None).MinBy(static row => row.Map(static held => double.Abs(held.At - 0.5d)).IfNone(double.PositiveInfinity));
    }
}
