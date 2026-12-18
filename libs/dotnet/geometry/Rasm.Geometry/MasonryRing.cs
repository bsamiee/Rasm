using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Highs;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Joint(Complex Intrados, Complex Extrados) {
    public Complex Span => Extrados - Intrados;

    public Complex Middle => At(0d);

    public Complex At(double eccentricity) => Intrados + Span * ((1d + eccentricity) / 2d);
}

public sealed record JointThrust {
    internal JointThrust(Joint joint, Complex force, double eccentricity, int sense, Seq<JointThrust> faces) {
        Complex span = joint.Span;
        double length = Complex.Abs(span);
        Complex contact = span / length;
        double shear = double.FusedMultiplyAdd(contact.Real, force.Real, contact.Imaginary * force.Imaginary);
        (Joint, Force, Eccentricity, Normal, Shear, HalfSpan) = (joint, force, eccentricity, sense * contact.Cross(force), shear, length / 2d);
        Faces = faces;
    }

    public Joint Joint { get; }
    public Complex Force { get; }
    public double Eccentricity { get; }
    public double Normal { get; }
    public double Shear { get; }
    public Seq<JointThrust> Faces { get; }
    internal double HalfSpan { get; }
    public double RequiredFriction => Faces.IsEmpty ? Normal > 0d ? double.Abs(Shear) / Normal : double.PositiveInfinity
        : Faces.Max(static face => face.RequiredFriction);
    public double EccentricOffset => Eccentricity * HalfSpan;
    public Complex At => Joint.At(Eccentricity);
    public double EdgeClearance => HalfSpan - double.Abs(EccentricOffset);
}

[ValueObject<double>]
[ValidationError<GeometryError>]
public sealed partial class ThrustBand {
    public static readonly ThrustBand MiddleThird = Create(1d / 3d);
    public static readonly ThrustBand Ring = Create(1d);

    [MethodShape]
    public static Fin<ThrustBand> Validated(double value) => TryCreate(value, out ThrustBand? band, out GeometryError? fault) ? band : fault;

    static partial void ValidateFactoryArguments(ref GeometryError? validationError, ref double value) => validationError = value is > 0d and <= 1d ? null : new GeometryError.Range<double>(value);
}

public sealed record ThrustLine {
    private readonly double _tolerance;

    internal ThrustLine(Funicular polygon, Seq<(JointThrust Joint, int Before)> crossings, int direction, double tolerance) {
        (Polygon, Joints, Thrust, _tolerance) = (polygon, crossings.Map(static crossing => crossing.Joint).Strict(), direction * polygon.Horizontal, tolerance);
        Complex[] vertices = [.. polygon.Vertices];
        Paths = crossings.Zip(crossings.Tail, (start, end) =>
            Seq<Complex>([start.Joint.At, .. vertices.AsSpan(start.Before + 1, end.Before - start.Before), end.Joint.At])).Strict();
    }

    public Funicular Polygon { get; }

    public Seq<JointThrust> Joints { get; }

    public Seq<Seq<Complex>> Paths { get; }

    public double Thrust { get; }

    public double RequiredFriction => Joints.Max(static joint => joint.RequiredFriction);

    public bool Contains(JointThrust joint, ThrustBand band)
        => Fits(joint, band) && joint.Faces.ForAll(face => Fits(face, band));

    private bool Fits(JointThrust joint, ThrustBand band)
        => joint.Normal > 0d && (double.Abs(joint.Eccentricity) - (double)band) * joint.HalfSpan <= _tolerance;

    public Seq<(int Joint, JointThrust Thrust)> Departures(ThrustBand band)
        => Joints.Map(static (thrust, index) => (Joint: index, Thrust: thrust))
            .Filter(row => !Contains(row.Thrust, band))
            .Strict();
}

public closed record ThrustAssessment(double SafetyFactor) {
    public sealed record Compression(ThrustLine Line, ThrustBand Band, ThrustLine Least, Option<ThrustLine> Greatest, double SafetyFactor)
        : ThrustAssessment(SafetyFactor);
    public sealed record Departure(ThrustLine Trial, double SafetyFactor) : ThrustAssessment(SafetyFactor);
}

