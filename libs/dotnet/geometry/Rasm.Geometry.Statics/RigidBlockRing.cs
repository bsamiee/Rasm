using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Highs;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Statics;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stone between two beds, weighed by its face")]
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
           from starts in edge.AtLengths(spans.Map(static span => span.Start).Strict())
           from ends in edge.AtLengths(spans.Map(static span => span.End).Strict())
           select starts.Zip(ends).Map(cut => Between(edge, cut.First.Parameter, cut.Second.Parameter, depth, chordTolerance, aim)).Strict();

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

[Description("Stones on their beds from one support to the other, or up a slice of a dome from its springing to its open eye")]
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

        public double Bending(State state) => state.Moment * Reach + Dead.Moment - Middle.Cross(state.Reaction);
    }

    private sealed record State(Complex Reaction, double Moment, Seq<double> Pushes) {
        public State Scaled(double ratio) => new(Reaction * ratio, Moment * ratio, Pushes.Map(push => push * ratio).Strict());
    }

    private sealed record Trial(double Margin, double Band, State State);

    [Description("What the program may add to the reaction, an amount within its limits of a load that acts before a bed or of slack in every bed")]
    private sealed record Column(Func<int, (Complex Force, double Moment)> Carried) {
        public double Cost { get; init; }
        public double Slack { get; init; }
        public (double Lower, double Upper) Limits { get; init; }
    }

    private const double SolverFeasibility = 1e-10;
    private const int PrimalSimplex = 4;
    private const int Unscaled = 0;
    private const double CompressionResolution = 10d * SolverFeasibility;
    private readonly Loading _loading;
    private readonly Seq<(Section Center, Seq<Section> Faces)> _beds;
    private readonly Seq<Section> _sections;
    private readonly (int Sense, int Span) _sides;

    public Seq<Joint> Joints { get; }

    public Seq<Seq<Load>> Blocks { get; }

    public Seq<Seq<Joint>> Faces { get; }

    public double Tolerance { get; }

    public Option<double> Friction { get; }

    [Description("Way the closed ring of each course pushes its stone, by as much as it takes. A ring with these is a slice of a dome whose last joint is open and carries nothing, and none makes an arch")]
    public Seq<Load> Hoops { get; }

    private RigidBlockRing(Seq<Joint> joints, Seq<Seq<Load>> blocks, Seq<Seq<Joint>> faces, double tolerance, Option<double> friction, Seq<Load> hoops, Loading loading, (int Sense, int Span) sides) {
        (Joints, Blocks, Faces, Tolerance, Friction, Hoops, _loading, _sides) = (joints, blocks, faces, tolerance, friction, hoops, loading, sides);
        Seq<int> before = Before(blocks);
        _beds = joints.Take(hoops.IsEmpty ? joints.Count : joints.Count - 1).Map((joint, bed) => (
            Center: Section.Of(loading, joint, bed, before[bed]),
            Faces: faces.At(bed).IfNone([]).Map(face => Section.Of(loading, face, bed, before[bed])).Strict())).Strict();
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
           let sides = joints.Map((joint, ordinal) => (Center: joint, Faces: faces.At(ordinal).IfNone([]).Strict())).Strict()
           let middles = joints.Map(static joint => joint.Middle).Strict()
           let travels = middles.Zip(middles.Tail, static (first, next) => next - first).Strict()
           let senses = sides.Zip(travels.Add(travels[^1])).Bind(static bed => bed.First.Center.Cons(bed.First.Faces)
               .Map(joint => Orientation((joint.Span / Complex.Abs(joint.Span)).Cross(bed.Second / Complex.Abs(bed.Second))))).Distinct().Strict()
           from sense in Fault.Unless(senses is [-1 or 1], GeometryReason.Shape, senses).Map(_ => senses[0])
           let span = hoops.Head.Match(Some: static hoop => -Orientation(hoop.Force.Real), None: () => Orientation((middles[^1] - middles[0]).Real))
           let weight = blocks.Flatten().Sum(static load => Complex.Abs(load.Force))
           let length = (joints + faces.Flatten()).Max(joint => double.Max(Complex.Abs(joint.Intrados - middles[0]), Complex.Abs(joint.Extrados - middles[0])))
           from loaded in (Fault.Unless(span is not 0, GeometryReason.Degenerate, (middles[0], middles[^1])),
                   Fault.Unless(weight is > 0d and < double.PositiveInfinity, GeometryReason.Degenerate, weight),
                   Fault.Unless(length is > 0d and < double.PositiveInfinity, GeometryReason.OutOfRange, length))
               .Apply(static (_, _, _) => unit).As()
           let loading = new Loading(blocks.Flatten().Strict(), middles[0], length, weight)
           let ring = new RigidBlockRing(joints.Strict(), blocks.Map(static block => block.Strict()).Strict(), faces.Map(static row => row.Strict()).Strict(),
               tolerance, friction, hoops.Strict(), loading, (sense, span))
           from finite in Fault.Unless(loading.Carried.ForAll(static row => Complex.IsFinite(row.Force) && double.IsFinite(row.Moment)) && ring._sections.ForAll(static section => section.IsFinite),
               GeometryReason.OutOfRange, (length, weight))
           select ring;

    public static Fin<RigidBlockRing> Of(
        Seq<Block> blocks, double density, double tolerance, Seq<Seq<Load>> added = default, Option<Complex> gravity = default, Option<double> friction = default,
        [Description("The blocks are the courses of a dome laid so far, from its springing up, in a slice one radian wide about the line through the origin along gravity")] bool dome = false)
        => from paired in Fault.Unless(!blocks.IsEmpty && (added.IsEmpty || added.Count == blocks.Count), GeometryReason.Count, (blocks.Count, added.Count))
           from pull in Load.Pull(gravity)
           from weights in blocks.Map(block => Load.Region(block.Face, density, pull, revolved: dome)).Traverse(identity).As()
           let beds = toSeq(Enumerable.Range(0, blocks.Count + 1)).Map(at => Bed(((at > 0 ? blocks.At(at - 1) : None).Map(static block => block.End).ToSeq()
               + blocks.At(at).Map(static block => block.Start).ToSeq()).Distinct().Strict())).Strict()
           let level = Load.Level(pull)
           let travel = level * Orientation(level.Dot(beds[^1].Center.Middle - beds[0].Center.Middle))
           from ring in Validated(beds.Map(static bed => bed.Center).Strict(),
               weights.Map((weight, block) => toSeq(added.At(block).IfNone([]).Add(weight).OrderBy(load => travel.Dot(load.At)))).Strict(),
               tolerance, beds.Map(static bed => bed.Faces).Strict(), friction, dome ? weights.Map(weight => new Load(weight.At, level * double.Sign(level.Dot(weight.At)))) : [])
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
        => Fault.Unless(Hoops.IsEmpty && double.IsFinite(thrust) && double.IsFinite(start) && double.IsFinite(end), GeometryReason.OutOfRange, (thrust, start, end))
            .Bind(_ => Line(Joints[0].At(start), Joints[^1].At(end), _sides.Span * thrust));

    [Description("The line through the middle of both feet and of the bed farthest from the chord between them, without the solver. It shows about where the thrust runs while the exact line is worked out")]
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
                return WithSolver(solver => Pose(solver, (double)limit, 0d, new Column(bed => carried[before[bed]]) { Cost = -1d, Limits = (0d, double.PositiveInfinity) }, token)
                    .Bind(_ => Optimum(solver, () => Collapse(solver, live, limit), token)), token);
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
                            from found in Root(MarginAt, (At: span.Start, Value: start), (At: span.End, Value: end), accuracy)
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

    [Description("Least value found not below 0, within the accuracy of one below it, by the ITP method of Oliveira and Takahashi (2020). It takes one step more than halving at the most, and few where the values run smoothly")]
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
           let joints = Crossings(new State(reaction, _loading.Local(start).Cross(reaction), []))
           from crossed in Fault.Unless(joints.ForAll(static crossing => crossing.Joint.Contacts.ForAll(static contact => Complex.IsFinite(contact.At))),
               StaticsReason.Unsolved, Joints.Count)
           select new ThrustLine(polygon, joints, _sides.Span, Precision);

    private Seq<(JointThrust Joint, int Before)> Crossings(State state) {
        return _beds.Map(bed => (Joint: Read(bed.Center, bed.Faces.Map(face => Read(face, [])).Strict()), bed.Center.Before)).Strict();

        JointThrust Read(Section section, Seq<JointThrust> faces)
            => new(section.Joint, _loading.Weight * (state.Reaction + _loading.Carried[section.Before].Force),
                section.Bending(state) / section.Normal(state.Reaction), _sides.Sense, faces);
    }

    private (RigidBlockRing Ring, State State) Carrying(Seq<Seq<Load>> added, State state) {
        Seq<Seq<Load>> blocks = Blocks.Zip(added, static (own, more) => (own + more).Strict()).Strict();
        Loading loading = new(blocks.Flatten().Strict(), _loading.Origin, _loading.Length, blocks.Flatten().Sum(static load => Complex.Abs(load.Force)));
        return (new(Joints, blocks, Faces, Tolerance, Friction, Hoops, loading, _sides), state.Scaled(_loading.Weight / loading.Weight));
    }

    private (RigidBlockRing Ring, State State) Pushed(State state)
        => Hoops.IsEmpty ? (this, state)
            : Carrying(Hoops.Zip(state.Pushes, (hoop, push) => Seq(hoop with { Force = push * _loading.Weight / Complex.Abs(hoop.Force) * hoop.Force })).Strict(), state);

    private Fin<ThrustLine> Resolved(State state) {
        (RigidBlockRing ring, State held) = Pushed(state);
        Seq<(JointThrust Joint, int Before)> joints = ring.Crossings(held);
        Loading loading = new(ring._loading.Loads.Take(joints[^1].Before).Strict(), ring._loading.Origin, ring._loading.Length, ring._loading.Weight);
        return from compressed in Fault.Unless(joints.ForAll(static crossing => crossing.Joint.Contacts.ForAll(static contact => contact.IsCompressed)),
                   StaticsReason.Unsolved, Joints.Count)
               from polygon in Funicular.Balanced(loading, joints[0].Joint.At, joints[^1].Joint.At, held.Reaction, held.Moment)
               select new ThrustLine(polygon, joints, _sides.Span, Precision);
    }

    private Fin<ThrustLine> Fitted(State state, ThrustBand band)
        => from line in Resolved(state)
           from fitted in Fault.Unless(line.Joints.ForAll(joint => line.Contains(joint, band)), StaticsReason.Unsolved, band)
           select line;

    private Fin<(double Factor, ThrustLine Line)> Collapse(HighsLpSolver solver, Seq<Seq<Load>> live, ThrustBand band)
        => from state in Equilibrium(solver)
           let factor = -solver.getObjectiveValue()
           from finite in Fault.Unless(factor is >= 0d and < double.PositiveInfinity, StaticsReason.Unsolved, factor)
           let loaded = Carrying(live.Map(added => added.Map(load => load with { Force = load.Force * factor })), state)
           from line in loaded.Ring.Fitted(loaded.State, band)
           select (Factor: factor, Line: line);

    // --- [EQUILIBRIUM]

    private HighsModel Program(double band, double horizontal, Seq<Column> columns) {
        int width = 3 + columns.Count;
        Seq<(double Lower, double[] Values)> rows = (_sections.Bind(section => Rows(section, band, columns)) + (Hoops.IsEmpty ? [] : Eye(columns))).Strict();
        return new(
            colcost: [horizontal, 0d, 0d, .. columns.Map(static column => column.Cost)],
            collower: [double.NegativeInfinity, double.NegativeInfinity, double.NegativeInfinity, .. columns.Map(static column => column.Limits.Lower)],
            colupper: [double.PositiveInfinity, double.PositiveInfinity, double.PositiveInfinity, .. columns.Map(static column => column.Limits.Upper)],
            rowlower: [.. rows.Map(static row => row.Lower)],
            rowupper: [.. rows.Map((row, index) => Hoops.IsEmpty || index < rows.Count - 3 ? double.PositiveInfinity : row.Lower)],
            astart: [.. Enumerable.Range(0, rows.Count).Select(row => row * width)],
            aindex: [.. Enumerable.Range(0, rows.Count * width).Select(cell => cell % width)],
            avalue: [.. rows.AsEnumerable().SelectMany(static row => row.Values)],
            a_format: HighsMatrixFormat.kRowwise);
    }

    private Seq<(double Lower, double[] Values)> Rows(Section section, double band, Seq<Column> columns) {
        int sense = _sides.Sense;
        Complex offset = section.UnitHalf * band;
        Complex low = sense * (section.Middle - offset);
        Complex high = sense * (section.Middle + offset);
        Complex normal = sense * section.UnitHalf;
        double moment = sense * section.Reach;
        Seq<(double Moment, double Shift, double Slide, double Slack)> added = columns.Map(column => (Terms: section.Terms(column.Carried(section.Bed)), column.Slack))
            .Map(row => (sense * row.Terms.Moment, sense * row.Terms.Shift, row.Terms.Slide, row.Slack)).Strict();
        return Seq<(double Lower, double[] Values)>(
            (-sense * (section.Dead.Moment + section.Dead.Shift * band), [low.Imaginary, -low.Real, moment, .. added.Map(terms => terms.Moment + band * terms.Shift - terms.Slack)]),
            (sense * (section.Dead.Moment - section.Dead.Shift * band), [-high.Imaginary, high.Real, -moment, .. added.Map(terms => band * terms.Shift - terms.Moment - terms.Slack)]),
            (CompressionResolution - sense * section.Dead.Shift, [-normal.Imaginary, normal.Real, 0d, .. added.Map(static terms => terms.Shift)]))
            + Friction.ToSeq().Bind(friction => Seq(-1d, 1d).Map(side => (
                Lower: -side * section.Dead.Slide - friction * sense * section.Dead.Shift,
                Values: (double[])[side * section.UnitHalf.Real - friction * normal.Imaginary, side * section.UnitHalf.Imaginary + friction * normal.Real, 0d, .. added.Map(terms => side * terms.Slide + friction * terms.Shift)])));
    }

    [Description("Balance of the whole slice at its open eye, across, up and about the first joint")]
    private Seq<(double Lower, double[] Values)> Eye(Seq<Column> columns) {
        (Complex force, double moment) = _loading.Carried[^1];
        Seq<(Complex Force, double Moment)> added = columns.Map(column => column.Carried(Blocks.Count)).Strict();
        return [
            (-force.Real, [1d, 0d, 0d, .. added.Map(static load => load.Force.Real)]),
            (-force.Imaginary, [0d, 1d, 0d, .. added.Map(static load => load.Force.Imaginary)]),
            (-moment, [0d, 0d, 1d, .. added.Map(static load => load.Moment)]),
        ];
    }

    private Fin<Trial> Margin(HighsLpSolver solver, double band, CancellationToken token)
        => from posed in Pose(solver, band, 0d, new Column(static _ => default) { Cost = -1d, Slack = 1d, Limits = (double.NegativeInfinity, 1d) }, token)
           from status in Solve(solver, token)
           from optimal in Fault.Unless(status is HighsModelStatus.kOptimal, StaticsReason.Unsolved, status)
           from state in Equilibrium(solver)
           let margin = -solver.getObjectiveValue()
           from finite in Fault.Unless(double.IsFinite(margin), StaticsReason.Unsolved, margin)
           let pushed = Pushed(state)
           select new Trial(margin, pushed.Ring._sections.Max(section => (_sides.Sense * section.Normal(pushed.State.Reaction)) switch {
               > 0d and var normal => double.Abs(section.Bending(pushed.State)) / normal,
               _ => double.PositiveInfinity,
           }), state);

    private Fin<Option<ThrustLine>> Extreme(HighsLpSolver solver, HighsObjectiveSense sense, ThrustBand band, CancellationToken token)
        => Accepted(solver.changeObjectiveSense(sense), token)
            .Bind(_ => Optimum(solver, () => Equilibrium(solver).Bind(state => Fitted(state, band)), token));

    // --- [SOLVER]

    private Fin<Unit> PoseThrust(HighsLpSolver solver, ThrustBand band, CancellationToken token)
        => Pose(solver, (double)band, _sides.Span, new Column(static _ => default), token);

    private Fin<Unit> Pose(HighsLpSolver solver, double band, double horizontal, Column added, CancellationToken token)
        => Accepted(solver.passLp(Program(band, horizontal, added.Cons(Hoops.Map((hoop, block) => {
            Complex push = hoop.Force / Complex.Abs(hoop.Force);
            double moment = _loading.Local(hoop.At).Cross(push);
            return new Column(bed => bed > block ? (push, moment) : default) { Limits = (0d, double.PositiveInfinity) };
        })).Strict())), token);

    private Fin<Option<T>> Optimum<T>(HighsLpSolver solver, Func<Fin<T>> read, CancellationToken token)
        => Solve(solver, token).Bind(status => status is HighsModelStatus.kUnbounded ? Option<T>.None : read().Map(Some));

    private static Fin<State> Equilibrium(HighsLpSolver solver)
        => solver.getSolution().colvalue switch {
            [var horizontal, var vertical, var moment, _, .. var pushes] => new State(new Complex(horizontal, vertical), moment, toSeq(pushes)),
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
