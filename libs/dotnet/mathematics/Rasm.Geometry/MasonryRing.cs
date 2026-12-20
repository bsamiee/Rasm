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
[ValidationError<GeometryReason>]
public sealed partial class ThrustBand {
    public static readonly ThrustBand MiddleThird = Create(1d / 3d);
    public static readonly ThrustBand Ring = Create(1d);

    [MethodShape]
    public static Fin<ThrustBand> Validated(double value) => TryCreate(value, out ThrustBand? band, out GeometryReason? fault) ? band : fault;

    static partial void ValidateFactoryArguments(ref GeometryReason? validationError, ref double value) => validationError = value is > 0d and <= 1d ? null : new GeometryReason.Range<double>(value);
}

public sealed record ThrustLine {
    private readonly double _tolerance;

    internal ThrustLine(Funicular polygon, Seq<(JointThrust Joint, int Before)> crossings, int direction, double tolerance) {
        (Polygon, Joints, Thrust, _tolerance) = (polygon, crossings.Map(static crossing => crossing.Joint).Strict(), direction * polygon.Horizontal, tolerance);
        Paths = crossings.Zip(crossings.Tail, (start, end) =>
            start.Joint.At.Cons(polygon.Vertices.Skip(start.Before + 1).Take(end.Before - start.Before)).Add(end.Joint.At)).Strict();
    }

    public Funicular Polygon { get; }

    public Seq<JointThrust> Joints { get; }

    public Seq<Seq<Complex>> Paths { get; }

    public double Thrust { get; }

    public double RequiredFriction => Joints.Max(static joint => joint.RequiredFriction);

    public double Eccentricity => Joints.Bind(static joint => joint.Cons(joint.Faces)).Max(static joint => joint.Normal switch {
        > 0d => double.Abs(joint.Eccentricity),
        _ => double.PositiveInfinity,
    });

    public double SafetyFactor => Factor(Eccentricity);

    internal static double Factor(double band) => band switch {
        > 0d => 1d / band,
        _ => double.PositiveInfinity,
    };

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
    private static readonly Func<int, (double Moment, double Shift, double Slack)> s_unloaded = static _ => (0d, 0d, 1d);
    private readonly Loading _loading;
    private readonly Seq<(Section Center, Seq<Section> Faces)> _beds;
    private readonly Seq<Section> _sections;
    private readonly (int Sense, int Span) _sides;
    private readonly double[] _rowUpper;
    private readonly int[] _aStart;
    private readonly int[] _aIndex;

