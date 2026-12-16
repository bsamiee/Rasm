using System.Numerics;
using Highs;
using MathNet.Numerics.RootFinding;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Joint(Complex Intrados, Complex Extrados) {
    public Complex Span => Extrados - Intrados;

    public Complex Middle => At(0d);

    public Complex At(double eccentricity) => Intrados + Span * ((1d + eccentricity) / 2d);
}

public readonly record struct JointThrust(Joint Joint, Complex Force, double Eccentricity, double Normal) {
    public Complex At => Joint.At(Eccentricity);
}

[ValueObject<double>]
[ValidationError<Fault<GeometryReason>>]
public sealed partial class ThrustBand {
    public static readonly ThrustBand MiddleThird = Create(1d / 3d);
    public static readonly ThrustBand Ring = Create(1d);

    [MethodShape]
    public static Fin<ThrustBand> Validated(double value) => TryCreate(value, out ThrustBand? band, out Fault<GeometryReason>? fault) ? band : fault;

    static partial void ValidateFactoryArguments(ref Fault<GeometryReason>? validationError, ref double value)
        => validationError = value is > 0d and <= 1d ? null : Fault.Of(GeometryReason.Range, value);
}

public sealed record ThrustLine {
    private readonly double _tolerance;

    internal ThrustLine(Funicular polygon, Seq<JointThrust> joints, double thrust, double tolerance)
        => (Polygon, Joints, Thrust, _tolerance) = (polygon, joints, thrust, tolerance);

    public Funicular Polygon { get; }

    public Seq<JointThrust> Joints { get; }

    public double Thrust { get; }

    public Seq<(int Joint, JointThrust Thrust)> Departures(ThrustBand band)
        => Joints.Map(static (thrust, index) => (Joint: index, Thrust: thrust))
            .Filter(row => !(row.Thrust.Normal > 0d && (double.Abs(row.Thrust.Eccentricity) - (double)band) * Complex.Abs(row.Thrust.Joint.Span) / 2d <= _tolerance))
            .Strict();
}

public sealed record MasonryRing {
    private readonly Seq<Load> _loads;
    private readonly Seq<int> _before;
    private readonly Seq<(Complex Force, double Moment)> _carried;
    private readonly (Complex Origin, double Length, double Weight) _scale;
    private readonly (int Sense, int Span) _sides;

