using System.ComponentModel;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Geometry.Curves;

namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MarkLine {
    Struck,
    Guide,
    Extension,
    Chain,
}

public enum MarkSubject {
    CenterDepth,
    CenterInside,
    CenterOutside,
    Chain,
    CommonCircle,
    Difference,
    EquilateralTriangle,
    Focus,
    HalfDiagonal,
    JointAim,
    MiddleOfSide,
    Pin,
    Return,
    ReturnMidway,
    Reversal,
    RightTriangle,
    Seat,
    String,
    TwiceRise,
}

public closed record Mark {
    public sealed record Trace(params Seq<Complex> Through) : Mark {
        [Description("Length to write where the points are not the two ends of a line")]
        public Option<double> Stated { get; init; }

        public Option<double> Length => Stated || (Through is [var from, var to] ? Some(Complex.Abs(to - from)) : None);
    }

    public sealed record Point(Complex At) : Mark;

    public sealed record Measure(Complex From, Complex To) : Mark {
        public int Side { get; init; }
    }

    public sealed record Angle(Complex At, double From, double To) : Mark;

    public Option<MarkSubject> Subject { get; init; }
    public MarkLine Line { get; init; }
    public bool Minor { get; init; }
    public bool Whole { get; init; }
}

public sealed record CompassStroke(CircularArc Arc) {
    internal const double Reach = 10d;

    public bool Enclosing { get; init; }
    public Seq<Complex> FrontEnds { get; init; }
    public Seq<Complex> BackEnds { get; init; }

