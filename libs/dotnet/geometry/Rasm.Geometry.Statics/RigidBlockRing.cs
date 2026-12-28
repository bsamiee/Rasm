using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Highs;
using MathNet.Numerics;
using MathNet.Numerics.RootFinding;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Block(Joint Start, Joint End, Seq<Complex> Outline) {
    public static Fin<Seq<Block>> Cut(ParametricCurve edge, Seq<double> shares, double depth, double chordTolerance, double gap = 0d, Option<Complex> aim = default)
        => from valid in (Fault.Unless(shares.Count >= 2, GeometryReason.Count, shares.Count),
                   Fault.Unless(shares.ForAll(static share => share is >= 0d and <= 1d) && shares.Zip(shares.Tail).ForAll(static pair => pair.First < pair.Second), GeometryReason.Order, shares),
                   Fault.Unless(depth is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, depth),
                   Fault.Unless(gap is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, gap))
               .Apply(static (_, _, _, _) => unit).As()
           from samples in edge.Sample(chordTolerance)
           from flat in Fault.Unless(samples.ForAll(at => double.Abs(at.Position.Z) <= chordTolerance), GeometryReason.Shape, edge.Domain)
           let length = edge.Length()
           let last = shares.Count - 2
           let spans = shares.Zip(shares.Tail).Map((pair, block) => (
               Start: pair.First * length + (block is 0 ? 0d : gap / 2d), End: pair.Second * length - (block == last ? 0d : gap / 2d))).Strict()
           from open in spans.Map(static (span, block) => Fault.Unless(span.Start < span.End, GeometryReason.OutOfRange, span, block)).Traverse(identity).As()
           from starts in edge.AtLengths(spans.Map(static span => span.Start).Strict())
           from ends in edge.AtLengths(spans.Map(static span => span.End).Strict())
           select starts.Zip(ends).Map(cut => Between(edge, samples, cut.First, cut.Second, depth, aim)).Strict();

    private static Block Between(ParametricCurve edge, Seq<CurvePoint> samples, CurvePoint first, CurvePoint last, double depth, Option<Complex> aim) {
        Seq<Joint> rungs = first.Cons(samples.Filter(at => at.Parameter > first.Parameter && at.Parameter < last.Parameter)).Add(last)
            .Map(at => Across(edge, at, depth, aim)).Strict();
        return new(rungs[0], rungs[^1], (rungs.Map(static rung => rung.Intrados) + rungs.Rev().Map(static rung => rung.Extrados)).Strict());
    }

    private static Joint Across(ParametricCurve edge, CurvePoint at, double depth, Option<Complex> aim) {
        double beside = 1e-9d * edge.Domain.Length;
        (Complex Outward, double Bend) before = Side(double.Max(at.Parameter - beside, edge.Domain.Start));
        (Complex Outward, double Bend) after = Side(double.Min(at.Parameter + beside, edge.Domain.End));
        Complex point = at.Position.Planar;
        Complex along = aim.Map(center => point - center).IfNone(before.Outward + after.Outward);
        Complex direction = along / Complex.Abs(along);
        return new(point, point + direction * ((Reach(before) + Reach(after)) / 2d));

        (Complex Outward, double Bend) Side(double parameter) {
            CurvePoint side = edge.Evaluate(parameter);
            return (Complex.ImaginaryOne * side.Tangent.Map(static tangent => tangent.Planar).IfNone(Complex.NaN), -side.SignedCurvature(new(0d, 0d, 1d)));
        }

        double Reach((Complex Outward, double Bend) side) {
            double facing = direction.Dot(side.Outward);
            double spread = depth * side.Bend;
            return depth * (2d + spread) / (facing + double.Sqrt(facing * facing + spread * (2d + spread)));
        }
    }
}

public sealed record RigidBlockRing {
    private sealed record Section(Joint Joint, int Bed, int Before, Complex Middle, Complex UnitHalf, double Reach) {
        public (double Moment, double Shift, double Slide) Dead { get; init; }

        public bool IsFinite => Complex.IsFinite(Middle) && Complex.IsFinite(UnitHalf) && double.IsFinite(Reach)
            && double.IsFinite(Dead.Moment) && double.IsFinite(Dead.Shift) && double.IsFinite(Dead.Slide);

