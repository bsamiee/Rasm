using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Taper(double Angle) {
    public sealed record FromBase(double Angle) : Taper(Angle) {
        public ExtrudeCornerType Corners { get; init; } = ExtrudeCornerType.Sharp;
        public Option<Point3d> Base { get; init; }
    }

    public sealed record FromPlane(double Angle, Plane Reference) : Taper(Angle);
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
            (At { Parameters: var parameters }, var given) when !given.IsEmpty && given.Count == parameters.Count => IO.lift(() => {
                Interval domain = rail.Path.Domain;
                return Calls.Each(parameters, (at, index) =>
                    Fault.Unless(domain.IncludesParameter(at), RhinoReason.OutOfRange, (domain, at), index).Map(_ => (Profile: given[index], At: at)));
            }),
            (Driven { Basis: var basis, Spacing: var spacing, Placement: var placement }, [var profile])
                => from placed in IO.lift(() => new FrameArray.Along(rail, spacing).Placements(conditions.Tolerances, basis, placement))
                   from present in IO.lift(Fault.Unless(!placed.IsEmpty, RhinoReason.Missing, spacing))
                   from copies in Scopes.Acquired(Scopes.Transfer(placed.Map(row => EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(row.Xform)]))))
                   select copies.Zip(placed, static (copy, row) => (Profile: copy, At: row.Station.Parameter)),
            (At or Driven or AsDrawn or OnBoth, var given) => IO.fail<Seq<(Curve Profile, double At)>>(Fault.Of(RhinoReason.Mismatched, (Placing: this, Profiles: given.Count))),
        };
}

