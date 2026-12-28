using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Taper(double Angle) {
    public ExtrudeCornerType Corners { get; init; } = ExtrudeCornerType.Sharp;
    public Option<Point3d> Base { get; init; }
    public Option<Plane> Reference { get; init; }
}

public closed record Sweep : IOperation<Seq<SurfaceSection>, Shapes<Brep>> {
    public sealed record Straight(Vector3d Direction) : Sweep {
        public bool BothSides { get; init; }
        public Option<Taper> Taper { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : Sweep;

    public sealed record AlongPath(Curve Path) : Sweep;

    public sealed record Revolved(Line Axis) : Sweep {
        public Interval Angles { get; init; } = new(0d, double.Tau);
        public Option<Curve> Rail { get; init; }
        public bool ScaleHeight { get; init; }
    }

    public sealed record OnRail(Rail Rail) : Sweep {
        public SweepBlend Blend { get; init; } = SweepBlend.Local;
        public SweepMiter Miter { get; init; } = SweepMiter.None;
        public bool RefitRail { get; init; } = true;
    }

    public sealed record OnRails(BoundaryCurve First, BoundaryCurve Second) : Sweep {
        public bool MaintainHeight { get; init; }
        public bool AutoAdjust { get; init; } = true;
        public bool InParts { get; init; }
        public Seq<Point2d> Slashes { get; init; }
        public bool PreserveFirstShape { get; init; }
        public bool PreserveLastShape { get; init; }
    }

    public bool Cap { get; init; }
    public bool Closed { get; init; }
    public Option<CurveRebuild> Fit { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<SurfaceSection> sections) {
        Option<double> cap = Conversions.Present(Cap && this is not Revolved { Rail.IsNone: true }, conditions.Tolerances.Absolute);
        Seq<GeometryBase> guides = this switch {
            Straight or ToPoint => [],
            AlongPath along => [along.Path],
            Revolved revolution => [.. revolution.Rail.ToSeq()],
            OnRail one => one.Rail.Guides,
            OnRails two => two.First.Held + two.Second.Held,
        };
        return Calls.OnGeometry(guides + sections.Bind(static section => section.Held), (this switch {
            OnRail one => BrepEdit.Outward(Swept(conditions, one, sections), cap).Map(static made => new Shapes<Brep>(made)),
            OnRails two => BrepEdit.Outward(Swept(conditions, two, sections), cap).Map(static made => new Shapes<Brep>(made)),
            Straight or ToPoint or AlongPath or Revolved =>
                from open in IO.lift(Fault.Unless(!Closed && Fit.IsNone, RhinoReason.Unsupported, (Closed, Fit)))
                from order in IO.lift(() => SectionOrder.Of(sections))
                from drawn in IO.lift(Fault.Unless(order.Start.IsNone && order.End.IsNone, RhinoReason.Mismatched, (order.Start, order.End)))
                from profiles in order.Plain
                from pieces in Scopes.Transfer(profiles.Map(profile => BrepEdit.Outward(Extruded(conditions.Tolerances, profile), cap)))
                select Shapes<Brep>.Sourced(pieces, static made => new Shapes<Brep>(made)),
        }).Bracket());
    }

    // --- [PROFILES]

    private IO<Seq<Brep>> Extruded(Tolerances tolerances, Curve profile)
        => this switch {
            Straight { Direction: var direction } when !direction.IsValid || direction.IsZero => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.OutOfRange, direction)),
            Straight { Direction: var direction, Taper.IsNone: true, BothSides: false } => Faced(() => Surface.CreateExtrusion(profile, direction)),
            Straight { Direction: var direction, Taper.IsNone: true } =>
                Scopes.Acquired(EditSequence<Curve>.Apply(profile, Step.Transformed<Curve>(Transform.Translation(-direction))))
                    .Bind(start => Faced(() => Surface.CreateExtrusion(start, 2d * direction))).Bracket(),
            Straight { Direction: var direction, BothSides: false, Taper: var tapers } => tapers.ToSeq() switch {
                [{ Reference.IsNone: true } taper] => Calls.Many(() => Brep.CreateFromTaperedExtrude(profile, direction.Length, direction / direction.Length,
                    taper.Base.IfNone(() => profile.PointAtStart), taper.Angle, taper.Corners, tolerances.Absolute, tolerances.Angle)),
                [{ Base.IsNone: true, Corners: ExtrudeCornerType.Sharp } taper] => Calls.Many(() => Brep.CreateFromTaperedExtrudeWithRef(
                    profile, direction / direction.Length, direction.Length, taper.Angle, taper.Reference.IfNone(Plane.Unset), tolerances.Absolute)),
                _ => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, tapers)),
            },
            ToPoint { Apex: var apex } => Faced(() => Surface.CreateExtrusionToPoint(profile, apex)),
            AlongPath { Path: var path } => Faced(() => SumSurface.Create(profile, path)),
            Revolved { Rail.IsNone: true, ScaleHeight: false, Axis: var axis, Angles: var angles } =>
                Scopes.Acquired(Calls.Of(() => RevSurface.Create(profile, axis, angles.T0, angles.T1)))
                    .Bind(surface => Calls.Of(() => Brep.CreateFromRevSurface(surface, Cap, Cap))).Map(static brep => Seq(brep)).Bracket(),
            Revolved { Rail: { IsSome: true } rail, Axis: var axis, Angles: var angles, ScaleHeight: var scale } when angles == new Interval(0d, double.Tau) =>
                Faced(() => NurbsSurface.CreateRailRevolvedSurface(profile, rail.ValueUnsafe(), axis, scale)),
            Straight or Revolved or OnRail or OnRails => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, this)),
        };

    internal static IO<Seq<Brep>> Faced(Func<Surface?> make, [CallerArgumentExpression(nameof(make))] string expression = "")
        => Scopes.Acquired(Calls.Of(make, expression)).Bind(static surface => Calls.Of(() => Brep.CreateFromSurface(surface))).Map(static brep => Seq(brep)).Bracket();

    // --- [RAILS]

    private IO<Seq<Brep>> Swept(Conditions conditions, OnRail one, Seq<SurfaceSection> sections)
        => from rail in IO.lift(() => one.Rail.ForSweep)
           from laid in SurfaceSection.Repeated(conditions, one.Rail, sections)
           from order in IO.lift(() => SectionOrder.Of(laid, one.Rail.Path))
           from shapes in order.Plain
           let stations = order.Between.Bind(static row => row.At)
           let fit = CurveRebuild.Settings(Fit)
           from made in stations switch {
               [] => Calls.Many(() => Brep.CreateFromSweep(rail.Path, shapes, Conversions.Unset(order.Start), Conversions.Unset(order.End), rail.Frame, rail.Up,
                   Closed, one.Blend, one.Miter, conditions.Tolerances.Absolute, fit.Mode, fit.Points, fit.Accuracy, one.RefitRail)),
               _ when !one.RefitRail || rail.Frame is SweepFrame.AlignWithSurface || order.Start.IsSome || order.End.IsSome =>
                   IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (stations, one.RefitRail, one.Rail.Alignment))),
               _ => from sweeper in IO.lift(() => new SweepOneRail {
                   SweepTolerance = conditions.Tolerances.Absolute,
                   AngleToleranceRadians = conditions.Tolerances.Angle,
                   ClosedSweep = Closed,
                   GlobalShapeBlending = one.Blend is SweepBlend.Global,
                   MiterType = (int)one.Miter,
               })
                    from aligned in when(rail.Frame is SweepFrame.Roadlike, IO.lift(() => sweeper.SetRoadlikeUpDirection(rail.Up))).As()
                    from swept in Calls.Many(() => CurveRebuild.Applied(Fit,
                        () => sweeper.PerformSweep(rail.Path, shapes, stations),
                        count => sweeper.PerformSweepRebuild(rail.Path, shapes, stations, count),
                        accuracy => sweeper.PerformSweepRefit(rail.Path, shapes, stations, accuracy)))
                    select swept,
           }
           select made;

    private IO<Seq<Brep>> Swept(Conditions conditions, OnRails two, Seq<SurfaceSection> sections)
        => from first in two.First.Rail(0)
           from second in two.Second.Rail(1)
           from order in IO.lift(() => SectionOrder.Of(sections, first, second))
           from shapes in order.Plain
           from slashes in IO.lift(Calls.Each(two.Slashes, static (slash, index) =>
               Fault.Unless(slash is { X: >= 0d and <= 1d, Y: >= 0d and <= 1d }, RhinoReason.OutOfRange, slash, index)))
           let ends = (Start: Conversions.Unset(order.Start), End: Conversions.Unset(order.End))
           let stationed = !order.Between[0].At.IsEmpty
           let pointed = order.Start.IsSome || order.End.IsSome
           let constrained = two.First.Continues || two.Second.Continues || !two.Slashes.IsEmpty || two.PreserveFirstShape || two.PreserveLastShape
           let fit = CurveRebuild.Settings(Fit)
           from made in (stationed, two.InParts, constrained) switch {
               (false, true, false) when !pointed && Fit.IsNone && !two.MaintainHeight && two.AutoAdjust =>
                   Calls.Many(() => Brep.CreateFromSweepInParts(first, second, shapes, [], Closed, conditions.Tolerances.Absolute)),
               (false, false, false) => Calls.Many(() => Brep.CreateFromSweep(first, second, shapes, ends.Start, ends.End, Closed, conditions.Tolerances.Absolute,
                   fit.Mode, fit.Points, fit.Accuracy, two.MaintainHeight, two.AutoAdjust)),
               (false, false, true) when two.AutoAdjust => Calls.Many(() => Brep.CreateFromSweep(first, second, shapes, two.Slashes, ends.Start, ends.End, Closed,
                   conditions.Tolerances.Absolute, fit.Mode, fit.Points, fit.Accuracy, two.MaintainHeight, two.First.Continuity.IfNone(BlendContinuity.Position),
                   two.Second.Continuity.IfNone(BlendContinuity.Position), two.PreserveFirstShape, two.PreserveLastShape)),
               (true, false, false) when !pointed =>
                   from sweeper in IO.lift(() => new SweepTwoRail {
                       SweepTolerance = conditions.Tolerances.Absolute,
                       AngleToleranceRadians = conditions.Tolerances.Angle,
                       ClosedSweep = Closed,
                       MaintainHeight = two.MaintainHeight,
                       UseLegacySweeper = true,
                   })
                   let firsts = order.Between.Map(static row => row.At[0])
                   let seconds = order.Between.Map(static row => row.At[1])
                   from swept in Calls.Many(() => CurveRebuild.Applied(Fit,
                       () => sweeper.PerformSweep(first, second, shapes, firsts, seconds),
                       count => sweeper.PerformSweepRebuild(first, second, shapes, firsts, seconds, count),
                       accuracy => sweeper.PerformSweepRefit(first, second, shapes, firsts, seconds, accuracy)))
                   select swept,
               _ => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, two)),
           }
           select made;
}