    public bool CenterInReach => Arc.Radius <= Reach;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SettingOut {

    // --- [MARKS]

    [Description("The plumb ordinates of the original line transferred to the line between the springings")]
    public static Seq<Mark> Ramp(ArchProfile profile) {
        ProfileLine line = profile.Line;
        Seq<double> stations = toSeq(Generate.LinearSpaced(13, 0d, 2d).Concat(line.Stations).Concat(line.Stations.Map(static at => 2d - at)).Distinct().Order());
        return [
            new Mark.Trace(line.At(0d), line.At(2d)) { Line = MarkLine.Guide, Whole = true },
            new Mark.Trace(line.Level.Sampled()) { Line = MarkLine.Extension, Whole = true },
            .. profile.Enclosing.Map<Mark>(static enclosing => new Mark.Trace(enclosing.Sampled()) { Line = MarkLine.Guide, Whole = true }).ToSeq(),
            .. stations.Map(line.At).Map<Mark>(at => new Mark.Trace(ProfileLine.Inclined(at.Real, line.Slope), at) { Whole = true, Minor = true }),
        ];
    }

    public static Seq<Complex> Arc(PlanarCircle circle, double from, double to)
        => toSeq(Generate.LinearSpacedMap(49, from, to, angle => circle.Center + Complex.FromPolarCoordinates(circle.Radius, angle)));

    [Description("Guide across the span at the height of a point of the left half")]
    public static Mark Across(Complex left) => new Mark.Trace(left, -Complex.Conjugate(left)) { Line = MarkLine.Guide, Whole = true };

    [Description("Guide from the foot to the crown")]
    public static Mark Chord(ArchProfile profile) => new Mark.Trace(ArchProfile.Foot, new(0d, profile.Rise)) { Line = MarkLine.Guide };

    private static Mark.Angle Turned(CircularArc haunch) => new(haunch.Center, double.Pi, (haunch.End - haunch.Center).Phase);

    public static Mark Opening(CircularArc arc) {
        (double middle, double half) = ((arc.End - arc.Center).Phase, double.Abs(arc.Sweep));
        return new Mark.Angle(arc.Center, middle - half, middle + half) { Whole = true };
    }

    public static Seq<Mark> Horseshoe(PlanarCircle circle, bool pointed = false) {
        double fall = double.Asin(double.Clamp(circle.Center.Imaginary / circle.Radius, -1d, 1d));
        return [
            .. !pointed || circle.Center.Imaginary > ArchProfile.Tolerance ? Seq<Mark>(new Mark.Trace(pointed
                ? Arc(circle, double.Pi, double.Pi + fall) : Arc(circle, -fall, fall - double.Pi)) { Line = MarkLine.Extension, Whole = !pointed }) : [],
            Across(circle.Center - circle.Radius),
            .. Returned(circle),
        ];
    }

    public static Seq<Mark> Returned(PlanarCircle circle)
        => [new Mark.Measure(-ArchProfile.Foot, new(-ArchProfile.Foot.Real, circle.Center.Imaginary)) { Subject = MarkSubject.Return, Side = 1, Whole = true }];

    public static Seq<Mark> Offset(CircularArc arc, MarkSubject subject) {
        double foot = -ArchProfile.Foot.Real;
        double center = arc.Center.Real;
        bool near = arc.Radius <= CompassStroke.Reach;
        double reach = near ? double.Max(foot, center) : foot;
        return [
            Across(-reach),
            .. near
                ? Seq<Mark>(new Mark.Measure(double.Min(foot, center), reach) { Subject = subject, Side = -1, Whole = true })
                : [],
        ];
    }

    public static Seq<Mark> TurnedOver(ArchProfile profile)
        => profile.Arcs is [var haunch, var crown, ..] ? [
            Chord(profile),
            new Mark.Point(haunch.End) { Subject = MarkSubject.Reversal },
            Turned(haunch),
            new Mark.Trace(crown.Center, crown.End) { Line = MarkLine.Extension },
        ] : [];

    public static Seq<Mark> LaidOff(ArchProfile profile) {
        Complex crown = new(0d, profile.Rise);
        Complex along = (ArchProfile.Foot - crown) / Complex.Abs(ArchProfile.Foot - crown);
        (Complex laid, Complex corner) = (crown + along * (0.5 - profile.Rise), 0.03 * along);
        Complex middle = (ArchProfile.Foot + laid) / 2d;
        return [
            Chord(profile),
            new Mark.Measure(crown, laid) { Subject = MarkSubject.Difference },
            new Mark.Trace(middle + corner, middle + corner * new Complex(1d, 1d), middle + corner * Complex.ImaginaryOne),
        ];
    }

    public static Seq<Mark> FoilCircle(ArchProfile profile, Option<double> sweep = default)
        => profile.FoilCenters.Map<Mark>(centers => new Mark.Trace(Arc(centers, double.Pi,
            double.Pi - sweep.IfNone(() => centers.Center.Real is 0d ? double.Pi / 2d : double.Pi / 3d))) {
            Line = MarkLine.Extension, Subject = MarkSubject.CommonCircle, Whole = sweep.IsSome,
        }).ToSeq();

    public static Seq<Mark> Chain(ArchProfile profile)
        => [new Mark.Trace(profile.Line.Sampled().Map(Complex.Conjugate).Strict())
            { Line = MarkLine.Chain, Subject = MarkSubject.Chain, Stated = profile.Line.TotalLength, Whole = true }];

    public static Seq<Mark> Strings(ArchProfile profile) {
        Complex tip = new(0d, 2d * profile.Rise);
        return toSeq(Range(1, 3)).Map<Mark>(quarter => new Mark.Trace(
            ArchProfile.Foot + (tip - ArchProfile.Foot) * (quarter / 4d), tip + (-ArchProfile.Foot - tip) * (quarter / 4d)) { Minor = true, Whole = true })
            + Seq<Mark>(
                new Mark.Trace(ArchProfile.Foot, tip) { Line = MarkLine.Guide },
                new Mark.Point(tip) { Subject = MarkSubject.TwiceRise, Whole = true },
                new Mark.Point(Focus(profile.Rise)) { Subject = MarkSubject.Focus, Whole = true });
    }

    public static Seq<Mark> Pins(ArchProfile profile) {
        Complex pin = Pin(profile.Rise);
        Complex held = profile.Line.At(0.4);
        return [
            new Mark.Trace(-pin, held) { Whole = true },
            new Mark.Trace(held, pin) { Subject = MarkSubject.String, Stated = 2d * double.Max(0.5, profile.Rise), Whole = true },
            new Mark.Point(-pin) { Subject = MarkSubject.Pin, Whole = true },
            new Mark.Point(pin) { Subject = MarkSubject.Pin, Whole = true },
            new Mark.Point(held) { Whole = true },
        ];
    }

    public static Seq<Mark> Plumbed(ArchProfile profile) => [
        Across(ArchProfile.Foot),
        .. profile.Arcs is [var haunch, var shoulder, ..]
            ? Seq<Mark>(Turned(haunch)) + Hung(shoulder, haunch.End) : [],
    ];

    public static Seq<Mark> HalfDiagonal(ArchProfile profile)
        => Plumbed(profile).Add(new Mark.Trace(Arc(new(0.5, double.Sqrt(0.5)), double.Pi * 3d / 4d, double.Pi)) { Line = MarkLine.Extension, Subject = MarkSubject.HalfDiagonal });

    public static Seq<Mark> Diameters(ArchProfile profile) => [
        new Mark.Trace(Arc(new(Complex.Zero, 0.5), 0d, -double.Pi)) { Line = MarkLine.Extension, Whole = true },
        .. profile.Arcs is [var haunch, var shoulder, ..] ? Seq<Mark>(
            new Mark.Trace(haunch.End, shoulder.Center) { Line = MarkLine.Guide },
            Turned(haunch)) : [],
    ];

    public static Seq<Mark> Quartered(ArchProfile profile)
        => profile.Line.Arcs is [var haunch, var shoulder, .., var last] ? [
            Across(ArchProfile.Foot),
            new Mark.Trace(shoulder.End.Real, shoulder.End) { Line = MarkLine.Guide },
            new Mark.Point(shoulder.End) { Subject = MarkSubject.Seat },
            new Mark.Trace(shoulder.Center, haunch.End) { Line = MarkLine.Extension },
            .. Hung(last, last.Start),
        ] : [];

    public static Seq<Mark> Spanned(ArchProfile profile) => [
        Across(ArchProfile.Foot),
        .. profile.Arcs.Head.ToSeq().Bind(static arc => Hung(arc, arc.Start)),
    ];

    private static Seq<Mark> Hung(CircularArc arc, Complex struck)
        => arc.Radius <= CompassStroke.Reach ? [
            new Mark.Measure(arc.Center.Real, arc.Center) { Subject = MarkSubject.CenterDepth, Side = 1 },
            new Mark.Trace(arc.Center, struck) { Line = MarkLine.Extension },
        ] : [];

    public static Seq<Mark> RightTriangle(ArchProfile profile)
        => profile.Arcs is [var haunch, var crown, ..] ? [
            new Mark.Trace(haunch.Center, Complex.Zero, crown.Center) { Line = MarkLine.Guide },
            new Mark.Trace(haunch.Center, crown.Start) {
                Line = MarkLine.Extension, Subject = Some(MarkSubject.RightTriangle).Filter(_ => double.Abs(crown.Center.Imaginary - 0.375) <= ArchProfile.Tolerance),
            },
        ] : [];

    public static Seq<Mark> Pegs(ArchProfile profile) {
        double outer = OuterPeg(profile.Rise);
        Complex held = profile.Line.At(0.5);
        return [
            new Mark.Trace(Complex.Zero, held, outer) { Subject = MarkSubject.String, Stated = 1d + outer, Whole = true },
            new Mark.Point(Complex.Zero) { Subject = MarkSubject.Pin, Whole = true },
            new Mark.Point(outer) { Subject = MarkSubject.Pin },
            new Mark.Point(held) { Whole = true },
        ];
    }

    // --- [CENTERS]

    public static Complex Focus(double rise) => new(0d, rise - 1d / (16d * rise));

    public static Complex Pin(double rise) => Complex.Sqrt(0.25 - rise * rise);

    public static double OuterPeg(double rise) => (rise - 0.5) / (1d - rise);
}
