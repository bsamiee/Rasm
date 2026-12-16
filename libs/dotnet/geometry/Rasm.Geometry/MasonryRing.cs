using System.Numerics;
using Highs;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Joint(Complex Intrados, Complex Extrados) {
    public Complex Span => Extrados - Intrados;

    public Complex Middle => At(0d);

    public Complex At(double eccentricity) => Intrados + Span * ((1d + eccentricity) / 2d);
}

public readonly record struct JointThrust {
    internal JointThrust(Joint joint, Complex force, Complex vertex, int sense) {
        double normal = joint.Span.Cross(force);
        (Joint, Force, Normal) = (joint, force, sense * normal / Complex.Abs(joint.Span));
        Eccentricity = 2d * (vertex - joint.Intrados).Cross(force) / normal - 1d;
    }

    public Joint Joint { get; }
    public Complex Force { get; }
    public double Eccentricity { get; }
    public double Normal { get; }
    public Complex At => Joint.At(Eccentricity);

    internal bool Within(ThrustBand band, double tolerance)
        => Normal > 0d && (double.Abs(Eccentricity) - (double)band) * Complex.Abs(Joint.Span) / 2d <= tolerance;
}

[ValueObject<double>]
[ValidationError<GeometryError>]
public sealed partial class ThrustBand {
    public static readonly ThrustBand MiddleThird = Create(1d / 3d);
    public static readonly ThrustBand Ring = Create(1d);

    [MethodShape]
    public static Fin<ThrustBand> Validated(double value) => TryCreate(value, out ThrustBand? band, out GeometryError? fault) ? band : fault;

    static partial void ValidateFactoryArguments(ref GeometryError? validationError, ref double value)
        => validationError = value is > 0d and <= 1d ? null : new GeometryError.Range<double>(value);
}

public sealed record ThrustLine {
    private readonly double _tolerance;

    internal ThrustLine(Funicular polygon, Seq<JointThrust> joints, int direction, double tolerance)
        => (Polygon, Joints, Thrust, _tolerance) = (polygon, joints, direction * polygon.Horizontal, tolerance);

    public Funicular Polygon { get; }

    public Seq<JointThrust> Joints { get; }

    public double Thrust { get; }

    public Seq<(int Joint, JointThrust Thrust)> Departures(ThrustBand band)
        => Joints.Map(static (thrust, index) => (Joint: index, Thrust: thrust))
            .Filter(row => !row.Thrust.Within(band, _tolerance))
            .Strict();
}

public sealed record MasonryRing {
    private readonly Seq<Load> _loads;
    private readonly Seq<(Complex Force, double Moment)> _carried;
    private readonly Seq<(Joint Joint, int Before, Complex Middle, Complex Half, double Moment, double Shift)> _sections;
    private readonly (Complex Origin, double Length, double Weight) _scale;
    private readonly (int Sense, int Span) _sides;

