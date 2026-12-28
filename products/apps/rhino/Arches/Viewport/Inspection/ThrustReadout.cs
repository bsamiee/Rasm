using System.Globalization;
using System.Numerics;
using Arches.Viewport.Drawing;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino.Geometry.Intersect;

namespace Arches.Viewport.Inspection;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ThrustReadout {
    internal static string Status(RingStability standing, Arch arch)
        => ThrustSolutions.HasOutOfPlaneGravity(arch) && standing.Stands ? "Compression in projection" : standing.Limiting switch {
            BedPressure.Central => "Compression in the middle third",
            BedPressure.Eccentric => "Compression outside the middle third",
            BedPressure.Edge => "Resultant near a bed edge",
            BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal < 0d) => "Trial needs tension across a bed",
            BedPressure.Departure when standing.Beds.Exists(static bed => bed.Governing.Normal is 0d) => "Trial has no compression across a bed",
            BedPressure.Departure => "Trial crosses outside a bed",
        };

    private static string Push(RingStability standing, QuantityFormat format, Arch bay) {
        string criterion = standing.LeastWithin.Map(band => band == ThrustBand.MiddleThird ? "middle third"
            : band == ThrustBand.Ring ? "full bed" : $"central {Percent((double)band, format)}").IfNone("trial");
        return double.Abs(bay.Span.Frame.XAxis.Z) <= Rhino.RhinoMath.SqrtEpsilon ? $"Least span thrust {Percent(standing.Push, format)} ({criterion})"
            : $"Least span thrust {Percent(standing.Push, format)} at the lower foot ({criterion})";
    }

    private static string Factor(RingStability standing, QuantityFormat format)
        => standing.SafetyFactor is double.PositiveInfinity ? "∞" : standing.SafetyFactor.ToString("0.00", format.Culture);

    internal static string Sentence(RingStability standing, QuantityFormat format, Arch bay)
        => standing.Stands ? $"{Status(standing, bay)} · {Push(standing, format, bay)} · Safety factor {Factor(standing, format)}"
            : $"No compression line fits the ring · Safety factor {Factor(standing, format)}";

    private static string Percent(double share, QuantityFormat format) => format.Write(Scale.Percent.Notation, share);

    internal static Readout Contact(double normal, double clearance, double eccentricity) {
        Readout distance = Readout.Length(double.Abs(clearance));
        string edge = eccentricity < 0d ? "intrados" : "extrados";
        return (normal, clearance) switch {
            ( < 0d, _) => "Tension required across bed",
            (0d, _) => "No compression across bed",
            (_, < 0d) => Readout.Of($"{distance} beyond {edge}"),
            _ => Readout.Of($"{distance} to {edge}"),
        };
    }

    internal static string Name(BedThrust bed, CultureInfo culture) => bed.Ordinal is 0 ? "Left bearing"
        : bed.Ordinal == bed.Last ? "Right bearing" : string.Create(culture, $"Joint {bed.Ordinal}");

    internal static Readout Caption(BedThrust bed, RingStability standing, Arch arch, int bay, bool row, QuantityFormat format) {
        JointThrust joint = bed.Governing;
        string name = Name(bed, format.Culture);
        string address = row ? string.Create(format.Culture, $"Bay {bay + 1} · {name}") : name;
        Readout magnitude = Readout.Of(Complex.Abs(bed.Result.Force) / standing.Weight, Scale.Percent.Notation);
        Readout contact = Contact(joint.Normal, joint.EdgeClearance * arch.Length, joint.Eccentricity);
        string demand = bed.Result.Faces.IsEmpty ? "μ required" : "Max μ across faces";
        string friction = double.IsFinite(bed.Result.RequiredFriction) ? $"{demand} {bed.Result.RequiredFriction.ToString("0.00", format.Culture)}" : "No finite μ";
        Readout Offset(JointThrust at) => double.IsFinite(at.EccentricOffset) ? Readout.Length(at.EccentricOffset * arch.Length) : "—";
        Readout basis = bed.Result.Faces.IsEmpty ? Readout.Of($"{contact} · {friction}")
            : Readout.Of($"Offset · Center {Offset(bed.Result)} · Governing face {Offset(joint)}\nFace {contact} · {friction}");
        return Readout.Of($"{address}  {magnitude} of weight\n{basis}");
    }

    internal static Readout Summary(RingStability standing, QuantityFormat format, Arch bay, bool row, Option<RingStability> previous = default) {
        string factor = Factor(standing, format);
        string friction = standing.Line.RequiredFriction.ToString("0.00", format.Culture);
        string scope = $"{(standing.Mortared ? "Weightless mortar" : "Dry beds")} · Fixed bearings";
        string limitations = ThrustSolutions.HasOutOfPlaneGravity(bay) ? "Sliding and out-of-plane stability unchecked" : "Sliding unchecked";
        string loading = standing.Wall.Match(
            Some: static fill => fill switch {
                WallLoad.Uniform => "Uniform wall fill",
                WallLoad.Profile => "Sampled wall fill",
            },
            None: static () => "Ring self-weight");
        string status = Status(standing, bay);
        string force = Push(standing, format, bay);
        string chosen = previous.Filter(old => old.Stands && double.IsFinite(old.Push) && !string.Equals(Push(old, format, bay), force, StringComparison.Ordinal))
            .Map(old => $"{force} · Was {Percent(old.Push, format)}").IfNone(force);
        string range = standing.PushRange.Map(bounds => bounds.Greatest.Match(
            Some: high => $"{Percent(bounds.Least, format)}–{Percent(high, format)}",
            None: () => $"{Percent(bounds.Least, format)} and up")).IfNone("");
        string basis = (standing.Wall.IsSome ? "ring and fill weight" : "ring weight") + (row ? " per bay" : "");
        return standing.Stands
            ? $"{status} · Geometric factor {factor}\n{chosen}\nFull-bed range {range} of {basis}\n{scope} · {loading}\nRequired μ {friction} · {limitations}"
            : $"No compression line fits the ring\nGeometric factor {factor} · {status}\n{scope} · {loading}\n{limitations}";
    }
}