public closed record Sweep : IOperation<Seq<Curve>, Shapes<Brep>> {

    // --- [CASES]

    public closed record Profile : Sweep {
        public bool Cap { get; init; }

        internal IO<Seq<Brep>> Swept(Tolerances tolerances, Curve profile)
            => Scopes.Acquired(Cap && this is not Revolved { Rail.IsNone: true }
                ? Scopes.Acquired(Open(tolerances, profile)).Bind(pieces => Scopes.Transfer(pieces.Map(brep =>
                    Calls.Maybe(() => brep.CapPlanarHoles(tolerances.Absolute))
                        .Bind(static capped => IO.lift(capped.ToFin(Fault.Of(RhinoReason.Declined, nameof(Brep.CapPlanarHoles)))))))).Bracket()
                : Open(tolerances, profile)).Bind(static made => made.MapM(BrepEdit.Outward)).BracketFail();

        private IO<Seq<Brep>> Open(Tolerances tolerances, Curve profile)
            => this switch {
                Straight { BothSides: true, Taper.IsSome: true } straight => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, straight)),
                Straight { Direction: var direction } when !direction.IsValid || direction.IsZero => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.OutOfRange, direction)),
                Straight { Direction: var direction, BothSides: true } =>
                    Scopes.Retained(profile, EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(Transform.Translation(-direction))]))
                        .Bind(start => Faced(() => Surface.CreateExtrusion(start, 2d * direction))).Bracket(),
                Straight { Direction: var direction, Taper: var taper } => taper.Match(
                    Some: held => Calls.Many(() => {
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
                Revolved { Rail.IsSome: true } revolution when revolution.Angles != new Interval(0d, double.Tau)
                    => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, revolution.Angles)),
                Revolved { Rail.IsNone: true, ScaleHeight: true } revolution => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, revolution)),
                Revolved revolution => revolution.Rail.Match(
                    Some: rail => Faced(() => NurbsSurface.CreateRailRevolvedSurface(profile, rail, revolution.Axis, revolution.ScaleHeight)),
                    None: () => Scopes.Acquired(Calls.Of(() => RevSurface.Create(profile, revolution.Axis, revolution.Angles.T0, revolution.Angles.T1)))
                        .Bind(surface => Calls.Of(() => Brep.CreateFromRevSurface(surface, Cap, Cap)))
                        .Map(static brep => Seq(brep)).Bracket()),
            };

        private static IO<Seq<Brep>> Faced(Func<Surface?> make)
            => Scopes.Acquired(Calls.Of(make)).Bind(static surface => Calls.Of(() => Brep.CreateFromSurface(surface))).Map(static brep => Seq(brep)).Bracket();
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
            => Calls.Many(() => Fit switch {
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
                OnRail one => IO.lift(() => Framed(one.Rail)).Bind(rail => Calls.Many(() => Brep.CreateFromSweep(
                    rail.Path, profiles, start, end, rail.Frame, rail.Up, Closed, one.Blend, one.Miter, tolerances.Absolute, rebuild, count, accuracy, one.RefitRail))),
                OnRails { InParts: true } two when Fit is CurveRebuild.AsIs && !two.MaintainHeight && two.AutoAdjust && Start.IsNone && End.IsNone && !two.Constrained =>
                    Calls.Many(() => Brep.CreateFromSweepInParts(two.First, two.Second, profiles, [], Closed, tolerances.Absolute)),
                OnRails { InParts: true } two => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, two)),
                OnRails two when !two.Constrained => Calls.Many(() => Brep.CreateFromSweep(
                    two.First, two.Second, profiles, start, end, Closed, tolerances.Absolute, rebuild, count, accuracy, two.MaintainHeight, two.AutoAdjust)),
                OnRails { AutoAdjust: false } two => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, two)),
                OnRails two =>
                    from supported in IO.lift(Calls.Each(Seq((Rail: two.First, Continuity: two.FirstContinuity), (Rail: two.Second, Continuity: two.SecondContinuity)),
                        static (pair, index) => pair.Continuity switch {
                            BlendContinuity.Position => unit,
                            BlendContinuity.Tangency or BlendContinuity.Curvature => Fault.Unless(
                                pair.Rail is BrepTrim { Brep: not null, Edge: not null }
                                    || (pair.Rail is BrepEdge { Brep: not null } edge && edge.TrimIndices() is { Length: > 0 }),
                                RhinoReason.Mismatched, pair, index),
                            _ => Fault.Of(RhinoReason.Unsupported, pair.Continuity, index),
                        }))
                    from placed in IO.lift(Calls.Each(two.Slashes, static (slash, index) =>
                        Fault.Unless(slash is { X: >= 0d and <= 1d, Y: >= 0d and <= 1d }, RhinoReason.OutOfRange, slash, index)))
                    from made in Calls.Many(() => Brep.CreateFromSweep(
                        two.First, two.Second, profiles, two.Slashes, start, end, Closed, tolerances.Absolute, rebuild, count, accuracy, two.MaintainHeight,
                        two.FirstContinuity, two.SecondContinuity, two.PreserveFirstShape, two.PreserveLastShape))
                    select made,
            };
        }
    }

    public sealed record OnRail(Rail Rail) : Guided {
        public SweepBlend Blend { get; init; } = SweepBlend.Local;
        public SweepMiter Miter { get; init; } = SweepMiter.None;
        public bool RefitRail { get; init; } = true;
    }

    public sealed record OnRails(Curve First, Curve Second) : Guided {
        public bool MaintainHeight { get; init; }
        public bool AutoAdjust { get; init; } = true;
        public bool InParts { get; init; }
        public BlendContinuity FirstContinuity { get; init; } = BlendContinuity.Position;
        public BlendContinuity SecondContinuity { get; init; } = BlendContinuity.Position;
        public Seq<Point2d> Slashes { get; init; }
        public bool PreserveFirstShape { get; init; }
        public bool PreserveLastShape { get; init; }

        internal bool Constrained
            => FirstContinuity is not BlendContinuity.Position || SecondContinuity is not BlendContinuity.Position
            || !Slashes.IsEmpty || PreserveFirstShape || PreserveLastShape;
    }

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> profiles)
        => Calls.OnGeometry(this switch {
            Straight or ToPoint => [.. profiles],
            AlongPath path => [path.Path, .. profiles],
            Revolved revolution => [.. profiles, .. revolution.Rail.ToSeq()],
            OnRail one => [.. one.Rail.Guides, .. profiles],
            OnRails two => [two.First, two.Second, .. profiles],
        }, this switch {
            Profile operation => Scopes.Transfer(profiles.Map(profile => operation.Swept(conditions.Tolerances, profile)))
                .Map(static pieces => Shapes<Brep>.Sourced(pieces, static made => new Shapes<Brep>(made))),
            Guided sweep when profiles.IsEmpty => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (sweep.Placing, profiles.Count))),
            Guided sweep when sweep.Placing is not ProfilePlacing.AsDrawn && (sweep.Start.IsSome || sweep.End.IsSome)
                => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (sweep.Placing, sweep.Start, sweep.End))),
            OnRail { Placing: ProfilePlacing.AsDrawn } one => one.Drawn(conditions.Tolerances, profiles).Map(static made => new Shapes<Brep>(made)),
            OnRail { Placing: ProfilePlacing.OnBoth } one => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (one.Placing, profiles.Count))),
            OnRail one =>
                (from frame in IO.lift(() => Framed(one.Rail))
                 from supported in IO.lift(Fault.Unless(one.RefitRail && frame.Frame is not SweepFrame.AlignWithSurface,
                     RhinoReason.Unsupported, (one.Placing, one.RefitRail, one.Rail.Alignment)))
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
            OnRails { Placing: ProfilePlacing.AsDrawn } two => two.Drawn(conditions.Tolerances, profiles).Map(static made => new Shapes<Brep>(made)),
            OnRails { Placing: ProfilePlacing.OnBoth { Parameters: var pairs }, InParts: false } two when !two.Constrained && profiles.Count != pairs.Count =>
                IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (profiles.Count, Stations: pairs.Count))),
            OnRails { Placing: ProfilePlacing.OnBoth { Parameters: var pairs }, InParts: false } two when !two.Constrained =>
                from stations in IO.lift(() => {
                    Interval first = two.First.Domain;
                    Interval second = two.Second.Domain;
                    return Calls.Each(pairs, (pair, index) => Fault.Unless(
                        first.IncludesParameter(pair.First) && second.IncludesParameter(pair.Second),
                        RhinoReason.OutOfRange, (First: first, Second: second, Pair: pair), index).Map(_ => pair));
                })
                let sweeper = new SweepTwoRail {
                    SweepTolerance = conditions.Tolerances.Absolute,
                    AngleToleranceRadians = conditions.Tolerances.Angle,
                    ClosedSweep = two.Closed,
                    MaintainHeight = two.MaintainHeight,
                    UseLegacySweeper = true,
                }
                let firsts = stations.Map(static pair => pair.First)
                let seconds = stations.Map(static pair => pair.Second)
                from made in two.Perform(
                    () => sweeper.PerformSweep(two.First, two.Second, profiles, firsts, seconds),
                    count => sweeper.PerformSweepRebuild(two.First, two.Second, profiles, firsts, seconds, count),
                    accuracy => sweeper.PerformSweepRefit(two.First, two.Second, profiles, firsts, seconds, accuracy))
                select new Shapes<Brep>(made),
            OnRails two => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, two)),
        });

    private static Fin<(Curve Path, SweepFrame Frame, Vector3d Up)> Framed(Rail rail)
        => rail.Alignment switch {
            Alignment.Freeform => (rail.Path, SweepFrame.Freeform, Vector3d.Unset),
            Alignment.Roadlike { Up: var up } => Fault.Unless(up.IsValid && !up.IsZero, RhinoReason.Invalid, up)
                .Map(_ => (rail.Path, Frame: SweepFrame.Roadlike, Up: up)),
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
        => Calls.OnGeometry([rail],
            from stations in IO.lift(() => Spacing.Normalized(conditions.Tolerances, rail))
            from present in IO.lift(Fault.Unless(!stations.IsEmpty, RhinoReason.Missing, Spacing))
            let domain = rail.Domain
            from samples in IO.lift(Calls.Each(stations, (station, index) => {
                double outer = Radius.At(station.Normalized);
                Option<double> inner = Inner.Map(law => law.At(station.Normalized));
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
