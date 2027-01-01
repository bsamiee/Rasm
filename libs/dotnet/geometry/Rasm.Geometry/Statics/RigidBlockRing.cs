using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Highs;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Block(Joint Start, Joint End, ArcPolygon Face) {
    public static Fin<Seq<Block>> Cut(ParametricCurve edge, Seq<double> shares, double depth, double chordTolerance, double gap = 0d, Option<Complex> aim = default)
        => from valid in (Fault.Unless(shares.Count >= 2, GeometryReason.Count, shares.Count),
                   Fault.Unless(shares.ForAll(static share => share is >= 0d and <= 1d) && shares.Zip(shares.Tail).ForAll(static pair => pair.First < pair.Second), GeometryReason.Order, shares),
                   Fault.Unless(depth is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, depth),
                   Fault.Unless(gap is >= 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, gap))
               .Apply(static (_, _, _, _) => unit).As()
           from box in edge.Extent(chordTolerance)
           from flat in Fault.Unless(double.Max(-box.Min.Z, box.Max.Z) <= chordTolerance, GeometryReason.Shape, edge.Domain)
           let length = edge.Length()
           let last = shares.Count - 2
           let spans = shares.Zip(shares.Tail).Map((pair, block) => (
               Start: pair.First * length + (block is 0 ? 0d : gap / 2d), End: pair.Second * length - (block == last ? 0d : gap / 2d))).Strict()
           from open in spans.Map(static (span, block) => Fault.Unless(span.Start < span.End, GeometryReason.OutOfRange, span, block)).Traverse(identity).As()
           from cuts in edge.AtLengths(spans.Bind(static span => Seq(span.Start, span.End)))
           select spans.Map((_, index) => Between(edge, cuts[2 * index].Parameter, cuts[2 * index + 1].Parameter, depth, chordTolerance, aim)).Strict();

    private static Block Between(ParametricCurve edge, double first, double last, double depth, double tolerance, Option<Complex> aim) {
        Seq<double> stations = first.Cons(edge.Joins.Filter(join => join > first && join < last)).Add(last).Strict();
        return new(Across(first), Across(last), new ArcPolygon((ArcPolygon.Traced(at => Across(at).Intrados, stations, tolerance)
            + ArcPolygon.Traced(at => Across(at).Extrados, stations.Rev().Strict(), tolerance)).Strict()));

        Joint Across(double at) {
            double beside = 1e-9d * edge.Domain.Length;
            (Complex Outward, double Bend) before = Side(double.Max(at - beside, edge.Domain.Start));
            (Complex Outward, double Bend) after = Side(double.Min(at + beside, edge.Domain.End));
            Complex point = edge.At(at).Planar;
            Complex along = aim.Map(center => point - center).IfNone(before.Outward + after.Outward);
            Complex direction = along / Complex.Abs(along);
            return new(point, point + direction * ((Reach(before) + Reach(after)) / 2d));

            double Reach((Complex Outward, double Bend) side) {
                double facing = direction.Dot(side.Outward);
                double spread = depth * side.Bend;
                return depth * (2d + spread) / (facing + double.Sqrt(facing * facing + spread * (2d + spread)));
            }
        }

        (Complex Outward, double Bend) Side(double parameter) {
            CurvePoint side = edge.Evaluate(parameter);
            return (Complex.ImaginaryOne * side.Tangent.Map(static tangent => tangent.Planar).IfNone(Complex.NaN), -side.SignedCurvature(new(0d, 0d, 1d)));
        }
    }
}

public sealed record RigidBlockRing {
    private sealed record Section(Joint Joint, int Bed, Complex Middle, Complex UnitHalf, double Reach) {
        public (double Moment, double Shift, double Slide) Dead { get; init; }

        public bool IsFinite => Complex.IsFinite(Middle) && Complex.IsFinite(UnitHalf) && double.IsFinite(Reach)
            && double.IsFinite(Dead.Moment) && double.IsFinite(Dead.Shift) && double.IsFinite(Dead.Slide);

        public static Section Of(Loading loading, Joint joint, int bed, int before) {
            Complex half = joint.Span / loading.Length / 2d;
            double reach = 1d / Complex.Abs(half);
            Section section = new(joint, bed, loading.Local(joint.Middle) * reach, half * reach, reach);
            return section with { Dead = section.Terms(loading.Carried[before]) };
        }