    private MasonryRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance, (Complex Origin, double Length, double Weight) scale, (int Sense, int Span) sides) {
        (Joints, Blocks, Tolerance, _scale, _sides) = (joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), tolerance, scale, sides);
        _loads = Blocks.Flatten().Strict();
        _carried = Load.Resultants(_loads, scale);
        _sections = Joints.Zip(Blocks.Scan(0, static (count, block) => count + block.Count), (joint, before) => {
            Complex middle = (joint.Middle - scale.Origin) / scale.Length;
            Complex half = joint.Span / scale.Length / 2d;
            (Complex force, double moment) = _carried[before];
            return (joint, before, middle, half, moment - middle.Cross(force), half.Cross(force));
        }).Strict();
    }

    public Seq<Joint> Joints { get; }

    public Seq<Seq<Load>> Blocks { get; }

    public double Tolerance { get; }

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<MasonryRing> Validated(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance)
        => from valid in (guard<Error>(joints.Count >= 2 && blocks.Count == joints.Count - 1,
            () => new GeometryError.Cardinality<(int, int)>((joints.Count, blocks.Count))).ToFin(),
                guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(tolerance)).ToFin(),
                joints.Map((joint, index) => guard<Error>(Complex.IsFinite(joint.Intrados) && Complex.IsFinite(joint.Extrados) && Complex.IsFinite(joint.Span) && Complex.Abs(joint.Span) > tolerance,
                    () => new GeometryError.Degenerate<Joint>(joint, index)).ToFin())
                    .Traverse(identity).As(),
                blocks.Map(static (block, index) => guard<Error>(block.ForAll(static load => load.IsFinite),
                    () => new GeometryError.Range<Seq<Load>>(block, index)).ToFin()).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = joints.Zip(travels.Add(travels[^1]), static (joint, travel) => joint.Span.Cross(travel) switch { > 0d => 1, < 0d => -1, _ => 0 }).Distinct().Strict()
           from sense in guard<Error>(senses is [-1 or 1], () => new GeometryError.Shape<Seq<int>>(senses)).ToFin().Map(_ => senses[0])
           let span = double.Sign((middles[^1] - middles[0]).Real)
           let weight = blocks.Flatten().Sum(static load => Complex.Abs(load.Force))
           let length = joints.Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0])))
           from loaded in (guard<Error>(span is not 0, () => new GeometryError.Degenerate<(Complex, Complex)>((middles[0], middles[^1]))).ToFin(),
                   guard<Error>(weight is > 0d and < double.PositiveInfinity, () => new GeometryError.Degenerate<double>(weight)).ToFin(),
                   guard<Error>(length is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(length)).ToFin())
               .Apply(static (_, _, _) => unit).As()
           select new MasonryRing(joints, blocks, tolerance, (middles[0], length, weight), (sense, span));

    // --- [THRUST]

    public Fin<ThrustLine> Thrust(double thrust, double start, double end)
        => guard<Error>(double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end),
            () => new GeometryError.Range<(double, double, double)>((thrust, start, end))).ToFin()
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    public Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(CancellationToken token, Option<ThrustBand> band = default)
        => WithSolver(token, solver =>
            from loaded in Accepted(solver.passLp(Program((double)band.IfNone(ThrustBand.MiddleThird), _sides.Span)), token)
            from least in Extreme(solver, HighsObjectiveSense.kMinimize, token)
            from greatest in Extreme(solver, HighsObjectiveSense.kMaximize, token)
            select (least, greatest));

    public Fin<double> SafetyFactor(CancellationToken token, double accuracy = 1e-7, int maxExpansions = 24)
        => WithSolver(token, solver =>
            from valid in guard<Error>(accuracy is > 0d and < double.PositiveInfinity && maxExpansions >= 0,
                () => new GeometryError.Range<(double, int)>((accuracy, maxExpansions))).ToFin()
            from center in Margin(solver, 0d, token)
            from factor in center >= 0d ? Fin.Succ(double.PositiveInfinity) :
                Try.lift(() => Brent.FindRootExpand(
                        band => band <= 0d ? center : Margin(solver, band, token).ThrowIfFail(),
                        0d, 1d, accuracy: accuracy, maxExpandIteratons: maxExpansions))
                    .Run()
                    .MapFail(error => error.HasException<NonConvergenceException>() ? new GeometryError.Unstable<int>(Joints.Count, error) : error)
                    .Map(static band => band > 0d ? 1d / band : double.PositiveInfinity)
            select factor);

    public static Fin<double> Critical(Func<double, Fin<MasonryRing>> family, ParameterSpan span, ThrustBand band, double accuracy, CancellationToken token)
        => WithSolver(token, solver => {
            Fin<double> MarginAt(double at)
                => token.IsCancellationRequested ? Errors.Cancelled : family(at).Bind(ring => ring.Margin(solver, (double)band, token));

            return from valid in guard<Error>(accuracy is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(accuracy)).ToFin()
                   from start in MarginAt(span.Start)
                   from end in MarginAt(span.End)
                   from stable in guard<Error>(end >= 0d, () => new GeometryError.Unstable<ParameterSpan>(span)).ToFin()
                   from critical in start >= 0d ? Fin.Succ(span.Start) :
                       Try.lift(() => Brent.FindRoot(
                               at => at == span.Start ? start : at == span.End ? end : MarginAt(at).ThrowIfFail(),
                               span.Start, span.End, accuracy))
                           .Run()
                           .MapFail(error => error.HasException<NonConvergenceException>() ? new GeometryError.Unsolved<ParameterSpan>(span, error) : error)
                   select critical;
        });

    private Fin<ThrustLine> Line(Complex start, Complex end, double horizontal)
        => from polygon in Funicular.Carried(_loads, _carried, _scale, start, end, horizontal)
           let joints = _sections.Map(section => new JointThrust(section.Joint, polygon.Forces[section.Before], polygon.Vertices[section.Before], _sides.Sense)).Strict()
           select new ThrustLine(polygon, joints, _sides.Span, Tolerance);

    // --- [EQUILIBRIUM]

    private HighsModel Program(double band, double horizontalCost) {
        double[] costs = [horizontalCost, 0d, 0d];
        Seq<(int Sign, Complex At, double Lower)> rows = _sections.Bind(section => {
            Complex offset = section.Half * band;
            double shift = section.Shift * band;
            return Seq(
                (_sides.Sense, section.Middle - offset, -_sides.Sense * (section.Moment + shift)),
                (-_sides.Sense, section.Middle + offset, _sides.Sense * (section.Moment - shift)));
        }).Strict();
        return new HighsModel(
            colcost: costs,
            collower: [.. Enumerable.Repeat(double.NegativeInfinity, costs.Length)],
            colupper: [.. Enumerable.Repeat(double.PositiveInfinity, costs.Length)],
            rowlower: [.. rows.Map(static row => row.Lower)],
            rowupper: [.. Enumerable.Repeat(double.PositiveInfinity, rows.Count)],
            astart: [.. Enumerable.Sequence(0, (rows.Count - 1) * costs.Length, costs.Length)],
            aindex: [.. Enumerable.Range(0, rows.Count * costs.Length).Select(cell => cell % costs.Length)],
            avalue: [.. rows.Bind(static row => Seq(row.Sign * row.At.Imaginary, -row.Sign * row.At.Real, (double)row.Sign))],
            a_format: HighsMatrixFormat.kRowwise);
    }

    private Fin<double> Margin(HighsLpSolver solver, double band, CancellationToken token)
        => from passed in Accepted(solver.passLp(Program(band, 0d)), token)
           let rows = solver.getNumRow()
           from slack in Accepted(solver.addCol(-1d, double.NegativeInfinity, 1d, [.. Enumerable.Range(0, rows)], [.. Enumerable.Repeat(-1d, rows)]), token)
           from status in Solve(solver, token)
           from optimal in guard<Error>(status is HighsModelStatus.kOptimal, () => new GeometryError.Unsolved<HighsModelStatus>(status)).ToFin()
           let margin = -solver.getObjectiveValue()
           from finite in guard<Error>(double.IsFinite(margin), () => new GeometryError.Unsolved<double>(margin)).ToFin()
           select margin;

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, CancellationToken token)
        => from changed in Accepted(solver.changeObjectiveSense(sense), token)
           from status in Solve(solver, token)
           let solution = status is HighsModelStatus.kUnbounded ? Option<double[]>.None : Some(solver.getSolution().colvalue)
           from line in solution.Traverse(solved => {
                   Complex reaction = new(solved[0], solved[1]);
                   Complex Crossing(int index) {
                       (Joint joint, _, Complex middle, Complex half, double moment, double shift) = _sections[index];
                       return joint.At((solved[2] + moment - middle.Cross(reaction)) / (half.Cross(reaction) + shift));
                   }

                   return Line(Crossing(0), Crossing(_sections.Count - 1), _scale.Weight * reaction.Real);
               }).As()
           select line;

    // --- [SOLVER]

    private static Fin<Unit> Accepted(HighsStatus status, CancellationToken token)
        => token.IsCancellationRequested ? Errors.Cancelled : guard<Error>(status is not HighsStatus.kError, () => new GeometryError.Unsolved<HighsStatus>(status)).ToFin();

    private Fin<HighsModelStatus> Solve(HighsLpSolver solver, CancellationToken token)
        => from ran in Accepted(solver.run(token), token)
           from result in solver.GetModelStatus() switch {
               HighsModelStatus.kInterrupt or HighsModelStatus.kHighsInterrupt => Fin.Fail<HighsModelStatus>(Errors.Cancelled),
               HighsModelStatus.kInfeasible => Fin.Fail<HighsModelStatus>(new GeometryError.Unstable<int>(Joints.Count)),
               (HighsModelStatus.kOptimal or HighsModelStatus.kUnbounded) and var status => Fin.Succ(status),
               var status => Fin.Fail<HighsModelStatus>(new GeometryError.Unsolved<HighsModelStatus>(status)),
           }
           select result;

    private static Fin<T> WithSolver<T>(CancellationToken token, Func<HighsLpSolver, Fin<T>> solve) {
        using HighsLpSolver solver = new();
        return from quiet in Accepted(solver.setBoolOptionValue("output_flag", 0), token)
               from presolve in Accepted(solver.setStringOptionValue("presolve", "off"), token)
               from threads in Accepted(solver.setIntOptionValue("threads", 1), token)
               from result in solve(solver)
               select result;
    }
}
