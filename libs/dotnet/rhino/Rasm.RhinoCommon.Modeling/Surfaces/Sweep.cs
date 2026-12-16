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
    public static readonly RailUse Refit = new();
    public static readonly RailUse Kept = new();
    public static readonly RailUse Segmented = new();
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Taper {
    public sealed record FromBase(double Angle) : Taper {
        public ExtrudeCornerType Corners { get; init; } = ExtrudeCornerType.Sharp;
        public Option<Point3d> Base { get; init; }
    }

    public sealed record FromPlane(double Angle, Plane Reference) : Taper;
}

[TypeShape(InferClosedTypePolymorphism = true)]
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

    internal bool Open => Start.IsNone && End.IsNone;

    internal SweepRebuild Rebuild
        => Fit switch {
            CurveRebuild.AsIs => SweepRebuild.None,
            CurveRebuild.Points => SweepRebuild.Rebuild,
            CurveRebuild.Refit => SweepRebuild.Refit,
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ProfilePlacing {

    // --- [CASES]

    public sealed record AsDrawn : ProfilePlacing;

    public sealed record At(Seq<double> Parameters) : ProfilePlacing;

    public sealed record OnBoth(Seq<(double First, double Second)> Parameters) : ProfilePlacing;

    public sealed record Driven(Plane Basis, Spacing Spacing) : ProfilePlacing {
        public LawPlacement Placement { get; init; } = new();
    }

    // --- [STATIONS]

    public IO<Seq<(Curve Profile, double At)>> Stations(Conditions conditions, Rail rail, Seq<Curve> profiles)
        => (this, profiles) switch {
            (At { Parameters: var parameters }, var given) when given.Count == parameters.Count
                => IO.pure(given.Zip(parameters, static (profile, at) => (Profile: profile, At: at))),
            (Driven { Basis: var basis, Spacing: var spacing, Placement: var placement }, [var profile])
                => from placed in IO.lift(() => new FrameArray.Along(rail, spacing).Placements(conditions.Tolerances, basis, placement))
                   from copies in Products.Acquired(Products.Transfer(placed.Map(row => EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(row.Xform)]))))
                   select copies.Zip(placed, static (copy, row) => (Profile: copy, At: row.Station.Parameter)),
            (At or Driven or AsDrawn or OnBoth, var given) => IO.fail<Seq<(Curve Profile, double At)>>(Fault.Of(RhinoReason.Mismatched, (Placing: this, Profiles: given.Count))),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Sweep : IOperation<Seq<Curve>, Shapes<Brep>> {

    // --- [CASES]

    public sealed record Straight(Vector3d Direction) : Sweep {
        public bool BothSides { get; init; }
        public bool Cap { get; init; }
        public Option<Taper> Taper { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : Sweep {
        public bool Cap { get; init; }
    }

    public sealed record AlongPath(Curve Path) : Sweep {
        public bool Cap { get; init; }
    }

    public sealed record Revolved(Line Axis) : Sweep {
        public Interval Angles { get; init; } = new(0d, double.Tau);
        public bool Cap { get; init; }
        public Option<Curve> Rail { get; init; }
        public bool ScaleHeight { get; init; }
    }

    public sealed record OnRail(Rail Rail) : Sweep {
        public ProfilePlacing Placing { get; init; } = new ProfilePlacing.AsDrawn();
        public SweepBlend Blend { get; init; } = SweepBlend.Local;
        public SweepMiter Miter { get; init; } = SweepMiter.None;
        public RailUse Use { get; init; } = RailUse.Refit;
        public SweepEnds Ends { get; init; } = new();
    }

    public sealed record OnRails(Curve First, Curve Second) : Sweep {
        public ProfilePlacing Placing { get; init; } = new ProfilePlacing.AsDrawn();
        public bool MaintainHeight { get; init; }
        public RailSolve Solve { get; init; } = new RailSolve.Adjusted();
        public SweepEnds Ends { get; init; } = new();
    }

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
        => this switch {
            Straight { BothSides: true, Taper: { IsSome: true } taper } => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(Straight.BothSides), taper))),
            Straight { Direction: var direction, BothSides: true, Cap: var cap } => Profiled(conditions, profiles, cap, profile =>
                Products.Retained(profile, EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(Transform.Translation(-direction))]))
                    .Bind(start => Faced(Products.Of(() => Surface.CreateExtrusion(start, 2d * direction))))
                    .Bracket()),
            Straight { Direction: var direction, Cap: var cap, Taper: var taper } => Profiled(conditions, profiles, cap, profile => taper.Match(
                Some: held => Products.Many(() => held switch {
                    Taper.FromBase { Angle: var angle, Corners: var corners, Base: var origin } => Brep.CreateFromTaperedExtrude(
                        profile, direction.Length, direction / direction.Length, origin.IfNone(profile.PointAtStart), angle, corners, conditions.Tolerances.Absolute, conditions.Tolerances.Angle),
                    Taper.FromPlane { Angle: var angle, Reference: var reference } => Brep.CreateFromTaperedExtrudeWithRef(
                        profile, direction / direction.Length, direction.Length, angle, reference, conditions.Tolerances.Absolute),
                }),
                None: () => Faced(Products.Of(() => Surface.CreateExtrusion(profile, direction))))),
            ToPoint { Apex: var apex, Cap: var cap } => Profiled(conditions, profiles, cap, profile => Faced(Products.Of(() => Surface.CreateExtrusionToPoint(profile, apex)))),
            AlongPath { Path: var path, Cap: var cap } => Profiled(conditions, profiles, cap, profile => Faced(Products.Of<Surface>(() => SumSurface.Create(profile, path)))),
            Revolved { Rail.IsSome: true, Angles.Length: < double.Tau } revolved => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(Revolved.Rail), revolved.Angles))),
            Revolved { Axis: var axis, Angles: var angles, Cap: var cap, Rail: var rail, ScaleHeight: var scale } => rail.Match(
                Some: path => Profiled(conditions, profiles, cap, profile => Faced(Products.Of<Surface>(() => NurbsSurface.CreateRailRevolvedSurface(profile, path, axis, scale)))),
                None: () => Profiled(conditions, profiles, cap: false, profile => Products.Acquired(Products.Of(() => RevSurface.Create(profile, axis, angles.T0, angles.T1)))
                    .Bind(surface => Products.Of(() => Brep.CreateFromRevSurface(surface, cap, cap)))
                    .Map(static brep => Seq(brep))
                    .Bracket())),
            OnRail { Rail: var rail, Placing: var placing, Blend: var blend, Miter: var miter, Use: var use, Ends: var ends } =>
                from frame in IO.lift(Framed(rail))
                from swept in placing switch {
                    ProfilePlacing.AsDrawn => Products.Many(() => use.Map(refit: Some(value: true), kept: Some(value: false), segmented: Option<bool>.None).Match(
                        Some: refitRail => Brep.CreateFromSweep(
                            frame.Path, profiles, Conversions.Unset(ends.Start), Conversions.Unset(ends.End), frame.Frame, frame.Up, ends.Closed, blend, miter,
                            conditions.Tolerances.Absolute, ends.Rebuild, ends.Fit.Settings.Points, ends.Fit.Settings.Accuracy, refitRail),
                        None: () => Brep.CreateFromSweepSegmented(
                            frame.Path, profiles, Conversions.Unset(ends.Start), Conversions.Unset(ends.End), frame.Frame, frame.Up, ends.Closed, blend, miter,
                            conditions.Tolerances.Absolute, ends.Rebuild, ends.Fit.Settings.Points, ends.Fit.Settings.Accuracy))),
                    ProfilePlacing.At or ProfilePlacing.Driven or ProfilePlacing.OnBoth =>
                        (from supported in IO.lift(Fault.Unless(
                             ends.Open && use.Map(refit: true, kept: false, segmented: false) && frame.Frame is not SweepFrame.AlignWithSurface,
                             RhinoReason.Unsupported, (placing, ends, use, rail.Alignment)))
                         from stations in placing.Stations(conditions, rail, profiles)
                         let shapes = stations.Map(static row => row.Profile)
                         let parameters = stations.Map(static row => row.At)
                         from sweeper in IO.lift(() => new SweepOneRail {
                             SweepTolerance = conditions.Tolerances.Absolute,
                             AngleToleranceRadians = conditions.Tolerances.Angle,
                             ClosedSweep = ends.Closed,
                             GlobalShapeBlending = blend is SweepBlend.Global,
                             MiterType = (int)miter,
                         })
                         from aligned in when(frame.Frame is SweepFrame.Roadlike, IO.lift(() => sweeper.SetRoadlikeUpDirection(frame.Up))).As()
                         from made in ends.Fit switch {
                             CurveRebuild.AsIs => Products.Many(() => sweeper.PerformSweep(frame.Path, shapes, parameters)),
                             CurveRebuild.Points { Count: var count } => Products.Many(() => sweeper.PerformSweepRebuild(frame.Path, shapes, parameters, count)),
                             CurveRebuild.Refit { Accuracy: var accuracy } => Products.Many(() => sweeper.PerformSweepRefit(frame.Path, shapes, parameters, accuracy)),
                         }
                         select made).Bracket(),
                }
                select new Shapes<Brep>(swept),
            OnRails { First: var first, Second: var second, Placing: var placing, MaintainHeight: var height, Solve: var solve, Ends: var ends } => ((placing, solve) switch {
                (ProfilePlacing.AsDrawn, RailSolve.Adjusted { AutoAdjust: var adjust }) => Products.Many(() => Brep.CreateFromSweep(
                    first, second, profiles, Conversions.Unset(ends.Start), Conversions.Unset(ends.End), ends.Closed, conditions.Tolerances.Absolute,
                    ends.Rebuild, ends.Fit.Settings.Points, ends.Fit.Settings.Accuracy, height, adjust)),
                (ProfilePlacing.AsDrawn, RailSolve.Continuous continuous) => Products.Many(() => Brep.CreateFromSweep(
                    first, second, profiles, continuous.Slashes, Conversions.Unset(ends.Start), Conversions.Unset(ends.End), ends.Closed, conditions.Tolerances.Absolute,
                    ends.Rebuild, ends.Fit.Settings.Points, ends.Fit.Settings.Accuracy, height, continuous.First, continuous.Second, continuous.PreserveFirstShape, continuous.PreserveLastShape)),
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.Adjusted { AutoAdjust: var adjust })
                    => from open in IO.lift(Fault.Unless(ends.Open, RhinoReason.Unsupported, (placing, ends)))
                       let firsts = pairs.Map(static pair => pair.First)
                       let seconds = pairs.Map(static pair => pair.Second)
                       from sweeper in IO.lift(() => new SweepTwoRail {
                           SweepTolerance = conditions.Tolerances.Absolute,
                           AngleToleranceRadians = conditions.Tolerances.Angle,
                           ClosedSweep = ends.Closed,
                           MaintainHeight = height,
                           AutoAdjust = adjust,
                           UseLegacySweeper = true,
                       })
                       from made in ends.Fit switch {
                           CurveRebuild.AsIs => Products.Many(() => sweeper.PerformSweep(first, second, profiles, firsts, seconds)),
                           CurveRebuild.Points { Count: var count } => Products.Many(() => sweeper.PerformSweepRebuild(first, second, profiles, firsts, seconds, count)),
                           CurveRebuild.Refit { Accuracy: var accuracy } => Products.Many(() => sweeper.PerformSweepRefit(first, second, profiles, firsts, seconds, accuracy)),
                       }
                       select made,
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.InParts)
                    => IO.lift(Fault.Unless(ends is { Open: true, Fit: CurveRebuild.AsIs }, RhinoReason.Unsupported, (placing, ends)))
                        .Bind(_ => Products.Many(() => Brep.CreateFromSweepInParts(
                            first, second, profiles, pairs.Map(static pair => new Point2d(pair.First, pair.Second)), ends.Closed, conditions.Tolerances.Absolute))),
                (ProfilePlacing.AsDrawn, RailSolve.InParts)
                    or (ProfilePlacing.OnBoth, RailSolve.Continuous)
                    or (ProfilePlacing.At or ProfilePlacing.Driven, RailSolve.Adjusted or RailSolve.Continuous or RailSolve.InParts)
                    => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (placing, solve))),
            }).Map(static made => new Shapes<Brep>(made)),
        };

    // --- [PIECES]

    private static IO<Shapes<Brep>> Profiled(Conditions conditions, Seq<Curve> profiles, bool cap, Func<Curve, IO<Seq<Brep>>> swept)
        => Products.Transfer(profiles.Map(profile => swept(profile).Bind(open => cap ? Capped(conditions, open) : IO.pure(open))))
            .Map(static pieces => Shapes<Brep>.Sourced(pieces, static made => new Shapes<Brep>(made)));

    private static IO<Seq<Brep>> Faced(IO<Surface> made)
        => Products.Acquired(made).Bind(static surface => Products.Of(() => Brep.CreateFromSurface(surface))).Map(static brep => Seq(brep)).Bracket();

    private static IO<Seq<Brep>> Capped(Conditions conditions, Seq<Brep> open)
        => Products.Transfer(open.Map(brep => Products.Acquired(IO.pure(brep))
            .Bind(held => Products.Maybe(() => held.CapPlanarHoles(conditions.Tolerances.Absolute)))
            .Bind(static capped => IO.lift(capped.ToFin(Fault.Of(RhinoReason.Declined, nameof(Brep.CapPlanarHoles)))))
            .Bracket()));

    // --- [RAILS]

    private static Fin<(Curve Path, SweepFrame Frame, Vector3d Up)> Framed(Rail rail)
        => rail.Alignment switch {
            Alignment.Freeform => (rail.Path, SweepFrame.Freeform, Vector3d.Unset),
            Alignment.Roadlike { Up: var up } => (rail.Path, SweepFrame.Roadlike, up),
            Alignment.Surface { Trim: var trim } => (trim, SweepFrame.AlignWithSurface, Vector3d.Unset),
            Alignment.Frenet frenet => Fault.Of(RhinoReason.Unsupported, (frenet, nameof(Sweep))),
        };
}

public sealed record Pipe(Law Radius) : IOperation<Curve, Shapes<Brep>> {
    public Spacing Spacing { get; init; } = new Spacing.Count(2);
    public Option<Law> Inner { get; init; }
    public PipeCapMode Cap { get; init; } = PipeCapMode.Round;
    public bool LocalBlending { get; init; }
    public bool FitRail { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, Curve rail)
        => from stations in IO.lift(() => Spacing.Normalized(conditions.Tolerances, rail))
           let parameters = stations.Map(station => rail.Domain.NormalizedParameterAt(station.Parameter))
           let outer = stations.Map(station => Radius.At(station.Normalized))
           from piped in Products.Many(() => Inner.Match(
               Some: inner => Brep.CreateThickPipe(
                   rail, parameters, stations.Map(station => inner.At(station.Normalized)), outer, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle),
               None: () => Brep.CreatePipe(rail, parameters, outer, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)))
           select new Shapes<Brep>(piped);
}
