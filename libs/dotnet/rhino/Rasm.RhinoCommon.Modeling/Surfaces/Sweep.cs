using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class RailUse {
    public static readonly RailUse Refit = new(), Kept = new(), Segmented = new();
}

public closed record Taper {
    public sealed record FromBase(double Angle) : Taper {
        public ExtrudeCornerType Corners { get; init; } = ExtrudeCornerType.Sharp;
        public Option<Point3d> Base { get; init; }
    }

    public sealed record FromPlane(double Angle, Plane Reference) : Taper;
}

public closed record RailSolve {
    public sealed record Adjusted : RailSolve {
        public bool AutoAdjust { get; init; } = true;
    }

    public sealed record Continuous(BlendContinuity First, BlendContinuity Second) : RailSolve {
        public Seq<Point2d> Slashes { get; init; }
        public bool PreserveFirstShape { get; init; }
        public bool PreserveLastShape { get; init; }
    }

    public sealed record InParts : RailSolve;
}

public sealed record SweepEnds {
    public bool Closed { get; init; }
    public Option<Point3d> Start { get; init; }
    public Option<Point3d> End { get; init; }
    public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();
}

public closed record ProfilePlacing {
    public IO<Seq<(Curve Profile, double At)>> Stations(Conditions conditions, Rail rail, Seq<Curve> profiles)
        => (this, profiles) switch {
            (At { Parameters: var parameters }, var given) when given.Count == parameters.Count
                => IO.pure(given.Zip(parameters, static (profile, at) => (Profile: profile, At: at))),
            (Driven driven, [var profile])
                => from placed in IO.lift(() => new FrameArray.Along(rail, driven.Spacing).Placements(conditions.Tolerances, driven.Basis, driven.Placement))
                   from copies in Products.Acquired(Products.Transfer(placed.Map(row => EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(row.Xform)]))))
                   select copies.Zip(placed, static (copy, row) => (Profile: copy, At: row.Station.Parameter)),
            (At or Driven or AsDrawn or OnBoth, var given) => IO.fail<Seq<(Curve Profile, double At)>>(Fault.Of(RhinoReason.Mismatched, (Placing: this, Profiles: given.Count))),
        };

    public sealed record AsDrawn : ProfilePlacing;

    public sealed record At(Seq<double> Parameters) : ProfilePlacing;

    public sealed record OnBoth(Seq<(double First, double Second)> Parameters) : ProfilePlacing;

    public sealed record Driven(Plane Basis, Spacing Spacing) : ProfilePlacing {
        public LawPlacement Placement { get; init; } = new();
    }
}

