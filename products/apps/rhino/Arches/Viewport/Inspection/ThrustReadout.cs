using System.Globalization;
using System.Numerics;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Statics;
using Rasm.Masonry.Stability;
using Rasm.RhinoCommon.Widgets.Drawing;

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