public sealed record MasonryRing {
    private const double SolverFeasibility = 1e-10;
    private const double CompressionResolution = 10d * SolverFeasibility;
    private readonly Seq<Load> _loads;
    private readonly Seq<(Complex Force, double Moment)> _carried;
    private sealed record Section(Joint Joint, int Before, Complex Middle, Complex UnitHalf, double Moment, double Shift, double Scale);
    private readonly Seq<(Section Center, Seq<Section> Faces)> _beds;
    private readonly Seq<Section> _sections;
    private readonly (Complex Origin, double Length, double Weight) _scale;
    private readonly (int Sense, int Span) _sides;
    private readonly double[] _rowUpper;
    private readonly int[] _aStart;
    private readonly int[] _aIndex;

    private MasonryRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, Seq<Seq<Joint>> faces, double tolerance, (Complex Origin, double Length, double Weight) scale, (int Sense, int Span) sides) {
        (Joints, Blocks, Faces, Tolerance, _scale, _sides) = (joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), faces, tolerance, scale, sides);
        _loads = Blocks.Flatten().Strict();
        _carried = Load.Resultants(_loads, scale);
        _beds = Joints.Zip(Blocks.Scan(0, static (count, block) => count + block.Count))
            .Map((bed, ordinal) => (Center: Measure(bed.First, bed.Second),
                Faces: faces.At(ordinal).IfNone([]).Map(face => Measure(face, bed.Second)).Strict())).Strict();
        _sections = _beds.Bind(static bed => bed.Center.Cons(bed.Faces)).Strict();
        int rows = _sections.Count * 3;
        _rowUpper = [.. Enumerable.Repeat(double.PositiveInfinity, rows)];
        _aStart = [.. Enumerable.Sequence(0, (rows - 1) * 4, 4)];
        _aIndex = [.. Enumerable.Range(0, rows * 4).Select(static cell => cell % 4)];

        Section Measure(Joint joint, int before) {
            Complex middle = (joint.Middle - scale.Origin) / scale.Length;
            Complex half = joint.Span / scale.Length / 2d;
            double invLength = 1d / Complex.Abs(half);
            (Complex force, double moment) = _carried[before];
            return new(joint, before, middle * invLength, half * invLength, (moment - middle.Cross(force)) * invLength, half.Cross(force) * invLength, invLength);
        }
    }

    public Seq<Joint> Joints { get; }

    public Seq<Seq<Load>> Blocks { get; }

    public Seq<Seq<Joint>> Faces { get; }

    public double Tolerance { get; }

    public Complex Resultant => _scale.Weight * _carried[^1].Force;

    public bool Equals([NotNullWhen(true)] MasonryRing? other) => other is not null && Tolerance == other.Tolerance && Joints == other.Joints
        && Blocks == other.Blocks && Faces == other.Faces;

    public override int GetHashCode() => HashCode.Combine(Joints, Blocks, Faces, Tolerance);

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<MasonryRing> Validated(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance, Seq<Seq<Joint>> faces = default)
        => from valid in (guard<Error>(joints.Count >= 2 && blocks.Count == joints.Count - 1 && (faces.IsEmpty || faces.Count == joints.Count),
            () => new GeometryError.Cardinality<(int, int)>((joints.Count, blocks.Count))).ToFin(),
                guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(tolerance)).ToFin(),
                (joints + faces.Flatten()).Map((joint, index) => guard<Error>(
                    Complex.IsFinite(joint.Intrados) && Complex.IsFinite(joint.Extrados) && Complex.IsFinite(joint.Span) && Complex.Abs(joint.Span) > tolerance,
                    () => new GeometryError.Degenerate<Joint>(joint, index)).ToFin())
                    .Traverse(identity).As(),
                blocks.Map(static (block, index) => guard<Error>(block.ForAll(static load => load.IsFinite),
                    () => new GeometryError.Range<Seq<Load>>(block, index)).ToFin()).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = joints.Zip(travels.Add(travels[^1])).Map((bed, ordinal) =>
               bed.First.Cons(faces.At(ordinal).IfNone([])).Map(joint =>
                   (joint.Span / Complex.Abs(joint.Span)).Cross(bed.Second / Complex.Abs(bed.Second)) switch { > 0d => 1, < 0d => -1, _ => 0 })).Flatten().Distinct().Strict()
           from sense in guard<Error>(senses is [-1 or 1], () => new GeometryError.Shape<Seq<int>>(senses)).ToFin().Map(_ => senses[0])
           let span = double.Sign((middles[^1] - middles[0]).Real)
           let weight = blocks.Flatten().Sum(static load => Complex.Abs(load.Force))
           let length = (joints + faces.Flatten()).Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0])))
           from loaded in (guard<Error>(span is not 0, () => new GeometryError.Degenerate<(Complex, Complex)>((middles[0], middles[^1]))).ToFin(),
                   guard<Error>(weight is > 0d and < double.PositiveInfinity, () => new GeometryError.Degenerate<double>(weight)).ToFin(),
                   guard<Error>(length is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(length)).ToFin())
               .Apply(static (_, _, _) => unit).As()
           let ring = new MasonryRing(joints, blocks, faces.Map(static row => row.Strict()).Strict(), tolerance, (middles[0], length, weight), (sense, span))
           from finite in guard<Error>(ring._carried.ForAll(static row => Complex.IsFinite(row.Force) && double.IsFinite(row.Moment))
               && ring._sections.ForAll(static row => Complex.IsFinite(row.Middle) && Complex.IsFinite(row.UnitHalf) && double.IsFinite(row.Moment)
                   && double.IsFinite(row.Shift) && double.IsFinite(row.Scale)),
               () => new GeometryError.Range<(double, double)>((length, weight))).ToFin()
           select ring;

    // --- [THRUST]

    public Fin<ThrustLine> Thrust(double thrust, double start, double end)
        => guard<Error>(double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end),
            () => new GeometryError.Range<(double, double, double)>((thrust, start, end))).ToFin()
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    public Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(CancellationToken token, Option<ThrustBand> band = default)
        => WithSolver(solver => Range(solver, band.IfNone(ThrustBand.MiddleThird), token), token);

    private Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => from loaded in Constrain(solver, (double)band, token)
           from least in Extreme(solver, HighsObjectiveSense.kMinimize, band, token)
           from greatest in Extreme(solver, HighsObjectiveSense.kMaximize, band, token)
           select (least, greatest);

    public Fin<Option<ThrustLine>> LeastThrust(ThrustBand band, CancellationToken token)
        => WithSolver(solver => LeastThrust(solver, band, token), token);

    public Fin<Option<(ThrustBand Band, ThrustLine Line)>> LeastThrust(Seq<ThrustBand> bands, CancellationToken token)
        => WithSolver(solver => LeastThrust(solver, bands, token), token);

    private Fin<Option<(ThrustBand Band, ThrustLine Line)>> LeastThrust(HighsLpSolver solver, Seq<ThrustBand> bands, CancellationToken token)
        => bands.FoldWhileM(
            Option<(ThrustBand Band, ThrustLine Line)>.None,
            (_, band) => LeastThrust(solver, band, token).Map(line => line.Map(held => (Band: band, Line: held))),
            static pair => pair.State.IsNone).As();

    private Fin<Option<ThrustLine>> LeastThrust(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => Constrain(solver, (double)band, token)
            .Bind(_ => Extreme(solver, HighsObjectiveSense.kMinimize, band, token))
            .BindFail(static error => error.IsType<GeometryError.Unstable<int>>() ? Option<ThrustLine>.None : error);

    public Fin<ThrustLine> Closest(CancellationToken token, double accuracy = 1e-7)
        => WithSolver(solver => Narrowest(solver, accuracy, token).Bind(band => Closest(solver, band, accuracy, token)), token);

    private Fin<ThrustLine> Closest(HighsLpSolver solver, double band, double accuracy, CancellationToken token) {
        double widened = band + double.Max(accuracy, band * accuracy);
        return (from loaded in Constrain(solver, widened, token)
                from status in Solve(solver, token)
                from optimal in guard<Error>(status is HighsModelStatus.kOptimal, () => new GeometryError.Unstable<int>(Joints.Count)).ToFin()
                from resolved in Resolved(solver.getSolution().colvalue)
                select resolved).BindFail(error => error.IsType<GeometryError.Unstable<int>>()
            ? Relaxed(solver, widened, token).Bind(_ => Resolved(solver.getSolution().colvalue))
            : error);
    }

    public Fin<ThrustAssessment> Assess(Seq<ThrustBand> preferred, CancellationToken token, double accuracy = 1e-7)
        => WithSolver(solver =>
            from least in LeastThrust(solver, preferred.Add(ThrustBand.Ring).Distinct().Strict(), token)
            from narrowest in Narrowest(solver, accuracy, token)
            let factor = Factor(narrowest)
            from assessed in least.Match(
                Some: held => Range(solver, ThrustBand.Ring, token).Bind(full =>
                    full.Least.ToFin(new GeometryError.Unsolved<ThrustBand>(ThrustBand.Ring)).Map<ThrustAssessment>(low =>
                        new ThrustAssessment.Compression(held.Line, held.Band, low, full.Greatest, factor))),
                None: () => Closest(solver, narrowest, accuracy, token).Map<ThrustAssessment>(line => new ThrustAssessment.Departure(line, factor)))
            select assessed, token);

    public Fin<double> SafetyFactor(CancellationToken token, double accuracy = 1e-7)
        => WithSolver(solver => Narrowest(solver, accuracy, token).Map(Factor), token);

    private static double Factor(double band) => band > 0d ? 1d / band : double.PositiveInfinity;

    public static Fin<double> Critical(Func<double, Fin<MasonryRing>> family, ParameterSpan span, ThrustBand band, double accuracy, CancellationToken token)
        => WithSolver(solver => {
            Fin<double> MarginAt(double at) => token.IsCancellationRequested ? Errors.Cancelled : family(at).Bind(ring => ring.Margin(solver, (double)band, token));
            return from valid in guard<Error>(accuracy is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(accuracy)).ToFin()
                   from start in MarginAt(span.Start)
                   from critical in start >= 0d
                       ? Fin.Succ(span.Start)
                       : from end in MarginAt(span.End)
                         from stable in guard<Error>(end >= 0d, () => new GeometryError.Unstable<ParameterSpan>(span)).ToFin()
                         from found in Root(MarginAt, (At: span.Start, Value: start), (At: span.End, Value: end), accuracy, token)
                         select found
                   select critical;
        }, token);

    private Fin<double> Narrowest(HighsLpSolver solver, double accuracy, CancellationToken token) {
        Fin<double> At(double band) => Margin(solver, band, token);

        Fin<double> BeyondRing(double unitMargin) {
            int count = _sections.Count;
            int sense = _sides.Sense;
            HighsModel compression = new(
                colcost: [0d, 0d, -1d],
                collower: [double.NegativeInfinity, double.NegativeInfinity, double.NegativeInfinity],
                colupper: [double.PositiveInfinity, double.PositiveInfinity, 1d],
                rowlower: [.. _sections.Map(section => -sense * section.Shift)],
                rowupper: [.. Enumerable.Repeat(double.PositiveInfinity, count)],
                astart: [.. Enumerable.Sequence(0, (count - 1) * 3, 3)],
                aindex: [.. Enumerable.Range(0, count * 3).Select(static cell => cell % 3)],
                avalue: [.. _sections.Bind(section => Seq(-sense * section.UnitHalf.Imaginary, sense * section.UnitHalf.Real, -1d))],
                a_format: HighsMatrixFormat.kRowwise);
            return from loaded in Accepted(solver.passLp(compression), token)
                   from status in Solve(solver, token)
                   from optimal in guard<Error>(status is HighsModelStatus.kOptimal && -solver.getObjectiveValue() >= CompressionResolution,
                       () => new GeometryError.Unstable<int>(Joints.Count)).ToFin()
                   let solution = solver.getSolution().colvalue
                   let reaction = new Complex(solution[0], solution[1])
                   let joints = _sections.Map(section => (
                       Normal: sense * (section.UnitHalf.Cross(reaction) + section.Shift),
                       Residual: section.Moment - section.Middle.Cross(reaction),
                       section.Scale)).Strict()
                   from compressed in guard<Error>(joints.ForAll(static row => row.Normal > 0d && double.IsFinite(row.Normal) && double.IsFinite(row.Residual)),
                       () => new GeometryError.Unstable<int>(Joints.Count)).ToFin()
                   let bounds = joints.Map(static row => row.Residual / row.Scale).Fold(
                       (Low: double.PositiveInfinity, High: double.NegativeInfinity),
                       static (range, value) => (double.Min(range.Low, value), double.Max(range.High, value)))
                   let moment = -double.Lerp(bounds.Low, bounds.High, 0.5d)
                   let upper = joints.Max(row => double.Abs(moment * row.Scale + row.Residual) / row.Normal)
                   let outside = double.Max(1d, upper) * 2d
                   from finite in guard<Error>(double.IsFinite(outside), () => new GeometryError.Unsolved<double>(upper)).ToFin()
                   from margin in At(outside)
                   from feasible in guard<Error>(margin >= 0d, () => new GeometryError.Unsolved<double>(outside)).ToFin()
                   from band in Root(At, (1d, unitMargin), (outside, margin), accuracy, token)
                   select band;
        }

        return from valid in guard<Error>(accuracy is > 0d and < double.PositiveInfinity, () => new GeometryError.Range<double>(accuracy)).ToFin()
               from center in At(0d)
               from band in center >= 0d
                   ? 0d
                   : At(1d).Bind(unitMargin => unitMargin >= 0d ? Root(At, (0d, center), (1d, unitMargin), accuracy, token) : BeyondRing(unitMargin))
               select band;
    }

    private static Fin<double> Root(
        Func<double, Fin<double>> evaluate, (double At, double Value) low, (double At, double Value) high,
        double accuracy, CancellationToken token) {
        Fin<double> Sample(double at) => at <= low.At ? low.Value : at >= high.At ? high.Value : evaluate(at);

        Fin<double> Bisect(double lo, double hi) {
            double mid = double.Lerp(lo, hi, 0.5d);
            Fin<double> Half(double value) => value >= 0d ? Bisect(lo, mid) : Bisect(mid, hi);
            return hi - lo <= accuracy || mid == lo || mid == hi ? hi : evaluate(mid).Bind(Half);
        }

        Fin<double> Confirm(double found)
            => found <= low.At || found >= high.At
                ? Bisect(low.At, high.At)
                : from value in evaluate(found)
                  let neighbor = value >= 0d ? double.Max(low.At, found - accuracy) : double.Min(high.At, found + accuracy)
                  from other in Sample(neighbor)
                  from settled in (value >= 0d, other >= 0d) switch {
                      (true, false) => found,
                      (true, true) => Bisect(low.At, neighbor),
                      (false, true) => neighbor,
                      (false, false) => Bisect(neighbor, high.At),
                  }
                  select settled;

        return high.At - low.At <= accuracy
            ? high.At
            : Try.lift(() => Brent.FindRoot(at => Sample(at).ThrowIfFail(), low.At, high.At, accuracy / 2d)).Run()
                .Match(
                    Succ: Confirm,
                    Fail: error => token.IsCancellationRequested ? Errors.Cancelled
                        : error.HasException<NonConvergenceException>() ? Bisect(low.At, high.At)
                        : error);
    }

    private Fin<ThrustLine> Line(Complex start, Complex end, double horizontal)
        => from polygon in Funicular.Carried(_loads, _carried, _scale, start, end, horizontal)
           let reaction = polygon.Start.Force / _scale.Weight
           let joints = Crossings(reaction, ((start - _scale.Origin) / _scale.Length).Cross(reaction))
           from crossed in guard<Error>(joints.ForAll(static crossing => Complex.IsFinite(crossing.Joint.At)),
               () => new GeometryError.Unsolved<int>(Joints.Count)).ToFin()
           select new ThrustLine(polygon, joints, _sides.Span, Tolerance + _scale.Length * SolverFeasibility);

    private Seq<(JointThrust Joint, int Before)> Crossings(Complex reaction, double moment)
        => _beds.Map(bed => (
            Joint: ReadJoint(bed.Center, reaction, moment, bed.Faces.Map(face => ReadJoint(face, reaction, moment, [])).Strict()),
            bed.Center.Before)).Strict();

    private JointThrust ReadJoint(Section section, Complex reaction, double moment, Seq<JointThrust> faces)
        => new(section.Joint, _scale.Weight * (reaction + _carried[section.Before].Force),
            (moment * section.Scale + section.Moment - section.Middle.Cross(reaction)) / (section.UnitHalf.Cross(reaction) + section.Shift), _sides.Sense, faces);

    // --- [EQUILIBRIUM]

    private HighsModel Program(double band, Option<double> horizontalCost)
        => new(
            colcost: [horizontalCost.IfNone(0d), 0d, 0d, horizontalCost.IsSome ? 0d : -1d],
            collower: [double.NegativeInfinity, double.NegativeInfinity, double.NegativeInfinity, horizontalCost.IsSome ? 0d : double.NegativeInfinity],
            colupper: [double.PositiveInfinity, double.PositiveInfinity, double.PositiveInfinity, horizontalCost.IsSome ? 0d : 1d],
            rowlower: [.. _sections.AsEnumerable().SelectMany(section => new[] {
                -_sides.Sense * (section.Moment + section.Shift * band),
                _sides.Sense * (section.Moment - section.Shift * band),
                CompressionResolution - _sides.Sense * section.Shift,
            })],
            rowupper: _rowUpper,
            astart: _aStart,
            aindex: _aIndex,
            avalue: [.. _sections.AsEnumerable().SelectMany(section => Coefficients(section, band, _sides.Sense))],
            a_format: HighsMatrixFormat.kRowwise);

    private static double[] Coefficients(Section section, double band, int sense) {
        Complex offset = section.UnitHalf * band;
        Complex low = sense * (section.Middle - offset);
        Complex high = sense * (section.Middle + offset);
        Complex normal = sense * section.UnitHalf;
        double moment = sense * section.Scale;
        return [low.Imaginary, -low.Real, moment, -1d, -high.Imaginary, high.Real, -moment, -1d, -normal.Imaginary, normal.Real, 0d, 0d];
    }

    private Fin<Unit> Relaxed(HighsLpSolver solver, double band, CancellationToken token)
        => from passed in Accepted(solver.passLp(Program(band, None)), token)
           from status in Solve(solver, token)
           from optimal in guard<Error>(status is HighsModelStatus.kOptimal, () => new GeometryError.Unsolved<HighsModelStatus>(status)).ToFin()
           select unit;

    private Fin<Unit> Constrain(HighsLpSolver solver, double band, CancellationToken token)
        => Accepted(solver.passLp(Program(band, Some((double)_sides.Span))), token);

    private Fin<double> Margin(HighsLpSolver solver, double band, CancellationToken token)
        => Relaxed(solver, band, token).Bind<double>(_ => -solver.getObjectiveValue() switch {
            > double.NegativeInfinity and < double.PositiveInfinity and var margin => margin,
            var margin => new GeometryError.Unsolved<double>(margin),
        });

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, ThrustBand band, CancellationToken token)
        => from changed in Accepted(solver.changeObjectiveSense(sense), token)
           from status in Solve(solver, token)
           from line in (status is HighsModelStatus.kUnbounded ? Option<double[]>.None : Some(solver.getSolution().colvalue)).Traverse(solution =>
               Resolved(solution).Bind(held => guard<Error>(held.Joints.ForAll(joint => held.Contains(joint, band)),
                   () => new GeometryError.Unsolved<ThrustBand>(band)).ToFin().Map(_ => held))).As()
           select line;

    private Fin<ThrustLine> Resolved(double[] solution) {
        Complex reaction = new(solution[0], solution[1]);
        double moment = solution[2];
        Seq<(JointThrust Joint, int Before)> joints = Crossings(reaction, moment);
        return from compressed in guard<Error>(joints.ForAll(static crossing =>
                   crossing.Joint.Normal is > 0d and < double.PositiveInfinity && Complex.IsFinite(crossing.Joint.At) && Complex.IsFinite(crossing.Joint.Force)),
                   () => new GeometryError.Unsolved<int>(Joints.Count)).ToFin()
               from polygon in Funicular.Balanced(_loads, _carried, _scale, joints[0].Joint.At, joints[^1].Joint.At, reaction, moment)
               select new ThrustLine(polygon, joints, _sides.Span, Tolerance + _scale.Length * SolverFeasibility);
    }

    // --- [SOLVER]

    private static Fin<Unit> Accepted(HighsStatus status, CancellationToken token)
        => token.IsCancellationRequested ? Errors.Cancelled : guard<Error>(status is not HighsStatus.kError, () => new GeometryError.Unsolved<HighsStatus>(status)).ToFin();

    private Fin<HighsModelStatus> Solve(HighsLpSolver solver, CancellationToken token)
        => Accepted(solver.run(token), token).Bind<HighsModelStatus>(_ => solver.GetModelStatus() switch {
            HighsModelStatus.kInterrupt or HighsModelStatus.kHighsInterrupt => Errors.Cancelled,
            HighsModelStatus.kInfeasible => new GeometryError.Unstable<int>(Joints.Count),
            (HighsModelStatus.kOptimal or HighsModelStatus.kUnbounded) and var status => status,
            var status => new GeometryError.Unsolved<HighsModelStatus>(status),
        });

    private static Fin<T> WithSolver<T>(Func<HighsLpSolver, Fin<T>> solve, CancellationToken token) {
        using HighsLpSolver solver = new();
        return from quiet in Accepted(solver.setBoolOptionValue("output_flag", 0), token)
               from presolve in Accepted(solver.setStringOptionValue("presolve", "off"), token)
               from threads in Accepted(solver.setIntOptionValue("threads", 1), token)
               from entries in Accepted(solver.setDoubleOptionValue("small_matrix_value", SolverFeasibility / 10d), token)
               from primal in Accepted(solver.setDoubleOptionValue("primal_feasibility_tolerance", SolverFeasibility), token)
               from dual in Accepted(solver.setDoubleOptionValue("dual_feasibility_tolerance", SolverFeasibility), token)
               from result in solve(solver)
               select result;
    }
}