internal static class ThrustDetail {
    internal static Seq<CalloutMark> At(Arch arch, Func<Complex, Point2d> face, Joint bed, string label, double radius,
        ColorBinding paper, Option<(RingStability Solution, BedThrust Bed)> selected = default) {
        (Point2d a, Point2d b) = (face(bed.Intrados), face(bed.Extrados));
        double thickness = Complex.Abs(bed.Span) * arch.Length;
        double margin = 0.58d * radius;
        Option<Fin<RingStability>> solution = selected.Map(static held => Fin.Succ(held.Solution)) | ThrustSolutions.Known(arch);
        return a.DistanceTo(b) >= 1d ? solution.Map(result => result.Match(Succ: Traced, Fail: error => Seq<CalloutMark>(
                new CalloutMark.Label(new Point2d(0d, -margin), ThrustSolutions.Unavailable(arch, error), ThrustDrawing.Ink(BedPressure.Departure), 10.5d))))
            .IfNone(() => Seq<CalloutMark>(ArchDetail.Lettered(new Point2d(0d, -margin), "Calculating thrust", 10.5d)))
            .Add(ArchDetail.Measured(a, b, 14d, Readout.Of($"{label}  {Readout.Length(thickness)}"), active: selected.IsNone) with { CaptionAngle = 0d })
            : [];

        Seq<CalloutMark> Traced(RingStability standing) {
            Seq<CalloutMark> bands = standing.Thirds.Map<CalloutMark>(band => {
                ColorBinding ink = ThrustDrawing.Ink(band.Pressure);
                return new CalloutMark.Path((band.Inside + band.Outside.Rev()).Map(face), ink, 0.65d) {
                    Closed = true, Fill = GuideDrawing.Faded(ink, 0.16d), Hatch = (7d, 0.55d, GuideDrawing.Faded(ink, 0.36d)),
                };
            });
            Seq<CalloutMark> traces = standing.Traces.Bind(segment => {
                Seq<Point2d> path = segment.Points.Map(face).Strict();
                Option<DashPattern> dash = ThrustDrawing.Dash(segment.Pressure);
                return Seq<CalloutMark>(new CalloutMark.Path(path, paper, 3.9d) { Dash = dash },
                    new CalloutMark.Path(path, ThrustDrawing.Ink(segment.Pressure), 2.25d) { Dash = dash });
            });
            Option<(double At, BedPressure Pressure, Option<JointThrust> Exact)> crossing = selected.Match(
                Some: held => Some(((1d + held.Bed.Governing.Eccentricity) / 2d, held.Bed.Pressure, Some(held.Bed.Governing))),
                None: () => Crossing(standing, bed));
            return bands + traces + crossing.ToSeq().Bind(row => Contact(row.At, row.Pressure, row.Exact, standing.Weight));
        }

        Seq<CalloutMark> Contact(double at, BedPressure pressure, Option<JointThrust> exact, double weight) {
            ColorBinding ink = ThrustDrawing.Ink(pressure);
            double clamped = double.IsFinite(at) ? double.Clamp(at, 0d, 1d) : 0.5d;
            Point2d edge = face(bed.Intrados + bed.Span * clamped);
            double clearance = exact.Map(joint => joint.EdgeClearance * arch.Length).IfNone(() => double.Min(at, 1d - at) * thickness);
            Readout words = ThrustReadout.Contact(exact.Map(static joint => joint.Normal).IfNone(1d), clearance, 2d * at - 1d);
            Point2d resultant = double.IsFinite(at) ? face(bed.Intrados + bed.Span * at) : edge;
            bool showDeparture = pressure is BedPressure.Departure && resultant.IsValid && resultant.DistanceTo(Point2d.Origin) < 0.78d * radius
                && resultant.DistanceTo(edge) >= 2d;
            Point2d hit = showDeparture ? resultant : edge;
            Seq<CalloutMark> marker = pressure switch {
                BedPressure.Departure => [new CalloutMark.Path([hit + new Vector2d(-3d, -3d), hit + new Vector2d(3d, 3d)], ink, 1.9d),
                    new CalloutMark.Path([hit + new Vector2d(-3d, 3d), hit + new Vector2d(3d, -3d)], ink, 1.9d)],
                BedPressure.Central => [new CalloutMark.Dot(hit, 4.35d, paper), new CalloutMark.Dot(hit, 2.95d, ink)],
                BedPressure.Eccentric or BedPressure.Edge => [new CalloutMark.Dot(hit, 4.35d, paper), new CalloutMark.Dot(hit, 3.4d, ink), new CalloutMark.Dot(hit, 1.9d, paper)],
            };
            static Readout Force(double share) => Readout.Of(share, Scale.Percent.Notation);
            return (showDeparture ? [new CalloutMark.Path([edge, hit], ink, 1.15d) { Dash = DashPattern.Of(2d, 2d) }, .. marker] : marker)
                .Add(new CalloutMark.Label(new Point2d(0d, -margin), words, ink, 11d))
                + exact.Map<CalloutMark>(joint => ArchDetail.Lettered(new Point2d(0d, margin),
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