public sealed record Pipe(Law Radius) : IOperation<Curve, Shapes<Brep>> {
    public Spacing Spacing { get; init; } = new Spacing.Count(2);
    public CurveMeasure RadiusMeasure { get; init; } = CurveMeasure.NormalizedLength;
    public Option<Law> Inner { get; init; }
    public PipeCapMode Cap { get; init; } = PipeCapMode.Round;
    public bool LocalBlending { get; init; }
    public bool FitRail { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Curve rail)
        => Calls.OnGeometry([rail],
            from stations in IO.lift(() => Spacing.Coordinates(conditions.Tolerances, rail, RadiusMeasure))
            from present in IO.lift(Fault.Unless(!stations.IsEmpty, RhinoReason.Missing, Spacing))
            let domain = rail.Domain
            from samples in IO.lift(Calls.Each(stations, (station, index) => {
                double outer = Radius.At(station.Coordinate);
                Option<double> inner = Inner.Map(law => law.At(station.Coordinate));
                return Fault.Unless(outer is > 0d and < double.PositiveInfinity && inner.ForAll(radius => radius > 0d && radius < outer),
                        RhinoReason.OutOfRange, (station.Parameter, outer, inner), index)
                    .Map(_ => (Parameter: domain.NormalizedParameterAt(station.Parameter), Outer: outer, Inner: inner));
            }))
            let parameters = samples.Map(static row => row.Parameter)
            let radii = samples.Map(static row => row.Outer)
            from piped in Calls.Many(() => Inner.IsSome
                ? Brep.CreateThickPipe(rail, parameters, samples.Choose(static row => row.Inner), radii,
                    LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)
                : Brep.CreatePipe(rail, parameters, radii, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))
            select new Shapes<Brep>(piped));
}