        public static Section Of(Loading loading, Joint joint, int bed, int before) {
            Complex half = joint.Span / loading.Length / 2d;
            double reach = 1d / Complex.Abs(half);
            Section section = new(joint, bed, before, loading.Local(joint.Middle) * reach, half * reach, reach);
            return section with { Dead = section.Terms(loading.Carried[before]) };
        }

        public (double Moment, double Shift, double Slide) Terms((Complex Force, double Moment) carried)
            => (carried.Moment * Reach - Middle.Cross(carried.Force), UnitHalf.Cross(carried.Force), UnitHalf.Dot(carried.Force));

        public double Normal(Complex reaction) => UnitHalf.Cross(reaction) + Dead.Shift;

        public double Bending((Complex Reaction, double Moment) state) => state.Moment * Reach + Dead.Moment - Middle.Cross(state.Reaction);
    }

    private sealed record Trial(double Margin, double Band, (Complex Reaction, double Moment) State);

    private const double SolverFeasibility = 1e-10;
    private const int PrimalSimplex = 4;
    private const int Unscaled = 0;
    private const double CompressionResolution = 10d * SolverFeasibility;
    private readonly Loading _loading;
    private readonly Seq<(Section Center, Seq<Section> Faces)> _beds;
    private readonly Seq<Section> _sections;
    private readonly (int Sense, int Span) _sides;
    private readonly int _rows;
    private readonly double[] _rowUpper;
    private readonly int[] _aStart;
    private readonly int[] _aIndex;

    public Seq<Joint> Joints { get; }

    public Seq<Seq<Load>> Blocks { get; }

    public Seq<Seq<Joint>> Faces { get; }

    public double Tolerance { get; }

    public Option<double> Friction { get; }