    private MasonryRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, Seq<Seq<Joint>> faces, double tolerance, Loading loading,
        Seq<(Section Center, Seq<Section> Faces)> beds, (int Sense, int Span) sides) {
        (Joints, Blocks, Faces, Tolerance, _loading, _beds, _sides) = (joints, blocks, faces, tolerance, loading, beds, sides);
        _sections = beds.Bind(static bed => bed.Center.Cons(bed.Faces)).Strict();
        _rowUpper = [.. Enumerable.Repeat(double.PositiveInfinity, _sections.Count * 3)];
        _aStart = [.. Enumerable.Sequence(0, (_sections.Count * 3 - 1) * 4, 4)];
        _aIndex = [.. Enumerable.Range(0, _sections.Count * 12).Select(static cell => cell % 4)];
    }

    private sealed record Section(Joint Joint, int Bed, int Before, Complex Middle, Complex UnitHalf, double Reach) {
        public (double Moment, double Shift) Dead { get; init; }

        public bool IsFinite => Complex.IsFinite(Middle) && Complex.IsFinite(UnitHalf) && double.IsFinite(Reach)
            && double.IsFinite(Dead.Moment) && double.IsFinite(Dead.Shift);

        public static Section Of(Loading loading, Joint joint, int bed, int before) {
            Complex half = joint.Span / loading.Length / 2d;
            double reach = 1d / Complex.Abs(half);
            Section section = new(joint, bed, before, loading.Local(joint.Middle) * reach, half * reach, reach);
            return section with { Dead = section.Terms(loading.Carried[before]) };
        }

        public (double Moment, double Shift) Terms((Complex Force, double Moment) carried)
            => (carried.Moment * Reach - Middle.Cross(carried.Force), UnitHalf.Cross(carried.Force));

        public double Normal(Complex reaction) => UnitHalf.Cross(reaction) + Dead.Shift;

        public double Bending((Complex Reaction, double Moment) state) => state.Moment * Reach + Dead.Moment - Middle.Cross(state.Reaction);
    }

    private closed record Lever {
        public sealed record Thrust : Lever;
        public sealed record Slack : Lever;
        public sealed record Factor(Seq<(double Moment, double Shift)> Live) : Lever;
    }

    private sealed record Trial(double Margin, double Band, (Complex Reaction, double Moment) State);

    public Seq<Joint> Joints { get; }

    public Seq<Seq<Load>> Blocks { get; }

    public Seq<Seq<Joint>> Faces { get; }

    public double Tolerance { get; }

    public Complex Resultant => _loading.Weight * _loading.Carried[^1].Force;

    private double Precision => Tolerance + _loading.Length * SolverFeasibility;

    public bool Equals([NotNullWhen(true)] MasonryRing? other) => other is not null && Tolerance == other.Tolerance && Joints == other.Joints
        && Blocks == other.Blocks && Faces == other.Faces;

    public override int GetHashCode() => HashCode.Combine(Joints, Blocks, Faces, Tolerance);

    // --- [CONSTRUCTION]

    [MethodShape]
    public static Fin<MasonryRing> Validated(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance, Seq<Seq<Joint>> faces = default)
        => from valid in (guard<Error>(joints.Count >= 2 && blocks.Count == joints.Count - 1 && (faces.IsEmpty || faces.Count == joints.Count),
                       () => new GeometryReason.Cardinality<(int, int)>((joints.Count, blocks.Count))).ToFin(),
                   guard<Error>(tolerance is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(tolerance)).ToFin(),
                   (joints + faces.Flatten()).Map((joint, index) => guard<Error>(
                       Complex.IsFinite(joint.Intrados) && Complex.IsFinite(joint.Extrados) && Complex.IsFinite(joint.Span) && Complex.Abs(joint.Span) > tolerance,
                       () => new GeometryReason.Degenerate<Joint>(joint, index)).ToFin())
                       .Traverse(identity).As(),
                   blocks.Map(static (block, index) => guard<Error>(block.ForAll(static load => load.IsFinite),
                       () => new GeometryReason.Range<Seq<Load>>(block, index)).ToFin()).Traverse(identity).As())
               .Apply(static (_, _, _, _) => unit).As()
           let sides = joints.Map((joint, ordinal) => (Center: joint, Faces: faces.At(ordinal).IfNone([]).Strict())).Strict()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = sides.Zip(travels.Add(travels[^1])).Bind(static bed => bed.First.Center.Cons(bed.First.Faces)
               .Map(joint => Orientation((joint.Span / Complex.Abs(joint.Span)).Cross(bed.Second / Complex.Abs(bed.Second))))).Distinct().Strict()
           from sense in guard<Error>(senses is [-1 or 1], () => new GeometryReason.Shape<Seq<int>>(senses)).ToFin().Map(_ => senses[0])
           let span = Orientation((middles[^1] - middles[0]).Real)
           let weight = blocks.Flatten().Sum(static load => Complex.Abs(load.Force))
           let length = (joints + faces.Flatten()).Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0])))
           from loaded in (guard<Error>(span is not 0, () => new GeometryReason.Degenerate<(Complex, Complex)>((middles[0], middles[^1]))).ToFin(),
                   guard<Error>(weight is > 0d and < double.PositiveInfinity, () => new GeometryReason.Degenerate<double>(weight)).ToFin(),
                   guard<Error>(length is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(length)).ToFin())
               .Apply(static (_, _, _) => unit).As()
           let loading = new Loading(blocks.Flatten().Strict(), middles[0], length, weight)
           let before = Before(blocks)
           let beds = sides.Map((side, ordinal) => (
               Center: Section.Of(loading, side.Center, ordinal, before[ordinal]),
               Faces: side.Faces.Map(face => Section.Of(loading, face, ordinal, before[ordinal])).Strict())).Strict()
           from finite in guard<Error>(loading.Carried.ForAll(static row => Complex.IsFinite(row.Force) && double.IsFinite(row.Moment))
                   && beds.ForAll(static bed => bed.Center.IsFinite && bed.Faces.ForAll(static face => face.IsFinite)),
               () => new GeometryReason.Range<(double, double)>((length, weight))).ToFin()
           select new MasonryRing(joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), faces.Map(static row => row.Strict()).Strict(),
               tolerance, loading, beds, (sense, span));

    private static Seq<int> Before(Seq<Seq<Load>> blocks) => blocks.Scan(0, static (count, block) => count + block.Count).Strict();

    private static int Orientation(double value) => value switch {
        > 0d => 1,
        < 0d => -1,
        _ => 0,
    };

    // --- [THRUST]

    public Fin<ThrustLine> Thrust(double thrust, double start, double end)
        => guard<Error>(double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end),
            () => new GeometryReason.Range<(double, double, double)>((thrust, start, end))).ToFin()
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    public Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(CancellationToken token, Option<ThrustBand> band = default)
        => WithSolver(solver => Range(solver, band.IfNone(ThrustBand.Ring), token), token);

    private Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => from posed in Posed(solver, (double)band, new Lever.Thrust(), token)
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
        => Posed(solver, (double)band, new Lever.Thrust(), token)
            .Bind(_ => Extreme(solver, HighsObjectiveSense.kMinimize, band, token))
            .BindFail(static error => error.IsType<GeometryReason.Unstable<int>>() ? Option<ThrustLine>.None : error);

    public Fin<ThrustLine> Closest(CancellationToken token, double accuracy = 1e-7)
        => WithSolver(solver => Narrowest(solver, accuracy, token).Bind(narrowest => Resolved(narrowest.State)), token);

    public Fin<ThrustAssessment> Assess(Seq<ThrustBand> preferred, CancellationToken token, double accuracy = 1e-7)
        => WithSolver(solver =>
            from least in LeastThrust(solver, preferred.Add(ThrustBand.Ring).Distinct().Strict(), token)
            from narrowest in Narrowest(solver, accuracy, token)
            let factor = ThrustLine.Factor(narrowest.Band)
            from assessed in least.Match(
                Some: held => Range(solver, ThrustBand.Ring, token).Bind(full =>
                    full.Least.ToFin(new GeometryReason.Unsolved<ThrustBand>(ThrustBand.Ring)).Map<ThrustAssessment>(low =>
                        new ThrustAssessment.Compression(held.Line, held.Band, low, full.Greatest, factor))),
                None: () => Resolved(narrowest.State).Map<ThrustAssessment>(line => new ThrustAssessment.Departure(line, factor)))
            select assessed, token);

    public Fin<double> SafetyFactor(CancellationToken token, double accuracy = 1e-7)
        => WithSolver(solver => Narrowest(solver, accuracy, token).Map(static narrowest => ThrustLine.Factor(narrowest.Band)), token);

    public Fin<Option<(double Factor, ThrustLine Line)>> Capacity(Seq<Seq<Load>> live, CancellationToken token, Option<ThrustBand> band = default)
        => from shaped in (guard<Error>(live.Count == Blocks.Count, () => new GeometryReason.Cardinality<(int, int)>((live.Count, Blocks.Count))).ToFin(),
                   live.Map(static (block, index) => guard<Error>(block.ForAll(static load => load.IsFinite),
                       () => new GeometryReason.Range<Seq<Load>>(block, index)).ToFin()).Traverse(identity).As())
               .Apply(static (_, _) => unit).As()
           let limit = band.IfNone(ThrustBand.Ring)
           let carried = new Loading(live.Flatten().Strict(), _loading.Origin, _loading.Length, _loading.Weight).Carried
           let before = Before(live)
           let lever = new Lever.Factor(_sections.Map(section => section.Terms(carried[before[section.Bed]])).Strict())
           from capacity in WithSolver(solver =>
               from posed in Posed(solver, (double)limit, lever, token)
               from status in Solve(solver, token)
               from collapse in status switch {
                   HighsModelStatus.kUnbounded => Option<(double Factor, ThrustLine Line)>.None,
                   _ => Collapse(solver, live, limit).Map(static found => Some(found)),
               }
               select collapse, token)
           select capacity;

    public static Fin<double> Critical(Func<double, Fin<MasonryRing>> family, ParameterSpan span, ThrustBand band, double accuracy, CancellationToken token)
        => WithSolver(solver => {
            Fin<double> MarginAt(double at) => guard<Error>(!token.IsCancellationRequested, static () => Errors.Cancelled).ToFin()
                .Bind(_ => family(at))
                .Bind(ring => ring.Margin(solver, (double)band, token))
                .Map(static trial => trial.Margin);
            return from valid in guard<Error>(accuracy is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(accuracy)).ToFin()
                   from start in MarginAt(span.Start)
                   from critical in start switch {
                       >= 0d => Fin.Succ(span.Start),
                       _ => from end in MarginAt(span.End)
                            from stable in guard<Error>(end >= 0d, () => new GeometryReason.Unstable<ParameterSpan>(span)).ToFin()
                            from found in Root(MarginAt, (At: span.Start, Value: start), (At: span.End, Value: end), accuracy, token)
                            select found,
                   }
                   select critical;
        }, token);

    private Fin<Trial> Narrowest(HighsLpSolver solver, double accuracy, CancellationToken token)
        => from valid in guard<Error>(accuracy is > 0d and < double.PositiveInfinity, () => new GeometryReason.Range<double>(accuracy)).ToFin()
           from center in Margin(solver, 0d, token)
           from narrowest in center.Margin switch {
               >= 0d => center with { Band = 0d },
               _ => Margin(solver, (double)ThrustBand.Ring, token).Bind(ring => ring.Margin switch {
                   >= 0d => Narrowed(solver, 0d, ring with { Band = double.Min(ring.Band, (double)ThrustBand.Ring) }, accuracy, token),
                   _ => Narrowed(solver, (double)ThrustBand.Ring, ring, accuracy, token),
               }),
           }
           select narrowest;

    private Fin<Trial> Narrowed(HighsLpSolver solver, double low, Trial high, double accuracy, CancellationToken token)
        => double.Min(double.Lerp(low, high.Band, 0.5d), double.Max(2d * low, (double)ThrustBand.Ring)) switch {
            var middle when high.Band - low <= accuracy || middle <= low || middle >= high.Band => high,
            var middle => Margin(solver, middle, token).Bind(trial => (trial.Margin >= 0d, trial.Band < high.Band) switch {
                (true, _) => Narrowed(solver, low, trial with { Band = double.Min(trial.Band, middle) }, accuracy, token),
                (false, true) => Narrowed(solver, middle, trial, accuracy, token),
                (false, false) => Narrowed(solver, middle, high, accuracy, token),
            }),
        };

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
        => from polygon in Funicular.Carried(_loading, start, end, horizontal)
           let reaction = polygon.Start.Force / _loading.Weight
           let joints = Crossings((reaction, _loading.Local(start).Cross(reaction)))
           from crossed in guard<Error>(joints.ForAll(static crossing => Complex.IsFinite(crossing.Joint.At)),
               () => new GeometryReason.Unsolved<int>(Joints.Count)).ToFin()
           select new ThrustLine(polygon, joints, _sides.Span, Precision);

    private Seq<(JointThrust Joint, int Before)> Crossings((Complex Reaction, double Moment) state)
        => _beds.Map(bed => (Joint: Read(bed.Center, state, bed.Faces.Map(face => Read(face, state, [])).Strict()), bed.Center.Before)).Strict();

    private JointThrust Read(Section section, (Complex Reaction, double Moment) state, Seq<JointThrust> faces)
        => new(section.Joint, _loading.Weight * (state.Reaction + _loading.Carried[section.Before].Force),
            section.Bending(state) / section.Normal(state.Reaction), _sides.Sense, faces);

    private Fin<ThrustLine> Resolved((Complex Reaction, double Moment) state) {
        Seq<(JointThrust Joint, int Before)> joints = Crossings(state);
        return from compressed in guard<Error>(joints.ForAll(static crossing =>
                   crossing.Joint.Normal is > 0d and < double.PositiveInfinity && Complex.IsFinite(crossing.Joint.At) && Complex.IsFinite(crossing.Joint.Force)),
                   () => new GeometryReason.Unsolved<int>(Joints.Count)).ToFin()
               from polygon in Funicular.Balanced(_loading, joints[0].Joint.At, joints[^1].Joint.At, state.Reaction, state.Moment)
               select new ThrustLine(polygon, joints, _sides.Span, Precision);
    }

    private Fin<ThrustLine> Fitted((Complex Reaction, double Moment) state, ThrustBand band)
        => from line in Resolved(state)
           from fitted in guard<Error>(line.Joints.ForAll(joint => line.Contains(joint, band)), () => new GeometryReason.Unsolved<ThrustBand>(band)).ToFin()
           select line;

    private Fin<(double Factor, ThrustLine Line)> Collapse(HighsLpSolver solver, Seq<Seq<Load>> live, ThrustBand band)
        => from state in Equilibrium(solver)
           let factor = -solver.getObjectiveValue()
           from finite in guard<Error>(factor is >= 0d and < double.PositiveInfinity, () => new GeometryReason.Unsolved<double>(factor)).ToFin()
           from ring in Validated(Joints, Blocks.Zip(live, (dead, added) => dead + added.Map(load => load with { Force = load.Force * factor })).Strict(), Tolerance, Faces)
           let ratio = _loading.Weight / ring._loading.Weight
           from line in ring.Fitted((state.Reaction * ratio, state.Moment * ratio), band)
           select (Factor: factor, Line: line);

    // --- [EQUILIBRIUM]

    private HighsModel Program(double band, Lever lever) {
        int sense = _sides.Sense;
        (double Horizontal, double Cost, double Lower, double Upper, Func<int, (double Moment, double Shift, double Slack)> Terms) column = lever switch {
            Lever.Thrust => (_sides.Span, 0d, 0d, 0d, s_unloaded),
            Lever.Slack => (0d, -1d, double.NegativeInfinity, 1d, s_unloaded),
            Lever.Factor { Live: var live } => (0d, -1d, 0d, double.PositiveInfinity, index => (live[index].Moment, live[index].Shift, 0d)),
        };
        return new(
            colcost: [column.Horizontal, 0d, 0d, column.Cost],
            collower: [double.NegativeInfinity, double.NegativeInfinity, double.NegativeInfinity, column.Lower],
            colupper: [double.PositiveInfinity, double.PositiveInfinity, double.PositiveInfinity, column.Upper],
            rowlower: [.. _sections.AsEnumerable().SelectMany(section => new[] {
                -sense * (section.Dead.Moment + section.Dead.Shift * band),
                sense * (section.Dead.Moment - section.Dead.Shift * band),
                CompressionResolution - sense * section.Dead.Shift,
            })],
            rowupper: _rowUpper,
            astart: _aStart,
            aindex: _aIndex,
            avalue: [.. _sections.AsEnumerable().SelectMany((section, index) => Coefficients(section, band, sense, column.Terms(index)))],
            a_format: HighsMatrixFormat.kRowwise);
    }

    private static double[] Coefficients(Section section, double band, int sense, (double Moment, double Shift, double Slack) terms) {
        Complex offset = section.UnitHalf * band;
        Complex low = sense * (section.Middle - offset);
        Complex high = sense * (section.Middle + offset);
        Complex normal = sense * section.UnitHalf;
        double moment = sense * section.Reach;
        double carried = sense * band * terms.Shift;
        return [
            low.Imaginary, -low.Real, moment, sense * terms.Moment + carried - terms.Slack,
            -high.Imaginary, high.Real, -moment, carried - sense * terms.Moment - terms.Slack,
            -normal.Imaginary, normal.Real, 0d, sense * terms.Shift,
        ];
    }

    private Fin<Trial> Margin(HighsLpSolver solver, double band, CancellationToken token)
        => from posed in Posed(solver, band, new Lever.Slack(), token)
           from status in Solve(solver, token)
           from optimal in guard<Error>(status is HighsModelStatus.kOptimal, () => new GeometryReason.Unsolved<HighsModelStatus>(status)).ToFin()
           from state in Equilibrium(solver)
           let margin = -solver.getObjectiveValue()
           from finite in guard<Error>(double.IsFinite(margin), () => new GeometryReason.Unsolved<double>(margin)).ToFin()
           select new Trial(margin, _sections.Max(section => (_sides.Sense * section.Normal(state.Reaction)) switch {
               > 0d and var normal => double.Abs(section.Bending(state)) / normal,
               _ => double.PositiveInfinity,
           }), state);

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, ThrustBand band, CancellationToken token)
        => from changed in Accepted(solver.changeObjectiveSense(sense), token)
           from status in Solve(solver, token)
           from line in status switch {
               HighsModelStatus.kUnbounded => Option<ThrustLine>.None,
               _ => Equilibrium(solver).Bind(state => Fitted(state, band)).Map(static held => Some(held)),
           }
           select line;

    // --- [SOLVER]

    private Fin<Unit> Posed(HighsLpSolver solver, double band, Lever lever, CancellationToken token)
        => Accepted(solver.passLp(Program(band, lever)), token);

    private static Fin<(Complex Reaction, double Moment)> Equilibrium(HighsLpSolver solver)
        => solver.getSolution().colvalue switch {
            [var horizontal, var vertical, var moment, _] => (Reaction: new Complex(horizontal, vertical), Moment: moment),
            var solution => new GeometryReason.Cardinality<int>(solution.Length),
        };

    private static Fin<Unit> Accepted(HighsStatus status, CancellationToken token)
        => token.IsCancellationRequested ? Errors.Cancelled : guard<Error>(status is not HighsStatus.kError, () => new GeometryReason.Unsolved<HighsStatus>(status)).ToFin();

    private Fin<HighsModelStatus> Solve(HighsLpSolver solver, CancellationToken token)
        => Accepted(solver.run(token), token).Bind<HighsModelStatus>(_ => solver.GetModelStatus() switch {
            HighsModelStatus.kInterrupt or HighsModelStatus.kHighsInterrupt => Errors.Cancelled,
            HighsModelStatus.kInfeasible => new GeometryReason.Unstable<int>(Joints.Count),
            (HighsModelStatus.kOptimal or HighsModelStatus.kUnbounded) and var status => status,
            var status => new GeometryReason.Unsolved<HighsModelStatus>(status),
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
