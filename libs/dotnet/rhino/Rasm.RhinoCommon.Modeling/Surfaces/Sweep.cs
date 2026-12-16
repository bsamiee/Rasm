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
                => IO.lift(() => rail.Path.Domain).Bind(domain => IO.lift(Products.Each(parameters, (at, index) =>
                    Fault.Unless(domain.IncludesParameter(at), RhinoReason.OutOfRange, (domain, at), index).Map(_ => (Profile: given[index], At: at))))),
            (Driven { Basis: var basis, Spacing: var spacing, Placement: var placement }, [var profile])
                => from placed in IO.lift(() => new FrameArray.Along(rail, spacing).Placements(conditions.Tolerances, basis, placement))
                   from copies in Products.Acquired(Products.Transfer(placed.Map(row => EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(row.Xform)]))))
                   select copies.Zip(placed, static (copy, row) => (Profile: copy, At: row.Station.Parameter)),
            (At or Driven or AsDrawn or OnBoth, var given) => IO.fail<Seq<(Curve Profile, double At)>>(Fault.Of(RhinoReason.Mismatched, (Placing: this, Profiles: given.Count))),
        };
}

public closed record Sweep : IOperation<Seq<Curve>, Shapes<Brep>> {

    // --- [CASES]

    public closed record Profile : Sweep {
        public bool Cap { get; init; }

        internal IO<Seq<Brep>> Swept(Tolerances tolerances, Curve profile)
            => Cap && this is not Revolved { Rail.IsNone: true }
                ? Products.Acquired(Open(tolerances, profile)).Bind(pieces => Products.Transfer(pieces.Map(brep =>
                    Products.Maybe(() => brep.CapPlanarHoles(tolerances.Absolute))
                        .Bind(static capped => IO.lift(capped.ToFin(Fault.Of(RhinoReason.Declined, nameof(Brep.CapPlanarHoles)))))))).Bracket()
                : Open(tolerances, profile);

        private IO<Seq<Brep>> Open(Tolerances tolerances, Curve profile)
            => this switch {
                Straight { BothSides: true, Taper.IsSome: true } straight => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, straight)),
                Straight { Direction: var direction } when !direction.IsValid || direction.IsZero => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.OutOfRange, direction)),
                Straight { Direction: var direction, BothSides: true } =>
                    Products.Retained(profile, EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(Transform.Translation(-direction))]))
                        .Bind(start => Faced(() => Surface.CreateExtrusion(start, 2d * direction))).Bracket(),
                Straight { Direction: var direction, Taper: var taper } => taper.Match(
                    Some: held => Products.Many(() => {
                        double distance = direction.Length;
                        Vector3d axis = direction / distance;
                        return held switch {
                            Taper.FromBase draft => Brep.CreateFromTaperedExtrude(
                                profile, distance, axis, draft.Base.IfNone(() => profile.PointAtStart), draft.Angle, draft.Corners, tolerances.Absolute, tolerances.Angle),
                            Taper.FromPlane draft => Brep.CreateFromTaperedExtrudeWithRef(profile, axis, distance, draft.Angle, draft.Reference, tolerances.Absolute),
                        };
                    }),
                    None: () => Faced(() => Surface.CreateExtrusion(profile, direction))),
                ToPoint point => Faced(() => Surface.CreateExtrusionToPoint(profile, point.Apex)),
                AlongPath path => Faced(() => SumSurface.Create(profile, path.Path)),
                Revolved { Rail.IsSome: true, Angles.Length: < double.Tau } revolution => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, revolution.Angles)),
                Revolved revolution => revolution.Rail.Match(
                    Some: rail => Faced(() => NurbsSurface.CreateRailRevolvedSurface(profile, rail, revolution.Axis, revolution.ScaleHeight)),
                    None: () => Products.Acquired(Products.Of(() => RevSurface.Create(profile, revolution.Axis, revolution.Angles.T0, revolution.Angles.T1)))
                        .Bind(surface => Products.Of(() => Brep.CreateFromRevSurface(surface, Cap, Cap)))
                        .Map(static brep => Seq(brep)).Bracket()),
            };

        private static IO<Seq<Brep>> Faced(Func<Surface?> make)
            => Products.Acquired(Products.Of(make)).Bind(static surface => Products.Of(() => Brep.CreateFromSurface(surface))).Map(static brep => Seq(brep)).Bracket();
    }

    public sealed record Straight(Vector3d Direction) : Profile {
        public bool BothSides { get; init; }
        public Option<Taper> Taper { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : Profile;

    public sealed record AlongPath(Curve Path) : Profile;

    public sealed record Revolved(Line Axis) : Profile {
        public Interval Angles { get; init; } = new(0d, double.Tau);
        public Option<Curve> Rail { get; init; }
        public bool ScaleHeight { get; init; }
    }

    public closed record Guided : Sweep {
        public ProfilePlacing Placing { get; init; } = new ProfilePlacing.AsDrawn();
        public bool Closed { get; init; }
        public Option<Point3d> Start { get; init; }
        public Option<Point3d> End { get; init; }
        public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();

        internal IO<Seq<Brep>> Perform(Func<Brep[]> sweep, Func<int, Brep[]> rebuild, Func<double, Brep[]> refit)
            => Products.Many(() => Fit switch {
                CurveRebuild.AsIs => sweep(),
                CurveRebuild.Points points => rebuild(points.Count),
                CurveRebuild.Refit held => refit(held.Accuracy),
            });

        internal IO<Seq<Brep>> Drawn(Tolerances tolerances, Seq<Curve> profiles) {
            Point3d start = Conversions.Unset(Start);
            Point3d end = Conversions.Unset(End);
            (int count, double accuracy) = Fit.Settings;
            SweepRebuild rebuild = Fit switch {
                CurveRebuild.AsIs => SweepRebuild.None,
                CurveRebuild.Points => SweepRebuild.Rebuild,
                CurveRebuild.Refit => SweepRebuild.Refit,
            };
            return this switch {
                OnRail one => IO.lift(() => Framed(one.Rail)).Bind(rail => Products.Many(() => one.Use == RailUse.Segmented
                    ? Brep.CreateFromSweepSegmented(rail.Path, profiles, start, end, rail.Frame, rail.Up, Closed, one.Blend, one.Miter, tolerances.Absolute, rebuild, count, accuracy)
                    : Brep.CreateFromSweep(rail.Path, profiles, start, end, rail.Frame, rail.Up, Closed, one.Blend, one.Miter, tolerances.Absolute, rebuild, count, accuracy, one.Use == RailUse.Refit))),
                OnRails { Solve: RailSolve.Adjusted solve } two => Products.Many(() => Brep.CreateFromSweep(
                    two.First, two.Second, profiles, start, end, Closed, tolerances.Absolute, rebuild, count, accuracy, two.MaintainHeight, solve.AutoAdjust)),
                OnRails { Solve: RailSolve.Continuous solve } two =>
                    from supported in IO.lift(Products.Each(Seq((two.First, solve.First), (two.Second, solve.Second)), static (pair, index) =>
                        pair.Item2 switch {
                            BlendContinuity.Position => Fin.Succ(unit),
                            BlendContinuity.Tangency or BlendContinuity.Curvature => Fault.Unless(pair.Item1 is BrepEdge or BrepTrim { Edge: not null }, RhinoReason.Mismatched, pair, index),
                            _ => Fault.Of(RhinoReason.Unsupported, pair.Item2, index),
                        }))
                    from placed in IO.lift(Products.Each(solve.Slashes, static (slash, index) =>
                        Fault.Unless(slash is { X: >= 0d and <= 1d, Y: >= 0d and <= 1d }, RhinoReason.OutOfRange, slash, index)))
                    from made in Products.Many(() => Brep.CreateFromSweep(
                        two.First, two.Second, profiles, solve.Slashes, start, end, Closed, tolerances.Absolute, rebuild, count, accuracy, two.MaintainHeight,
                        solve.First, solve.Second, solve.PreserveFirstShape, solve.PreserveLastShape))
                    select made,
                OnRails { Solve: RailSolve.InParts parts } => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (Placing, parts))),
            };
        }
    }

    public sealed record OnRail(Rail Rail) : Guided {
        public SweepBlend Blend { get; init; } = SweepBlend.Local;
        public SweepMiter Miter { get; init; } = SweepMiter.None;
        public RailUse Use { get; init; } = RailUse.Refit;
    }

    public sealed record OnRails(Curve First, Curve Second) : Guided {
        public bool MaintainHeight { get; init; }
        public RailSolve Solve { get; init; } = new RailSolve.Adjusted();
    }

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
        => Products.OnGeometry(this switch {
            Straight or ToPoint => [.. profiles],
            AlongPath path => [path.Path, .. profiles],
            Revolved revolution => [.. profiles, .. revolution.Rail.ToSeq()],
            OnRail { Rail.Alignment: Alignment.Surface surface } => [surface.Trim.Brep, .. profiles],
            OnRail one => [one.Rail.Path, .. profiles],
            OnRails two => [two.First, two.Second, .. profiles],
        }, this switch {
            Profile operation => Products.Transfer(profiles.Map(profile => operation.Swept(conditions.Tolerances, profile)))
                .Map(static pieces => Shapes<Brep>.Sourced(pieces, static made => new Shapes<Brep>(made))),
            Guided sweep when profiles.IsEmpty => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (sweep.Placing, profiles.Count))),
            Guided sweep when sweep.Placing is not ProfilePlacing.AsDrawn && (sweep.Start.IsSome || sweep.End.IsSome)
                => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (sweep.Placing, sweep.Start, sweep.End))),
            OnRail { Placing: ProfilePlacing.AsDrawn } one => one.Drawn(conditions.Tolerances, profiles).Map(static made => new Shapes<Brep>(made)),
            OnRail { Placing: ProfilePlacing.OnBoth } one => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (one.Placing, profiles.Count))),
            OnRail one =>
                (from frame in IO.lift(() => Framed(one.Rail))
                 from supported in IO.lift(Fault.Unless(one.Use == RailUse.Refit && frame.Frame is not SweepFrame.AlignWithSurface,
                     RhinoReason.Unsupported, (one.Placing, one.Use, one.Rail.Alignment)))
                 from stations in one.Placing.Stations(conditions, one.Rail, profiles)
                 let shapes = stations.Map(static row => row.Profile)
                 let parameters = stations.Map(static row => row.At)
                 let sweeper = new SweepOneRail {
                     SweepTolerance = conditions.Tolerances.Absolute,
                     AngleToleranceRadians = conditions.Tolerances.Angle,
                     ClosedSweep = one.Closed,
                     GlobalShapeBlending = one.Blend is SweepBlend.Global,
                     MiterType = (int)one.Miter,
                 }
                 from aligned in when(frame.Frame is SweepFrame.Roadlike, IO.lift(() => sweeper.SetRoadlikeUpDirection(frame.Up))).As()
                 from made in one.Perform(
                     () => sweeper.PerformSweep(frame.Path, shapes, parameters),
                     count => sweeper.PerformSweepRebuild(frame.Path, shapes, parameters, count),
                     accuracy => sweeper.PerformSweepRefit(frame.Path, shapes, parameters, accuracy))
                 select new Shapes<Brep>(made)).Bracket(),
            OnRails two => ((two.Placing, two.Solve) switch {
                (ProfilePlacing.AsDrawn, RailSolve.Adjusted or RailSolve.Continuous or RailSolve.InParts) => two.Drawn(conditions.Tolerances, profiles),
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.Adjusted or RailSolve.InParts) when profiles.Count != pairs.Count =>
                    IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Mismatched, (profiles.Count, Stations: pairs.Count))),
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.Adjusted adjusted) =>
                    from sweeper in IO.lift(() => new SweepTwoRail {
                        SweepTolerance = conditions.Tolerances.Absolute,
                        AngleToleranceRadians = conditions.Tolerances.Angle,
                        ClosedSweep = two.Closed,
                        MaintainHeight = two.MaintainHeight,
                        AutoAdjust = adjusted.AutoAdjust,
                        UseLegacySweeper = true,
                    })
                    let firsts = pairs.Map(static pair => pair.First)
                    let seconds = pairs.Map(static pair => pair.Second)
                    from made in two.Perform(
                        () => sweeper.PerformSweep(two.First, two.Second, profiles, firsts, seconds),
                        count => sweeper.PerformSweepRebuild(two.First, two.Second, profiles, firsts, seconds, count),
                        accuracy => sweeper.PerformSweepRefit(two.First, two.Second, profiles, firsts, seconds, accuracy))
                    select made,
                (ProfilePlacing.OnBoth { Parameters: var pairs }, RailSolve.InParts) when two.Fit is CurveRebuild.AsIs && !two.MaintainHeight =>
                    Products.Many(() => Brep.CreateFromSweepInParts(
                        two.First, two.Second, profiles, pairs.Map(static pair => new Point2d(pair.First, pair.Second)), two.Closed, conditions.Tolerances.Absolute)),
                (ProfilePlacing.OnBoth, RailSolve.InParts or RailSolve.Continuous)
                    or (ProfilePlacing.At or ProfilePlacing.Driven, RailSolve.Adjusted or RailSolve.Continuous or RailSolve.InParts)
                    => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (two.Placing, two.Solve, two.Fit, two.MaintainHeight))),
            }).Map(static made => new Shapes<Brep>(made)),
        });

    private static Fin<(Curve Path, SweepFrame Frame, Vector3d Up)> Framed(Rail rail)
        => rail.Alignment switch {
            Alignment.Freeform => (rail.Path, SweepFrame.Freeform, Vector3d.Unset),
            Alignment.Roadlike { Up: var up } => (rail.Path, SweepFrame.Roadlike, up),
            Alignment.Surface { Trim.Edge: null } surface => Fault.Of(RhinoReason.Mismatched, surface.Trim.TrimIndex),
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
        => Products.OnGeometry([rail],
            from stations in IO.lift(() => Spacing.Normalized(conditions.Tolerances, rail))
            let domain = rail.Domain
            from samples in IO.lift(Products.Each(stations, (station, index) => {
                double outer = Radius.At(station.Normalized);
                Option<double> inner = Inner.Map(law => law.At(station.Normalized));
                return Fault.Unless(outer is > 0d and < double.PositiveInfinity && inner.ForAll(radius => radius > 0d && radius < outer),
                        RhinoReason.OutOfRange, (station.Parameter, outer, inner), index)
                    .Map(_ => (Parameter: domain.NormalizedParameterAt(station.Parameter), Outer: outer, Inner: inner));
            }))
            let parameters = samples.Map(static row => row.Parameter)
            let radii = samples.Map(static row => row.Outer)
            from piped in Products.Many(() => Inner.IsSome
                ? Brep.CreateThickPipe(rail, parameters, samples.Choose(static row => row.Inner), radii, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle)
                : Brep.CreatePipe(rail, parameters, radii, LocalBlending, Cap, FitRail, conditions.Tolerances.Absolute, conditions.Tolerances.Angle))
            select new Shapes<Brep>(piped));
}