        public (double Moment, double Shift, double Slide) Terms((Complex Force, double Moment) carried)
            => (carried.Moment * Reach - Middle.Cross(carried.Force), UnitHalf.Cross(carried.Force), UnitHalf.Dot(carried.Force));
    }

    private sealed record State(Complex Reaction, double Moment, Loading Loading, Seq<int> Before) {
        public (Complex Force, double Bending, double Normal) At(Section section) {
            (Complex carried, double moment) = Loading.Carried[Before[section.Bed]];
            Complex force = Reaction + carried;
            (double bending, double normal, _) = section.Terms((force, Moment + moment));
            return (force, bending, normal);
        }
    }

    private sealed record Trial(double Margin, double Band, State State);

    private sealed record Row(double Lower, Seq<double> Values, double Shift = 0d, Seq<double> Normal = default) {
        public double Bound(double band) => double.FusedMultiplyAdd(band, Shift, Lower);
        public double At(int column, double band) => Normal.IsEmpty ? Values[column] : double.FusedMultiplyAdd(band, Normal[column], Values[column]);
    }

    private const double SolverFeasibility = 1e-10;
    private const double CompressionResolution = 10d * SolverFeasibility;

    private readonly Loading _loading;
    private readonly Seq<int> _before;
    private readonly Seq<(Section Center, Seq<Section> Faces)> _beds;
    private readonly Seq<Section> _sections;
    private readonly (int Sense, int Span) _sides;

    public Seq<Joint> Joints { get; }
    public Seq<Seq<Load>> Blocks { get; }
    public Seq<Seq<Joint>> Faces { get; }
    public double Tolerance { get; }
    public Option<double> Friction { get; }
    public Seq<Load> Hoops { get; }