public closed record Sweep : IOperation<Seq<Curve>, Shapes<Brep>> {
    public abstract IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles);

    private static IO<Shapes<Brep>> Profiled(Seq<Curve> profiles, Func<Curve, IO<Seq<Brep>>> swept)
        => Products.Transfer(profiles.Map(swept)).Map(static pieces => new Shapes<Brep>(pieces.Bind(static made => made)) {
            Sources = pieces.Map(static (made, index) => made.Map(_ => Seq(index))).Bind(static rows => rows),
        });

    private static IO<Seq<Brep>> Faced(IO<Surface> made)
        => Products.Acquired(made).Bind(static surface => Products.Of(() => Brep.CreateFromSurface(surface))).Map(static brep => Seq(brep)).Bracket();

    private static IO<Seq<Brep>> Capped(Conditions conditions, Seq<Brep> open)
        => Products.Transfer(open.Map(brep => Products.Acquired(IO.pure(brep))
            .Bind(held => Products.Maybe(() => held.CapPlanarHoles(conditions.Tolerances.Absolute)))
            .Bind(static capped => IO.lift(capped.ToFin(Fault.Of(RhinoReason.Declined, nameof(Brep.CapPlanarHoles)))))
            .Bracket()));

    private static SweepRebuild Rebuilding(CurveRebuild fit)
        => fit switch {
            CurveRebuild.AsIs => SweepRebuild.None,
            CurveRebuild.Points => SweepRebuild.Rebuild,
            CurveRebuild.Refit => SweepRebuild.Refit,
        };

    public sealed record Straight(Vector3d Direction) : Sweep {
        public bool BothSides { get; init; }
        public bool Cap { get; init; }
        public Option<Taper> Taper { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
            => Taper.Match(
                Some: taper => BothSides
                    ? IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(BothSides), taper)))
                    : Profiled(profiles, profile => Products.Many(() => taper switch {
                        Surfaces.Taper.FromBase { Angle: var angle, Corners: var corners, Base: var origin } => Brep.CreateFromTaperedExtrude(
                            profile, Direction.Length, Direction, origin.IfNone(profile.PointAtStart), angle, corners, conditions.Tolerances.Absolute, conditions.Tolerances.Angle),
                        Surfaces.Taper.FromPlane { Angle: var angle, Reference: var reference } => Brep.CreateFromTaperedExtrudeWithRef(
                            profile, Direction, Direction.Length, angle, reference, conditions.Tolerances.Absolute),
                    })
                        .Bind(open => Cap ? Capped(conditions, open) : IO.pure(open))),
                None: () => Profiled(profiles, profile =>
                    (from start in Products.Retained(profile, BothSides ? EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(Transform.Translation(-Direction))]) : IO.pure(profile))
                     from faced in Faced(Products.Of<Surface>(() => Surface.CreateExtrusion(start, BothSides ? 2d * Direction : Direction)))
                     select faced).Bracket()
                    .Bind(open => Cap ? Capped(conditions, open) : IO.pure(open))));
    }

    public sealed record ToPoint(Point3d Apex) : Sweep {
        public bool Cap { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
            => Profiled(profiles, profile => Faced(Products.Of(() => Surface.CreateExtrusionToPoint(profile, Apex))).Bind(open => Cap ? Capped(conditions, open) : IO.pure(open)));
    }

    public sealed record AlongPath(Curve Path) : Sweep {
        public bool Cap { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
            => Profiled(profiles, profile => Faced(Products.Of<Surface>(() => SumSurface.Create(profile, Path))).Bind(open => Cap ? Capped(conditions, open) : IO.pure(open)));
    }

    public sealed record Revolved(Line Axis) : Sweep {
        public Interval Angles { get; init; } = new(0d, double.Tau);
        public bool Cap { get; init; }
        public Option<Curve> Rail { get; init; }
        public bool ScaleHeight { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
            => Rail.Match(
                Some: rail => Angles.Length switch {
                    < double.Tau => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(Rail), Angles))),
                    _ => Profiled(profiles, profile => Faced(Products.Of<Surface>(() => NurbsSurface.CreateRailRevolvedSurface(profile, rail, Axis, ScaleHeight)))
                        .Bind(open => Cap ? Capped(conditions, open) : IO.pure(open))),
                },
                None: () => Profiled(profiles, profile => Products.Acquired(Products.Of(() => RevSurface.Create(profile, Axis, Angles.T0, Angles.T1)))
                    .Bind(surface => Products.Of(() => Brep.CreateFromRevSurface(surface, Cap, Cap)))
                    .Map(static brep => Seq(brep))
                    .Bracket()));
    }

    public sealed record OnRail(Rail Rail) : Sweep {
        public ProfilePlacing Placing { get; init; } = new ProfilePlacing.AsDrawn();
        public SweepBlend Blend { get; init; } = SweepBlend.Local;
        public SweepMiter Miter { get; init; } = SweepMiter.None;
        public RailUse Use { get; init; } = RailUse.Refit;
        public SweepEnds Ends { get; init; } = new();

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
            => from frame in IO.lift(Framed(Rail))
               from swept in (Placing, Rail.Alignment) switch {
                   (ProfilePlacing.AsDrawn, Alignment.Freeform or Alignment.Roadlike or Alignment.Surface or Alignment.Frenet) => Drawn(conditions, profiles, frame),
                   (ProfilePlacing.At or ProfilePlacing.Driven or ProfilePlacing.OnBoth, Alignment.Freeform or Alignment.Roadlike or Alignment.Frenet) => Placed(conditions, profiles, frame),
                   (ProfilePlacing.At or ProfilePlacing.Driven or ProfilePlacing.OnBoth, Alignment.Surface) => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (Placing, Rail.Alignment))),
               }
               select new Shapes<Brep>(swept);

        private static Fin<(Curve Path, SweepFrame Frame, Vector3d Up)> Framed(Rail rail)
            => rail.Alignment switch {
                Alignment.Freeform => (rail.Path, SweepFrame.Freeform, Vector3d.Unset),
                Alignment.Roadlike { Up: var up } => (rail.Path, SweepFrame.Roadlike, up),
                Alignment.Surface { Trim: var trim } => (trim, SweepFrame.AlignWithSurface, Vector3d.Unset),
                Alignment.Frenet frenet => Fault.Of(RhinoReason.Unsupported, (frenet, nameof(Sweep))),
            };

        private IO<Seq<Brep>> Drawn(Conditions conditions, Seq<Curve> profiles, (Curve Path, SweepFrame Frame, Vector3d Up) frame)
            => Products.Many(() => Use.Map<Option<bool>>(refit: true, kept: false, segmented: None).Match(
                Some: refitRail => Brep.CreateFromSweep(
                    frame.Path, profiles, Conversions.Unset(Ends.Start), Conversions.Unset(Ends.End), frame.Frame, frame.Up, Ends.Closed, Blend, Miter,
                    conditions.Tolerances.Absolute, Rebuilding(Ends.Fit), Ends.Fit.Settings.Points, Ends.Fit.Settings.Accuracy, refitRail),
                None: () => Brep.CreateFromSweepSegmented(
                    frame.Path, profiles, Conversions.Unset(Ends.Start), Conversions.Unset(Ends.End), frame.Frame, frame.Up, Ends.Closed, Blend, Miter,
                    conditions.Tolerances.Absolute, Rebuilding(Ends.Fit), Ends.Fit.Settings.Points, Ends.Fit.Settings.Accuracy)));

        private IO<Seq<Brep>> Placed(Conditions conditions, Seq<Curve> profiles, (Curve Path, SweepFrame Frame, Vector3d Up) frame)
            => (from supported in IO.lift(Fault.Unless(
                    Ends is { Start.IsNone: true, End.IsNone: true } && Use.Map(refit: true, kept: false, segmented: false), RhinoReason.Unsupported, (Placing, Ends, Use)))
                from stations in Placing.Stations(conditions, Rail, profiles)
                let shapes = stations.Map(static row => row.Profile)
                let parameters = stations.Map(static row => row.At)
                from sweeper in IO.lift(() => new SweepOneRail {
                    SweepTolerance = conditions.Tolerances.Absolute,
                    AngleToleranceRadians = conditions.Tolerances.Angle,
                    ClosedSweep = Ends.Closed,
                    GlobalShapeBlending = Blend is SweepBlend.Global,
                    MiterType = (int)Miter,
                })
                from aligned in when(frame.Frame is SweepFrame.Roadlike, IO.lift(() => sweeper.SetRoadlikeUpDirection(frame.Up))).As()
                from swept in Products.Many(() => Ends.Fit switch {
                    CurveRebuild.AsIs => sweeper.PerformSweep(frame.Path, shapes, parameters),
                    CurveRebuild.Points { Count: var count } => sweeper.PerformSweepRebuild(frame.Path, shapes, parameters, count),
                    CurveRebuild.Refit { Accuracy: var accuracy } => sweeper.PerformSweepRefit(frame.Path, shapes, parameters, accuracy),
                })
                select swept).Bracket();
    }

    public sealed record OnRails(Curve First, Curve Second) : Sweep {
        public ProfilePlacing Placing { get; init; } = new ProfilePlacing.AsDrawn();
        public bool MaintainHeight { get; init; }
        public RailSolve Solve { get; init; } = new RailSolve.Adjusted();
        public SweepEnds Ends { get; init; } = new();

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
            => ((Placing, Solve) switch {
                (ProfilePlacing.AsDrawn, RailSolve.Adjusted { AutoAdjust: var adjust }) => Products.Many(() => Brep.CreateFromSweep(
                    First, Second, profiles, Conversions.Unset(Ends.Start), Conversions.Unset(Ends.End), Ends.Closed, conditions.Tolerances.Absolute,
                    Rebuilding(Ends.Fit), Ends.Fit.Settings.Points, Ends.Fit.Settings.Accuracy, MaintainHeight, adjust)),
                (ProfilePlacing.AsDrawn, RailSolve.Continuous continuous) => Products.Many(() => Brep.CreateFromSweep(
                    First, Second, profiles, continuous.Slashes, Conversions.Unset(Ends.Start), Conversions.Unset(Ends.End), Ends.Closed, conditions.Tolerances.Absolute,
                    Rebuilding(Ends.Fit), Ends.Fit.Settings.Points, Ends.Fit.Settings.Accuracy, MaintainHeight,
                    continuous.First, continuous.Second, continuous.PreserveFirstShape, continuous.PreserveLastShape)),
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.Adjusted { AutoAdjust: var adjust })
                    => from endless in IO.lift(Fault.Unless(Ends is { Start.IsNone: true, End.IsNone: true }, RhinoReason.Unsupported, (Placing, Ends)))
                       let firsts = pairs.Map(static pair => pair.First)
                       let seconds = pairs.Map(static pair => pair.Second)
                       from sweeper in IO.lift(() => new SweepTwoRail {
                           SweepTolerance = conditions.Tolerances.Absolute,
                           AngleToleranceRadians = conditions.Tolerances.Angle,
                           ClosedSweep = Ends.Closed,
                           MaintainHeight = MaintainHeight,
                           AutoAdjust = adjust,
                           UseLegacySweeper = true,
                       })
                       from swept in Products.Many(() => Ends.Fit switch {
                           CurveRebuild.AsIs => sweeper.PerformSweep(First, Second, profiles, firsts, seconds),
                           CurveRebuild.Points { Count: var count } => sweeper.PerformSweepRebuild(First, Second, profiles, firsts, seconds, count),
                           CurveRebuild.Refit { Accuracy: var accuracy } => sweeper.PerformSweepRefit(First, Second, profiles, firsts, seconds, accuracy),
                       })
                       select swept,
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.InParts)
                    => from plain in IO.lift(Fault.Unless(Ends is { Start.IsNone: true, End.IsNone: true, Fit: CurveRebuild.AsIs }, RhinoReason.Unsupported, (Placing, Ends)))
                       from swept in Products.Many(() => Brep.CreateFromSweepInParts(
                           First, Second, profiles, pairs.Map(static pair => new Point2d(pair.First, pair.Second)), Ends.Closed, conditions.Tolerances.Absolute))
                       select swept,
                (ProfilePlacing.AsDrawn, RailSolve.InParts)
                    or (ProfilePlacing.OnBoth, RailSolve.Continuous)
                    or (ProfilePlacing.At or ProfilePlacing.Driven, RailSolve.Adjusted or RailSolve.Continuous or RailSolve.InParts)
                    => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (Placing, Solve))),
            })
            .Map(static swept => new Shapes<Brep>(swept));
    }
}

public sealed record Pipe(Law Radius) : IOperation<Curve, Shapes<Brep>> {
    public Spacing Spacing { get; init; } = new Spacing.Count(2);
    public Option<Law> Inner { get; init; }
    public PipeCapMode Cap { get; init; } = PipeCapMode.Round;
    public bool LocalBlending { get; init; }
    public bool FitRail { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Curve rail)
        => from stations in IO.lift(() => new FrameArray.Along(new Rail(rail), Spacing).Stations(conditions.Tolerances))
           let parameters = stations.Map(station => rail.Domain.NormalizedParameterAt(station.Parameter))
           let outer = stations.Map(station => Radius.At(station.Normalized))
           from piped in Inner.Match(
               Some: inner => Products.Many(() => Brep.CreateThickPipe(
                   rail, parameters, stations.Map(station => inner.At(station.Normalized)), outer, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)),
               None: () => Products.Many(() => Brep.CreatePipe(rail, parameters, outer, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)))
           select new Shapes<Brep>(piped);
}