    private MasonryRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance, (Complex Origin, double Length, double Weight) scale, (int Sense, int Span) sides) {
        (Joints, Blocks, Tolerance, _scale, _sides) = (joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), tolerance, scale, sides);
        _loads = Blocks.Flatten().Strict();
        _before = Blocks.Scan(0, static (count, block) => count + block.Count).Strict();
        _carried = Blocks.Scan((Force: Complex.Zero, Moment: 0d), (held, block) => block.Fold(held, (sum, load) =>
            (sum.Force + load.Force / scale.Weight, sum.Moment + ((load.At - scale.Origin) / scale.Length).Cross(load.Force / scale.Weight)))).Strict();
    }

    public Seq<Joint> Joints { get; }

    public Seq<Seq<Load>> Blocks { get; }

    public double Tolerance { get; }

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<MasonryRing> Validated(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance)
        => from valid in (Fault.Unless(joints.Count >= 2 && blocks.Count == joints.Count - 1, GeometryReason.Count, (joints.Count, blocks.Count)),
                Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, GeometryReason.Range, tolerance),
                joints.Map((joint, index) => Fault.Unless(Complex.IsFinite(joint.Intrados) && Complex.IsFinite(joint.Extrados) && Complex.Abs(joint.Span) > tolerance, GeometryReason.Degenerate, joint, index))
                    .Traverse(identity).As(),
                blocks.Map(static (block, index) => Fault.Unless(block.ForAll(static load => load.IsFinite), GeometryReason.Range, block, index)).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = joints.Zip(travels.Add(travels[^1]), static (joint, travel) => double.Sign(joint.Span.Cross(travel))).Distinct().Strict()
           from sense in Fault.Unless(senses is [-1 or 1], GeometryReason.Shape, senses).Map(_ => senses[0])
           let span = double.Sign((middles[^1] - middles[0]).Real)
           let weight = blocks.Flatten().Sum(static load => Complex.Abs(load.Force))
           from loaded in (Fault.Unless(span is not 0, GeometryReason.Degenerate, (middles[0], middles[^1])), Fault.Unless(weight > 0d, GeometryReason.Degenerate, weight))
               .Apply(static (_, _) => unit).As()
           select new MasonryRing(joints, blocks, tolerance,
               (middles[0], joints.Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0]))), weight), (sense, span));

    // --- [THRUST]

    public Fin<ThrustLine> Thrust(double thrust, double start, double end)
        => Fault.Unless(double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end), GeometryReason.Range, (thrust, start, end))
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    public Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(CancellationToken token, Option<ThrustBand> band = default) {
        using HighsLpSolver solver = Solver();
        return from passed in Fault.Unless(solver.passLp(Program((double)band.IfNone(ThrustBand.MiddleThird), slack: false)) is not HighsStatus.kError, GeometryReason.Unsolved, Joints.Count)
               from least in Extreme(solver, HighsObjectiveSense.kMinimize, token)
               from greatest in Extreme(solver, HighsObjectiveSense.kMaximize, token)
               select (least, greatest);
    }

    public Fin<double> SafetyFactor(CancellationToken token) {
        using HighsLpSolver solver = Solver();
        return Try.lift(() => Brent.FindRootExpand(band => Margin(solver, band, token), 0d, 1d, accuracy: 1e-7, maxExpandIteratons: 24))
            .Run()
            .MapFail(error => token.IsCancellationRequested ? Errors.Cancelled : Fault.Of(GeometryReason.Unstable, Joints.Count, inner: error))
            .Map(static root => root switch {
                > 0d => 1d / root,
                _ => double.PositiveInfinity,
            });
    }

    public static Fin<double> Critical(Func<double, Fin<MasonryRing>> family, ParameterSpan span, ThrustBand band, double accuracy, CancellationToken token) {
        using HighsLpSolver solver = Solver();
        Func<double, double> margin = at => family(at).Map(ring => ring.Margin(solver, (double)band, token)).IfFail(double.NaN);
        return (Start: margin(span.Start), End: margin(span.End)) switch {
            _ when token.IsCancellationRequested => Errors.Cancelled,
            (_, not >= 0d) => Fault.Of(GeometryReason.Unstable, span),
            ( >= 0d, _) => span.Start,
            _ => Brent.TryFindRoot(margin, span.Start, span.End, accuracy, 100, out double root) ? root : Fault.Of(GeometryReason.Unsolved, span),
        };
    }

    private double Margin(HighsLpSolver solver, double band, CancellationToken token)
        => (solver.passLp(Program(band, slack: true)), solver.run(token)) is (not HighsStatus.kError, not HighsStatus.kError) && solver.GetModelStatus() is HighsModelStatus.kOptimal
            ? solver.getObjectiveValue()
            : double.NaN;

    private Fin<ThrustLine> Line(Complex start, Complex end, double horizontal)
        => Funicular.Carried(_loads, start, end, horizontal).Map(polygon => new ThrustLine(polygon, Crossings(polygon), _sides.Span * horizontal, Tolerance));

    private Seq<JointThrust> Crossings(Funicular polygon) {
        ReadOnlySpan<Joint> joints = Joints.AsSpan();
        ReadOnlySpan<int> before = _before.AsSpan();
        ReadOnlySpan<Complex> forces = polygon.Forces.AsSpan();
        ReadOnlySpan<Complex> vertices = polygon.Vertices.AsSpan();
        JointThrust[] crossings = new JointThrust[joints.Length];
        for (int at = 0; at < joints.Length; at++) {
            (Joint joint, Complex force) = (joints[at], forces[before[at]]);
            double normal = joint.Span.Cross(force);
            crossings[at] = new(joint, force, 2d * (vertices[before[at]] - joint.Intrados).Cross(force) / normal - 1d, _sides.Sense * normal / Complex.Abs(joint.Span));
        }

        return LanguageExt.Seq.create(crossings);
    }

    // --- [PROGRAM]

    private HighsModel Program(double band, bool slack) {
        (int columns, int rows) = (slack ? 4 : 3, 2 * Joints.Count);
        (double[] lower, double[] values) = (new double[rows], new double[rows * columns]);
        Rows(band, lower, values);
        return new HighsModel(
            colcost: slack ? [0d, 0d, 0d, 1d] : [_sides.Span, 0d, 0d],
            collower: [.. Enumerable.Repeat(double.NegativeInfinity, columns)],
            colupper: slack ? [double.PositiveInfinity, double.PositiveInfinity, double.PositiveInfinity, 1d] : [.. Enumerable.Repeat(double.PositiveInfinity, columns)],
            rowlower: lower,
            rowupper: [.. Enumerable.Repeat(double.PositiveInfinity, rows)],
            astart: [.. Enumerable.Sequence(0, (rows - 1) * columns, columns)],
            aindex: [.. Enumerable.Range(0, rows * columns).Select(cell => cell % columns)],
            avalue: values,
            a_format: HighsMatrixFormat.kRowwise,
            sense: slack ? HighsObjectiveSense.kMaximize : HighsObjectiveSense.kMinimize);
    }

    private void Rows(double band, Span<double> lower, Span<double> values) {
        ReadOnlySpan<Joint> joints = Joints.AsSpan();
        ReadOnlySpan<(Complex Force, double Moment)> carried = _carried.AsSpan();
        int columns = values.Length / lower.Length;
        for (int row = 0; row < lower.Length; row++) {
            (int side, Joint joint, (Complex force, double moment)) = (row % 2 is 0 ? _sides.Sense : -_sides.Sense, joints[row / 2], carried[row / 2]);
            Complex at = (joint.Intrados + joint.Span * ((1d - side * _sides.Sense * band) / 2d) - _scale.Origin) / _scale.Length;
            (lower[row], values[row * columns], values[row * columns + 1], values[row * columns + 2]) = (-side * (moment - at.Cross(force)), side * at.Imaginary, -side * at.Real, side);
            values[(row + 1) * columns - 1] = columns is 4 ? -1d : side;
        }
    }

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, CancellationToken token)
        => ((solver.changeObjectiveSense(sense), solver.run(token)) is (HighsStatus.kOk, not HighsStatus.kError) ? solver.GetModelStatus() : HighsModelStatus.kSolveError) switch {
            HighsModelStatus.kOptimal => Solution(solver.getSolution().colvalue).Map(static line => Some(line)),
            HighsModelStatus.kUnbounded or HighsModelStatus.kUnboundedOrInfeasible => Option<ThrustLine>.None,
            HighsModelStatus.kInfeasible => Fault.Of(GeometryReason.Unstable, Joints.Count),
            HighsModelStatus.kInterrupt or HighsModelStatus.kHighsInterrupt => Errors.Cancelled,
            var status => Fault.Of(GeometryReason.Unsolved, status),
        };

    private Fin<ThrustLine> Solution(double[] solved) {
        (Complex force, double moment) = (new Complex(solved[0], solved[1]), solved[2]);
        return Line(Crossing(Joints[0], _carried[0], force, moment), Crossing(Joints[^1], _carried[^1], force, moment), _scale.Weight * force.Real);
    }

    private Complex Crossing(Joint joint, (Complex Force, double Moment) carried, Complex force, double moment) {
        Complex total = force + carried.Force;
        return joint.Intrados + joint.Span * ((moment + carried.Moment - ((joint.Intrados - _scale.Origin) / _scale.Length).Cross(total)) / (joint.Span / _scale.Length).Cross(total));
    }

    private static HighsLpSolver Solver() {
        HighsLpSolver solver = new();
        solver.setBoolOptionValue("output_flag", 0);
        solver.setStringOptionValue("presolve", "off");
        solver.setIntOptionValue("threads", 1);
        return solver;
    }
}