    private RigidBlockRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, Seq<Seq<Joint>> faces, double tolerance, Option<double> friction, Seq<Load> hoops, Loading loading, (int Sense, int Span) sides) {
        (Joints, Blocks, Faces, Tolerance, Friction, Hoops, _loading, _sides) = (joints, blocks, faces, tolerance, friction, hoops, loading, sides);
        _before = Before(blocks);
        _beds = joints.Take(hoops.IsEmpty ? joints.Count : joints.Count - 1).Map((joint, bed) => (
            Center: Section.Of(loading, joint, bed, _before[bed]),
            Faces: faces.At(bed).IfNone([]).Map(face => Section.Of(loading, face, bed, _before[bed])).Strict())).Strict();
        _sections = _beds.Bind(static bed => bed.Center.Cons(bed.Faces)).Strict();
    }

    public Complex Resultant => _loading.Weight * _loading.Carried[^1].Force;
    private double Precision => Tolerance + _loading.Length * SolverFeasibility;

    public bool Equals([NotNullWhen(true)] RigidBlockRing? other) => other is not null && Tolerance == other.Tolerance && Joints == other.Joints
        && Friction == other.Friction && Blocks == other.Blocks && Faces == other.Faces && Hoops == other.Hoops;

    public override int GetHashCode() => HashCode.Combine(Joints, Blocks, Faces, Tolerance, Friction, Hoops);

    [MethodShape]
    public static Fin<RigidBlockRing> Validated(
        Seq<Joint> joints, Seq<Seq<Load>> blocks, double tolerance, Seq<Seq<Joint>> faces = default, Option<double> friction = default, Seq<Load> hoops = default)
        => from valid in (Fault.Unless(joints.Count >= 2 && blocks.Count == joints.Count - 1 && (faces.IsEmpty || faces.Count == joints.Count) && (hoops.IsEmpty || hoops.Count == blocks.Count),
                       GeometryReason.Count, (joints.Count, blocks.Count)),
                   Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, tolerance),
                   Fault.Unless(friction.ForAll(static held => held is >= 0d and < double.PositiveInfinity), GeometryReason.OutOfRange, friction),
                   (joints + faces.Flatten()).Map((joint, index) => Fault.Unless(
                       Complex.IsFinite(joint.Intrados) && Complex.IsFinite(joint.Extrados) && Complex.IsFinite(joint.Span) && Complex.Abs(joint.Span) > tolerance,
                       GeometryReason.Degenerate, joint, index)).Traverse(identity).As(),
                   Loaded(blocks),
                   Fault.Unless(hoops.ForAll(static hoop => hoop.IsFinite && hoop.Force != Complex.Zero), GeometryReason.OutOfRange, hoops))
               .Apply(static (_, _, _, _, _, _) => unit).As()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = joints.Map((joint, ordinal) => joint.Cons(faces.At(ordinal).IfNone([]))).Zip(travels.Add(travels[^1])).Bind(static bed => bed.First
               .Map(joint => Orientation((joint.Span / Complex.Abs(joint.Span)).Cross(bed.Second / Complex.Abs(bed.Second))))).Distinct().Strict()
           from sense in Fault.Unless(senses is [-1 or 1], GeometryReason.Shape, senses).Map(_ => senses[0])
           let span = hoops.Head.Match(Some: static hoop => -Orientation(hoop.Force.Real), None: () => Orientation((middles[^1] - middles[0]).Real))
           let loads = blocks.Flatten().Strict()
           let weight = loads.Sum(static load => Complex.Abs(load.Force))
           let length = (joints + faces.Flatten()).Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0])))
           from loaded in (Fault.Unless(span is not 0, GeometryReason.Degenerate, (middles[0], middles[^1])),
                   Fault.Unless(weight is > 0d and < double.PositiveInfinity, GeometryReason.Degenerate, weight),
                   Fault.Unless(length is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, length))
               .Apply(static (_, _, _) => unit).As()
           let loading = new Loading(loads, middles[0], length, weight)
           let ring = new RigidBlockRing(joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), faces.Map(static row => row.Strict()).Strict(),
               tolerance, friction, hoops.Strict(), loading, (sense, span))
           from finite in Fault.Unless(loading.Carried.ForAll(static row => Complex.IsFinite(row.Force) && double.IsFinite(row.Moment)) && ring._sections.ForAll(static section => section.IsFinite),
               GeometryReason.OutOfRange, (length, weight))
           select ring;

    public static Fin<RigidBlockRing> Of(
        Seq<Block> blocks, double density, double tolerance, Seq<Seq<Load>> added = default, Option<Complex> gravity = default, Option<double> friction = default,
        bool dome = false)
        => from paired in Fault.Unless(!blocks.IsEmpty && (added.IsEmpty || added.Count == blocks.Count), GeometryReason.Count, (blocks.Count, added.Count))
           from pull in Load.Pull(gravity)
           from weights in blocks.Map(block => Load.Region(block.Face, density, pull, revolved: dome)).Traverse(identity).As()
           let beds = blocks[0].Start.Cons(blocks.Map(static block => block.End))
               .Zip(blocks.Map(static block => block.Start).Add(blocks[^1].End), Bed).Strict()
           let level = Load.Level(pull)
           let travel = level * Orientation(level.Dot(beds[^1].Center.Middle - beds[0].Center.Middle))
           from ring in Validated(beds.Map(static bed => bed.Center).Strict(),
               weights.Map((weight, block) => toSeq(added.At(block).IfNone([]).Add(weight).OrderBy(load => travel.Dot(load.At)))).Strict(),
               tolerance, beds.Map(static bed => bed.Faces).Strict(), friction, dome ? weights.Map(weight => new Load(weight.At, level * double.Sign(level.Dot(weight.At)))) : [])
           select ring;

    private static (Joint Center, Seq<Joint> Faces) Bed(Joint before, Joint after) {
        (double left, double right) = (Complex.Abs(before.Span), Complex.Abs(after.Span));
        double reach = double.Min(left, right);
        Complex middle = (before.Intrados + after.Intrados) / 2d;
        return (before.Intrados == after.Intrados, before.Extrados == after.Extrados) switch {
            (true, true) => (before, []),
            (false, false) => (new(middle, middle + (before.Span / left + after.Span / right) * (reach / 2d)), [before, after]),
            _ => left <= right ? (before, [after]) : (after, [before]),
        };
    }

    private static Fin<Unit> Loaded(Seq<Seq<Load>> blocks)
        => blocks.Map(static (block, index) => Fault.Unless(block.ForAll(static load => load.IsFinite), GeometryReason.OutOfRange, block, index))
            .Traverse(identity).As().Map(static _ => unit);

    private static Seq<int> Before(Seq<Seq<Load>> blocks) => blocks.Scan(0, static (count, block) => count + block.Count).Strict();

    private static int Orientation(double value) => double.IsNaN(value) ? 0 : double.Sign(value);

    // --- [THRUST]

    public Fin<ThrustLine> Thrust(double thrust, double start, double end)
        => Fault.Unless(Hoops.IsEmpty && double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end), GeometryReason.OutOfRange, (thrust, start, end))
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    public Fin<ThrustLine> Estimate() {
        (Complex foot, double trial) = (Joints[0].Middle, Complex.Abs(Resultant));
        Complex chord = Joints[^1].Middle - foot;
        int crown = Joints.Map((joint, bed) => (Apart: double.Abs(Off(joint.Middle)), Bed: bed)).MaxBy(static row => row.Apart).Bed;
        return Thrust(trial, 0d, 0d).Bind(line => Thrust(trial * Off(line.Joints[crown].At) / Off(Joints[crown].Middle), 0d, 0d));

        double Off(Complex at) => chord.Cross(at - foot);
    }

    public Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(Option<ThrustBand> band = default, CancellationToken token = default)
        => WithSolver(solver => Range(solver, band.IfNone(ThrustBand.Ring), None, token), token);

    private Fin<(Option<ThrustLine> Least, Option<ThrustLine> Greatest)> Range(
        HighsLpSolver solver, ThrustBand band, Option<ThrustLine> minimum, CancellationToken token)
        => from posed in Pose(solver, (double)band, token)
           from least in minimum.Match(
               Some: static line => Some(line),
               None: () => Extreme(solver, HighsObjectiveSense.kMinimize, band, token))
           from greatest in Extreme(solver, HighsObjectiveSense.kMaximize, band, token)
           select (least, greatest);

    public Fin<ThrustLine> Closest(double accuracy = 1e-7, CancellationToken token = default)
        => WithSolver(solver => Narrowest(solver, accuracy, token).Bind(narrowest => Resolved(narrowest.State)), token);

    public Fin<ThrustAssessment> Assess(Seq<ThrustBand> preferred, double accuracy = 1e-7, CancellationToken token = default)
        => WithSolver(solver =>
            from least in LeastThrust(solver, preferred.Add(ThrustBand.Ring).Distinct().Strict(), token)
            from narrowest in Narrowest(solver, accuracy, token)
            let factor = 1d / narrowest.Band
            from assessed in least.Match(
                Some: held => Range(solver, ThrustBand.Ring, held.Band == ThrustBand.Ring ? Some(held.Line) : None, token).Bind(full =>
                    full.Least.ToFin(Fault.Of(StaticsReason.Unsolved, ThrustBand.Ring)).Map(low => new ThrustAssessment(held.Line, factor, Some((held.Band, low, full.Greatest))))),
                None: () => Resolved(narrowest.State).Map(line => new ThrustAssessment(line, factor, None)))
            select assessed, token);

    private Fin<Option<(ThrustBand Band, ThrustLine Line)>> LeastThrust(HighsLpSolver solver, Seq<ThrustBand> bands, CancellationToken token)
        => bands.FoldWhileM(
            Option<(ThrustBand Band, ThrustLine Line)>.None,
            (_, band) => LeastThrust(solver, band, token).Map(line => line.Map(held => (Band: band, Line: held))),
            static pair => pair.State.IsNone).As();

    private Fin<Option<ThrustLine>> LeastThrust(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => Pose(solver, (double)band, token)
            .Bind(_ => Extreme(solver, HighsObjectiveSense.kMinimize, band, token))
            .BindFail(static error => error.HasReason(StaticsReason.Unstable) ? Option<ThrustLine>.None : error);

    public Fin<Option<(double Factor, ThrustLine Line)>> Capacity(Seq<Seq<Load>> live, Option<ThrustBand> band = default, CancellationToken token = default)
        => (Fault.Unless(live.Count == Blocks.Count, GeometryReason.Count, (live.Count, Blocks.Count)), Loaded(live))
            .Apply(static (_, _) => unit).As().Bind(_ => {
                ThrustBand limit = band.IfNone(ThrustBand.Ring);
                Seq<(Complex Force, double Moment)> carried = new Loading(live.Flatten().Strict(), _loading.Origin, _loading.Length, _loading.Weight).Carried;
                return WithSolver(solver => Pose(solver, (double)limit, token, live: Before(live).Map(at => carried[at]).Strict())
                    .Bind(_ => Optimum(solver, () => Collapse(solver, live, limit), token)), token);
            });

    public static Fin<double> Critical(Func<double, Fin<RigidBlockRing>> family, ParameterSpan span, Option<ThrustBand> band = default, double accuracy = 1e-7, CancellationToken token = default)
        => WithSolver(solver => {
            Fin<double> MarginAt(double at) => guard<Error>(!token.IsCancellationRequested, static () => Errors.Cancelled).ToFin()
                .Bind(_ => family(at))
                .Bind(ring => ring.Pose(solver, (double)band.IfNone(ThrustBand.Ring), token, margin: 1d).Bind(_ => ring.Margin(solver, token)));
            return from valid in Fault.Unless(accuracy is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, accuracy)
                   from start in MarginAt(span.Start)
                   from critical in start switch {
                       >= 0d => Fin.Succ(span.Start),
                       _ => from end in MarginAt(span.End)
                            from stable in Fault.Unless(end >= 0d, StaticsReason.Unstable, span)
                            from found in Root(MarginAt, (At: span.Start, Value: start), (At: span.End, Value: end), accuracy)
                            select found,
                   }
                   select critical;
        }, token);

    private Fin<Trial> Narrowest(HighsLpSolver solver, double accuracy, CancellationToken token) {
        return from valid in Fault.Unless(accuracy is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, accuracy)
               from adjust in Pose(solver, 0d, token, margin: 0d)
               from center in TrialAt()
               from narrowest in center.Margin >= 0d ? center with { Band = 0d } : Narrowed(0d, center, adjust)
               select narrowest;

        Fin<Trial> TrialAt()
            => from margin in Margin(solver, token)
               from state in Equilibrium(solver)
               from reset in margin >= 0d ? Accepted(solver.clearSolver(), token) : unit
               select new Trial(margin, _sections.Max(section => state.At(section) switch {
                   var (_, bending, normal) when _sides.Sense * normal > 0d => double.Abs(bending / normal),
                   _ => double.PositiveInfinity,
               }), state);

        Fin<Trial> Narrowed(double low, Trial high, Func<double, Fin<Unit>> adjust)
            => double.Min(double.Lerp(low, high.Band, 0.5d), double.Max(2d * low, (double)ThrustBand.Ring)) switch {
                var middle when high.Band - low <= accuracy || middle <= low || middle >= high.Band => high,
                var middle => adjust(middle).Bind(_ => TrialAt()).Bind(trial => trial.Margin >= 0d
                    ? Narrowed(low, trial with { Band = double.Min(trial.Band, middle) }, adjust)
                    : Narrowed(middle, trial.Band < high.Band ? trial : high, adjust)),
            };
    }

    private static Fin<double> Root(Func<double, Fin<double>> evaluate, (double At, double Value) low, (double At, double Value) high, double accuracy) {
        double whole = high.At - low.At;
        double most = double.Ceiling(double.Log2(whole / accuracy)) + 1d;
        return Within(low, high, 0);

        Fin<double> Within((double At, double Value) below, (double At, double Value) above, int step) {
            (double width, double middle) = (above.At - below.At, double.Lerp(below.At, above.At, 0.5d));
            double crossing = (above.Value * below.At - below.Value * above.At) / (above.Value - below.Value);
            double toward = double.Sign(middle - crossing);
            double truncated = toward * double.Min(0.2d / whole * width * width, double.Abs(middle - crossing)) + crossing;
            double reach = double.Max(0d, (accuracy * double.Exp2(most - step) - width) / 2d);
            double at = middle + double.Clamp(truncated - middle, -reach, reach);
            return width <= accuracy || at <= below.At || at >= above.At ? above.At
                : evaluate(at).Bind(value => value >= 0d ? Within(below, (at, value), step + 1) : Within((at, value), above, step + 1));
        }
    }

    private Fin<ThrustLine> Line(Complex start, Complex end, double horizontal)
        => from polygon in Funicular.Carried(_loading, start, end, horizontal)
           let reaction = polygon.Start.Force / _loading.Weight
           let joints = Crossings(new State(reaction, _loading.Local(start).Cross(reaction), _loading, _before))
           from crossed in Fault.Unless(joints.ForAll(static crossing => crossing.Joint.Contacts.ForAll(static contact => Complex.IsFinite(contact.At))),
               StaticsReason.Unsolved, Joints.Count)
           select new ThrustLine(polygon, joints, _sides.Span, Precision);

    private Seq<(JointThrust Joint, int Before)> Crossings(State state) {
        return _beds.Map(bed => (Joint: Read(bed.Center, bed.Faces.Map(face => Read(face, [])).Strict()), Before: state.Before[bed.Center.Bed])).Strict();

        JointThrust Read(Section section, Seq<JointThrust> faces) {
            (Complex force, double bending, double normal) = state.At(section);
            return new(section.Joint, state.Loading.Weight * force, bending / normal, _sides.Sense, faces);
        }
    }

    private Fin<ThrustLine> Resolved(State state) {
        Seq<(JointThrust Joint, int Before)> joints = Crossings(state);
        return from compressed in Fault.Unless(joints.ForAll(static crossing => crossing.Joint.Contacts.ForAll(static contact => contact.IsCompressed)),
                   StaticsReason.Unsolved, Joints.Count)
               from polygon in Funicular.Balanced(state.Loading, joints[0].Joint.At, joints[^1].Joint.At, state.Reaction, state.Moment)
               select new ThrustLine(polygon, joints, _sides.Span, Precision);
    }

    private Fin<ThrustLine> Fitted(State state, ThrustBand band)
        => from line in Resolved(state)
           from fitted in Fault.Unless(line.Joints.ForAll(joint => line.Contains(joint, band)), StaticsReason.Unsolved, band)
           select line;

    private Fin<(double Factor, ThrustLine Line)> Collapse(HighsLpSolver solver, Seq<Seq<Load>> live, ThrustBand band)
        => from factor in Fault.Ensure(-solver.getObjectiveValue(), static value => value is >= 0d and < double.PositiveInfinity, StaticsReason.Unsolved)
           from state in Equilibrium(solver, live.Map(added => added.Map(load => load with { Force = load.Force * factor })))
           from line in Fitted(state, band)
           select (Factor: factor, Line: line);

    // --- [EQUILIBRIUM]

    private Fin<Func<double, Fin<Unit>>> Pose(HighsLpSolver solver, double band, CancellationToken token, Option<double> margin = default,
        Seq<(Complex Force, double Moment)> live = default) {
        Seq<(Complex Force, double Moment)> pushes = Hoops.Map(hoop => {
            Complex push = hoop.Force / Complex.Abs(hoop.Force);
            return (push, _loading.Local(hoop.At).Cross(push));
        }).Strict();
        Seq<Row> rows = (_sections.Bind(Constraints) + (Hoops.IsEmpty ? [] : Eye())).Strict();
        Seq<Seq<(int Column, double Value)>> entries = rows.Map(row => row.Values.Map((_, column) => (Column: column, Value: row.At(column, band)))
            .Filter(static entry => entry.Value is not 0d).Strict()).Strict();
        Seq<(int Column, double Value)> cells = entries.Flatten().Strict();
        Seq<(int Row, int Column)> changes = rows.Map(static (row, index) => row.Normal.Map((amount, column) => (Amount: amount, Column: column))
            .Filter(static cell => cell.Amount is not 0d).Map(cell => (index, cell.Column))).Flatten();
        double infinity = solver.getInfinity();
        bool thrust = margin.IsNone && live.IsEmpty;
        HighsModel model = new(
            colcost: [thrust ? _sides.Span : 0d, 0d, 0d, thrust ? 0d : -1d, .. pushes.Map(static _ => 0d)],
            collower: [-infinity, -infinity, -infinity, margin.IsSome ? -infinity : 0d, .. pushes.Map(static _ => 0d)],
            colupper: [infinity, infinity, infinity, margin.IfNone(live.IsEmpty ? 0d : infinity), .. pushes.Map(_ => infinity)],
            rowlower: [.. rows.Map(row => row.Bound(band))],
            rowupper: [.. rows.Map((row, index) => Hoops.IsEmpty || index < rows.Count - 3 ? infinity : row.Lower)],
            astart: [.. entries.Scan(0, static (offset, row) => offset + row.Count).Init],
            aindex: [.. cells.Map(static cell => cell.Column)],
            avalue: [.. cells.Map(static cell => cell.Value)],
            a_format: HighsMatrixFormat.kRowwise);
        return Accepted(solver.passLp(model), token).Map<Func<double, Fin<Unit>>>(_ => Adjust);

        Seq<(Complex Force, double Moment)> Forces(int bed)
            => [(Complex.One, 0d), (Complex.ImaginaryOne, 0d), (Complex.Zero, 1d), live.IsEmpty ? default : live[bed], .. pushes.Take(bed)];

        Seq<Row> Constraints(Section section) {
            int sense = _sides.Sense;
            Seq<(double Moment, double Shift, double Slide)> terms = Forces(section.Bed).Map(section.Terms).Strict();
            Seq<double> normal = terms.Map(term => sense * term.Shift).Strict();
            double shift = -sense * section.Dead.Shift;
            return [.. Seq(sense, -sense).Map(sign => new Row(-sign * section.Dead.Moment,
                    terms.Map((term, column) => margin.IsSome && column is 3 ? -1d : sign * term.Moment).Strict(), shift, normal)),
                new(CompressionResolution + shift, normal),
                .. Friction.ToSeq().Bind(friction => Seq(-1d, 1d).Map(sign => new Row(friction * shift - sign * section.Dead.Slide,
                    terms.Zip(normal, (term, pressure) => sign * term.Slide + friction * pressure).Strict())))];
        }

        Seq<Row> Eye() {
            (Complex force, double moment) = _loading.Carried[^1];
            Seq<(Complex Force, double Moment)> terms = Forces(Blocks.Count);
            return [
                new(-force.Real, terms.Map(static load => load.Force.Real)),
                new(-force.Imaginary, terms.Map(static load => load.Force.Imaginary)),
                new(-moment, terms.Map(static load => load.Moment)),
            ];
        }

        Fin<Unit> Adjust(double width)
            => Accepted(solver.changeRowsBoundsByRange(0, rows.Count - 1, [.. rows.Map(row => row.Bound(width))], model.rowupper), token)
                .Bind(_ => changes.FoldM(unit, (_, cell) =>
                    Accepted(solver.changeCoeff(cell.Row, cell.Column, rows[cell.Row].At(cell.Column, width)), token)).As());
    }

    private Fin<double> Margin(HighsLpSolver solver, CancellationToken token)
        => from status in Solve(solver, token)
           from optimal in Fault.Unless(status is HighsModelStatus.kOptimal, StaticsReason.Unsolved, status)
           from margin in Fault.Ensure(-solver.getObjectiveValue(), double.IsFinite, StaticsReason.Unsolved)
           select margin;

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, ThrustBand band, CancellationToken token)
        => Accepted(solver.changeObjectiveSense(sense), token)
            .Bind(_ => Optimum(solver, () => Equilibrium(solver).Bind(state => Fitted(state, band)), token));

    // --- [SOLVER]

    private Fin<Option<T>> Optimum<T>(HighsLpSolver solver, Func<Fin<T>> read, CancellationToken token)
        => Solve(solver, token).Bind(status => status is HighsModelStatus.kUnbounded ? Option<T>.None : read().Map(Some));

    private Fin<State> Equilibrium(HighsLpSolver solver, Seq<Seq<Load>> live = default) {
        return solver.getSolution().colvalue switch {
            [var horizontal, var vertical, var moment, _] when live.IsEmpty => new State(new Complex(horizontal, vertical), moment, _loading, _before),
            [var horizontal, var vertical, var moment, _, .. var pushes] => LoadedState(new Complex(horizontal, vertical), moment, pushes),
            var solution => Fault.Of(GeometryReason.Count, solution.Length),
        };

        State LoadedState(Complex reaction, double moment, double[] pushes) {
            Seq<Seq<Load>> blocks = Blocks.Take(_beds.Count - 1).Map((block, bed) => (block + live.At(bed).IfNone([])
                + Hoops.At(bed).Map(hoop => hoop with { Force = pushes[bed] * _loading.Weight / Complex.Abs(hoop.Force) * hoop.Force }).ToSeq()).Strict()).Strict();
            return new(reaction, moment, new(blocks.Flatten().Strict(), _loading.Origin, _loading.Length, _loading.Weight), Before(blocks));
        }
    }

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
                solver.setIntOptionValue("simplex_strategy", 4),
                solver.setIntOptionValue("simplex_scale_strategy", 0),
                solver.setDoubleOptionValue("small_matrix_value", SolverFeasibility / 10d),
                solver.setDoubleOptionValue("primal_feasibility_tolerance", SolverFeasibility),
                solver.setDoubleOptionValue("dual_feasibility_tolerance", SolverFeasibility))
            .TraverseM(status => Accepted(status, token)).As().Bind(_ => solve(solver));
    }
}