    private RigidBlockRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, Seq<Seq<Joint>> faces, double tolerance, Option<double> friction, Loading loading,
        Seq<(Section Center, Seq<Section> Faces)> beds, (int Sense, int Span) sides) {
        (Joints, Blocks, Faces, Tolerance, Friction, _loading, _beds, _sides) = (joints, blocks, faces, tolerance, friction, loading, beds, sides);
        _sections = beds.Bind(static bed => bed.Center.Cons(bed.Faces)).Strict();
        _rows = _sections.Count * (friction.IsSome ? 5 : 3);
        _rowUpper = [.. Enumerable.Repeat(double.PositiveInfinity, _rows)];
        _aStart = [.. Enumerable.Sequence(0, (_rows - 1) * 4, 4)];
        _aIndex = [.. Enumerable.Range(0, _rows * 4).Select(static cell => cell % 4)];
    }

    public Complex Resultant => _loading.Weight * _loading.Carried[^1].Force;

    private double Precision => Tolerance + _loading.Length * SolverFeasibility;

    public bool Equals([NotNullWhen(true)] RigidBlockRing? other) => other is not null && Tolerance == other.Tolerance && Joints == other.Joints
        && Friction == other.Friction && Blocks == other.Blocks && Faces == other.Faces;

    public override int GetHashCode() => HashCode.Combine(Joints, Blocks, Faces, Tolerance, Friction);

    [MethodShape]
    public static Fin<RigidBlockRing> Validated(Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance, Seq<Seq<Joint>> faces = default, Option<double> friction = default)
        => from valid in (Fault.Unless(joints.Count >= 2 && blocks.Count == joints.Count - 1 && (faces.IsEmpty || faces.Count == joints.Count),
                       GeometryReason.Count, (joints.Count, blocks.Count)),
                   Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, tolerance),
                   Fault.Unless(friction.ForAll(static held => held is >= 0d and < double.PositiveInfinity), GeometryReason.OutOfRange, friction),
                   (joints + faces.Flatten()).Map((joint, index) => Fault.Unless(
                       Complex.IsFinite(joint.Intrados) && Complex.IsFinite(joint.Extrados) && Complex.IsFinite(joint.Span) && Complex.Abs(joint.Span) > tolerance,
                       GeometryReason.Degenerate, joint, index)).Traverse(identity).As(),
                   Loaded(blocks))
               .Apply(static (_, _, _, _, _) => unit).As()
           let sides = joints.Map((joint, ordinal) => (Center: joint, Faces: faces.At(ordinal).IfNone([]).Strict())).Strict()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = sides.Zip(travels.Add(travels[^1])).Bind(static bed => bed.First.Center.Cons(bed.First.Faces)
               .Map(joint => Orientation((joint.Span / Complex.Abs(joint.Span)).Cross(bed.Second / Complex.Abs(bed.Second))))).Distinct().Strict()
           from sense in Fault.Unless(senses is [-1 or 1], GeometryReason.Shape, senses).Map(_ => senses[0])
           let span = Orientation((middles[^1] - middles[0]).Real)
           let weight = blocks.Flatten().Sum(static load => Complex.Abs(load.Force))
           let length = (joints + faces.Flatten()).Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0])))
           from loaded in (Fault.Unless(span is not 0, GeometryReason.Degenerate, (middles[0], middles[^1])),
                   Fault.Unless(weight is > 0d and < double.PositiveInfinity, GeometryReason.Degenerate, weight),
                   Fault.Unless(length is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, length))
               .Apply(static (_, _, _) => unit).As()
           let loading = new Loading(blocks.Flatten().Strict(), middles[0], length, weight)
           let before = Before(blocks)
           let beds = sides.Map((side, ordinal) => (
               Center: Section.Of(loading, side.Center, ordinal, before[ordinal]),
               Faces: side.Faces.Map(face => Section.Of(loading, face, ordinal, before[ordinal])).Strict())).Strict()
           from finite in Fault.Unless(loading.Carried.ForAll(static row => Complex.IsFinite(row.Force) && double.IsFinite(row.Moment))
                   && beds.ForAll(static bed => bed.Center.IsFinite && bed.Faces.ForAll(static face => face.IsFinite)), GeometryReason.OutOfRange, (length, weight))
           select new RigidBlockRing(joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), faces.Map(static row => row.Strict()).Strict(),
               tolerance, friction, loading, beds, (sense, span));

    public static Fin<RigidBlockRing> Of(
        Seq<Block> blocks, double density, double tolerance, Seq<Seq<Load>> added = default, Option<Complex> gravity = default, Option<double> friction = default)
        => from paired in Fault.Unless(!blocks.IsEmpty && (added.IsEmpty || added.Count == blocks.Count), GeometryReason.Count, (blocks.Count, added.Count))
           from pull in Load.Pull(gravity)
           from weights in blocks.Map(block => Load.Region(block.Outline, density, pull)).Traverse(identity).As()
           let beds = toSeq(Enumerable.Range(0, blocks.Count + 1)).Map(at => Bed(((at > 0 ? blocks.At(at - 1) : None).Map(static block => block.End).ToSeq()
               + blocks.At(at).Map(static block => block.Start).ToSeq()).Distinct().Strict())).Strict()
           let level = Load.Level(pull)
           let travel = level * Orientation(level.Dot(beds[^1].Center.Middle - beds[0].Center.Middle))
           from ring in Validated(beds.Map(static bed => bed.Center).Strict(),
               weights.Map((weight, block) => toSeq(added.At(block).IfNone([]).Add(weight).OrderBy(load => travel.Dot(load.At)))).Strict(),
               tolerance, beds.Map(static bed => bed.Faces).Strict(), friction)
           select ring;

    private static (Joint Center, Seq<Joint> Faces) Bed(Seq<Joint> sides) {
        Joint shorter = sides.MinBy(static side => Complex.Abs(side.Span)) ?? sides[0];
        Joint center = sides is [var before, var after] && before.Intrados != after.Intrados && before.Extrados != after.Extrados
            ? new((before.Intrados + after.Intrados) / 2d, (Reached(before) + Reached(after)) / 2d)
            : shorter;
        return (center, sides.Filter(side => side != center).Strict());

        Complex Reached(Joint side) => side.Intrados + side.Span * (Complex.Abs(shorter.Span) / Complex.Abs(side.Span));
    }

    private static Fin<Unit> Loaded(Seq<Seq<Load>> blocks)
        => blocks.Map(static (block, index) => Fault.Unless(block.ForAll(static load => load.IsFinite), GeometryReason.OutOfRange, block, index))
            .Traverse(identity).As().Map(static _ => unit);

    private static Seq<int> Before(Seq<Seq<Load>> blocks) => blocks.Scan(0, static (count, block) => count + block.Count).Strict();

    private static int Orientation(double value) => value switch {
        > 0d => 1,
        < 0d => -1,
        _ => 0,
    };

    // --- [THRUST]

    public Fin<ThrustLine> Thrust(double thrust, double start, double end)
        => Fault.Unless(double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end), GeometryReason.OutOfRange, (thrust, start, end))
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    public Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(Option<ThrustBand> band = default, CancellationToken token = default)
        => WithSolver(solver => Range(solver, band.IfNone(ThrustBand.Ring), None, token), token);

    private Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(
        HighsLpSolver solver, ThrustBand band, Option<ThrustLine> minimum, CancellationToken token)
        => from posed in PoseThrust(solver, band, token)
           from least in minimum.Match(
               Some: static line => Some(line),
               None: () => Extreme(solver, HighsObjectiveSense.kMinimize, band, token))
           from greatest in Extreme(solver, HighsObjectiveSense.kMaximize, band, token)
           select (least, greatest);

    private Fin<Option<(ThrustBand Band, ThrustLine Line)>> LeastThrust(HighsLpSolver solver, Seq<ThrustBand> bands, CancellationToken token)
        => bands.FoldWhileM(
            Option<(ThrustBand Band, ThrustLine Line)>.None,
            (_, band) => LeastThrust(solver, band, token).Map(line => line.Map(held => (Band: band, Line: held))),
            static pair => pair.State.IsNone).As();

    private Fin<Option<ThrustLine>> LeastThrust(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => PoseThrust(solver, band, token)
            .Bind(_ => Extreme(solver, HighsObjectiveSense.kMinimize, band, token))
            .BindFail(static error => error.HasReason(StaticsReason.Unstable) ? Option<ThrustLine>.None : error);

    public Fin<ThrustLine> Closest(double accuracy = 1e-7, CancellationToken token = default)
        => WithSolver(solver => Narrowest(solver, accuracy, token).Bind(narrowest => Resolved(narrowest.State)), token);

    public Fin<ThrustAssessment> Assess(Seq<ThrustBand> preferred, double accuracy = 1e-7, CancellationToken token = default)
        => WithSolver(solver =>
            from least in LeastThrust(solver, preferred.Add(ThrustBand.Ring).Distinct().Strict(), token)
            from narrowest in Narrowest(solver, accuracy, token)
            let factor = ThrustLine.Factor(narrowest.Band)
            from assessed in least.Match(
                Some: held => Range(solver, ThrustBand.Ring, held.Band == ThrustBand.Ring ? Some(held.Line) : None, token).Bind(full =>
                    full.Least.ToFin(Fault.Of(StaticsReason.Unsolved, ThrustBand.Ring)).Map(low => new ThrustAssessment(held.Line, factor, Some((held.Band, low, full.Greatest))))),
                None: () => Resolved(narrowest.State).Map(line => new ThrustAssessment(line, factor, None)))
            select assessed, token);

    public Fin<Option<(double Factor, ThrustLine Line)>> Capacity(Seq<Seq<Load>> live, Option<ThrustBand> band = default, CancellationToken token = default)
        => (Fault.Unless(live.Count == Blocks.Count, GeometryReason.Count, (live.Count, Blocks.Count)), Loaded(live))
            .Apply(static (_, _) => unit).As().Bind(_ => {
                ThrustBand limit = band.IfNone(ThrustBand.Ring);
                Seq<(Complex Force, double Moment)> carried = new Loading(live.Flatten().Strict(), _loading.Origin, _loading.Length, _loading.Weight).Carried;
                Seq<int> before = Before(live);
                return WithSolver(solver => Pose(solver, (double)limit, (0d, -1d, 0d, double.PositiveInfinity), section => {
                    (double moment, double shift, double slide) = section.Terms(carried[before[section.Bed]]);
                    return (moment, shift, slide, 0d);
                }, token).Bind(_ => Optimum(solver, () => Collapse(solver, live, limit), token)), token);
            });

    public static Fin<double> Critical(Func<double, Fin<RigidBlockRing>> family, ParameterSpan span, Option<ThrustBand> band = default, double accuracy = 1e-7, CancellationToken token = default)
        => WithSolver(solver => {
            Fin<double> MarginAt(double at) => guard<Error>(!token.IsCancellationRequested, static () => Errors.Cancelled).ToFin()
                .Bind(_ => family(at))
                .Bind(ring => ring.Margin(solver, (double)band.IfNone(ThrustBand.Ring), token))
                .Map(static trial => trial.Margin);
            return from valid in Fault.Unless(accuracy is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, accuracy)
                   from start in MarginAt(span.Start)
                   from critical in start switch {
                       >= 0d => Fin.Succ(span.Start),
                       _ => from end in MarginAt(span.End)
                            from stable in Fault.Unless(end >= 0d, StaticsReason.Unstable, span)
                            from found in Root(MarginAt, (At: span.Start, Value: start), (At: span.End, Value: end), accuracy, token)
                            select found,
                   }
                   select critical;
        }, token);

    private Fin<Trial> Narrowest(HighsLpSolver solver, double accuracy, CancellationToken token)
        => from valid in Fault.Unless(accuracy is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, accuracy)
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
           from crossed in Fault.Unless(joints.ForAll(static crossing => crossing.Joint.Contacts.ForAll(static contact => Complex.IsFinite(contact.At))),
               StaticsReason.Unsolved, Joints.Count)
           select new ThrustLine(polygon, joints, _sides.Span, Precision);

    private Seq<(JointThrust Joint, int Before)> Crossings((Complex Reaction, double Moment) state)
        => _beds.Map(bed => (Joint: Read(bed.Center, state, bed.Faces.Map(face => Read(face, state, [])).Strict()), bed.Center.Before)).Strict();

    private JointThrust Read(Section section, (Complex Reaction, double Moment) state, Seq<JointThrust> faces)
        => new(section.Joint, _loading.Weight * (state.Reaction + _loading.Carried[section.Before].Force),
            section.Bending(state) / section.Normal(state.Reaction), _sides.Sense, faces);

    private Fin<ThrustLine> Resolved((Complex Reaction, double Moment) state) {
        Seq<(JointThrust Joint, int Before)> joints = Crossings(state);
        return from compressed in Fault.Unless(joints.ForAll(static crossing => crossing.Joint.Contacts.ForAll(static contact => contact.IsCompressed)),
                   StaticsReason.Unsolved, Joints.Count)
               from polygon in Funicular.Balanced(_loading, joints[0].Joint.At, joints[^1].Joint.At, state.Reaction, state.Moment)
               select new ThrustLine(polygon, joints, _sides.Span, Precision);
    }

    private Fin<ThrustLine> Fitted((Complex Reaction, double Moment) state, ThrustBand band)
        => from line in Resolved(state)
           from fitted in Fault.Unless(line.Joints.ForAll(joint => line.Contains(joint, band)), StaticsReason.Unsolved, band)
           select line;

    private Fin<(double Factor, ThrustLine Line)> Collapse(HighsLpSolver solver, Seq<Seq<Load>> live, ThrustBand band)
        => from state in Equilibrium(solver)
           let factor = -solver.getObjectiveValue()
           from finite in Fault.Unless(factor is >= 0d and < double.PositiveInfinity, StaticsReason.Unsolved, factor)
           from ring in Validated(Joints, Blocks.Zip(live, (dead, added) => dead + added.Map(load => load with { Force = load.Force * factor })).Strict(), Tolerance, Faces, Friction)
           let ratio = _loading.Weight / ring._loading.Weight
           from line in ring.Fitted((state.Reaction * ratio, state.Moment * ratio), band)
           select (Factor: factor, Line: line);

    // --- [EQUILIBRIUM]

    private HighsModel Program(double band, (double Horizontal, double Cost, double Lower, double Upper) column,
        Func<Section, (double Moment, double Shift, double Slide, double Slack)> terms) {
        int sense = _sides.Sense;
        return new(
            colcost: [column.Horizontal, 0d, 0d, column.Cost],
            collower: [double.NegativeInfinity, double.NegativeInfinity, double.NegativeInfinity, column.Lower],
            colupper: [double.PositiveInfinity, double.PositiveInfinity, double.PositiveInfinity, column.Upper],
            rowlower: [.. _sections.AsEnumerable().SelectMany(section => (double[])[
                -sense * (section.Dead.Moment + section.Dead.Shift * band),
                sense * (section.Dead.Moment - section.Dead.Shift * band),
                CompressionResolution - sense * section.Dead.Shift,
                .. Friction.ToSeq().Bind(friction => Seq(section.Dead.Slide, -section.Dead.Slide).Map(slide => slide - friction * sense * section.Dead.Shift)),
            ])],
            rowupper: _rowUpper,
            astart: _aStart,
            aindex: _aIndex,
            avalue: [.. _sections.AsEnumerable().SelectMany(section => Coefficients(section, band, sense, terms(section)))],
            a_format: HighsMatrixFormat.kRowwise);
    }

    private double[] Coefficients(Section section, double band, int sense, (double Moment, double Shift, double Slide, double Slack) terms) {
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
            .. Friction.ToSeq().Bind(friction => Seq(-1d, 1d).Bind(side => Seq(
                side * section.UnitHalf.Real - friction * normal.Imaginary, side * section.UnitHalf.Imaginary + friction * normal.Real, 0d,
                side * terms.Slide + friction * sense * terms.Shift))),
        ];
    }

    private Fin<Trial> Margin(HighsLpSolver solver, double band, CancellationToken token)
        => from posed in Pose(solver, band, (0d, -1d, double.NegativeInfinity, 1d), static _ => (0d, 0d, 0d, 1d), token)
           from status in Solve(solver, token)
           from optimal in Fault.Unless(status is HighsModelStatus.kOptimal, StaticsReason.Unsolved, status)
           from state in Equilibrium(solver)
           let margin = -solver.getObjectiveValue()
           from finite in Fault.Unless(double.IsFinite(margin), StaticsReason.Unsolved, margin)
           select new Trial(margin, _sections.Max(section => (_sides.Sense * section.Normal(state.Reaction)) switch {
               > 0d and var normal => double.Abs(section.Bending(state)) / normal,
               _ => double.PositiveInfinity,
           }), state);

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, ThrustBand band, CancellationToken token)
        => Accepted(solver.changeObjectiveSense(sense), token)
            .Bind(_ => Optimum(solver, () => Equilibrium(solver).Bind(state => Fitted(state, band)), token));

    // --- [SOLVER]

    private Fin<Unit> PoseThrust(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => Pose(solver, (double)band, (_sides.Span, 0d, 0d, 0d), static _ => (0d, 0d, 0d, 0d), token);

    private Fin<Unit> Pose(HighsLpSolver solver, double band, (double Horizontal, double Cost, double Lower, double Upper) column,
        Func<Section, (double Moment, double Shift, double Slide, double Slack)> terms, CancellationToken token)
        => Accepted(solver.passLp(Program(band, column, terms)), token);

    private Fin<Option<T>> Optimum<T>(HighsLpSolver solver, Func<Fin<T>> read, CancellationToken token)
        => Solve(solver, token).Bind(status => status is HighsModelStatus.kUnbounded ? Option<T>.None : read().Map(Some));

    private static Fin<(Complex Reaction, double Moment)> Equilibrium(HighsLpSolver solver)
        => solver.getSolution().colvalue switch {
            [var horizontal, var vertical, var moment, _] => (Reaction: new Complex(horizontal, vertical), Moment: moment),
            var solution => Fault.Of(GeometryReason.Count, solution.Length),
        };

    private static Fin<Unit> Accepted(HighsStatus status, CancellationToken token)
        => token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(status is not HighsStatus.kError, StaticsReason.Unsolved, status);

    private Fin<HighsModelStatus> Solve(HighsLpSolver solver, CancellationToken token)
        => Accepted(solver.run(token), token).Bind<HighsModelStatus>(_ => solver.GetModelStatus() switch {
            HighsModelStatus.kInterrupt or HighsModelStatus.kHighsInterrupt => Errors.Cancelled,
            HighsModelStatus.kInfeasible => Fault.Of(StaticsReason.Unstable, Joints.Count),
            (HighsModelStatus.kOptimal or HighsModelStatus.kUnbounded) and var status => status,
            var status => Fault.Of(StaticsReason.Unsolved, status),
        });

    private static Fin<T> WithSolver<T>(Func<HighsLpSolver, Fin<T>> solve, CancellationToken token) {
        using HighsLpSolver solver = new();
        return Seq(
                solver.setBoolOptionValue("output_flag", 0),
                solver.setStringOptionValue("presolve", "off"),
                solver.setIntOptionValue("threads", 1),
                solver.setIntOptionValue("simplex_strategy", PrimalSimplex),
                solver.setIntOptionValue("simplex_scale_strategy", Unscaled),
                solver.setDoubleOptionValue("small_matrix_value", SolverFeasibility / 10d),
                solver.setDoubleOptionValue("primal_feasibility_tolerance", SolverFeasibility),
                solver.setDoubleOptionValue("dual_feasibility_tolerance", SolverFeasibility))
            .TraverseM(status => Accepted(status, token)).As().Bind(_ => solve(solver));
    }
}
