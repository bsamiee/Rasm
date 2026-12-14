using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record CurveFit {
    internal (SweepRebuild RebuildType, int RebuildPointCount, double RefitTolerance) Parameters => Switch(
        asIs: static _ => (SweepRebuild.None, 0, 0d), rebuild: static fit => (SweepRebuild.Rebuild, fit.Count, 0d), refit: static fit => (SweepRebuild.Refit, 0, fit.Tolerance));

    public sealed record AsIs : CurveFit;

    public sealed record Rebuild(int Count) : CurveFit;

    public sealed record Refit(double Tolerance) : CurveFit;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SweepDefinition {

    // --- [STATE]

    public bool Closed { get; init; }

    public CurveFit Fit { get; init; } = new CurveFit.AsIs();

    // --- [CASES]

    public sealed record Unplaced(SweepRail Rail, Seq<Curve> Shapes) : SweepDefinition {
        public SweepBlend Blend { get; init; } = SweepBlend.Local;

        public SweepMiter Miter { get; init; } = SweepMiter.None;

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }

        public bool RefitRail { get; init; } = true;
    }

    public sealed record Placed(SweepRail Rail, Seq<(Curve Shape, double At)> Shapes) : SweepDefinition {
        public SweepBlend Blend { get; init; } = SweepBlend.Local;

        public SweepMiter Miter { get; init; } = SweepMiter.None;
    }

    public sealed record Driven(SweepRail Rail, Curve Shape, Plane Basis, Spacing Spacing) : SweepDefinition {
        public LawPlacement Placement { get; init; } = new();

        public SweepBlend Blend { get; init; } = SweepBlend.Local;

        public SweepMiter Miter { get; init; } = SweepMiter.None;
    }

    public sealed record Rails(Curve First, Curve Second, Seq<Curve> Shapes) : SweepDefinition {
        public bool MaintainHeight { get; init; }

        public bool AutoAdjust { get; init; } = true;

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }
    }

    public sealed record RailsPlaced(Curve First, Curve Second, Seq<(Curve Shape, double First, double Second)> Shapes) : SweepDefinition {
        public bool MaintainHeight { get; init; }
    }

    public sealed record Pipe(Curve Rail, Law Radius, Spacing Spacing) : SweepDefinition {
        public Option<Law> Inner { get; init; }

        public PipeCapMode Cap { get; init; } = PipeCapMode.Round;

        public bool LocalBlending { get; init; }

        public bool FitRail { get; init; }
    }

    // --- [BREPS]

    public IO<Seq<Brep>> ToBreps(Tolerances tolerances)
        => Switch(
            (Sweep: this, Tolerances: tolerances),
            unplaced: static (at, sweep) => Hosted(at, sweep.Rail, sweep.Shapes, sweep.Start, sweep.End, sweep.Blend, sweep.Miter, sweep.RefitRail),
            placed: static (at, sweep) => OneRail(at, sweep.Rail, sweep.Blend, sweep.Miter, sweep.Shapes),
            driven: static (at, sweep) => Positioned(at.Tolerances, sweep).Bind(shapes => OneRail(at, sweep.Rail, sweep.Blend, sweep.Miter, shapes)).Bracket(),
            rails: static (at, sweep) => {
                (SweepRebuild rebuild, int count, double refit) = at.Sweep.Fit.Parameters;
                return Products.Many(() => Brep.CreateFromSweep(
                    sweep.First, sweep.Second, sweep.Shapes, Conversions.Unset(sweep.Start), Conversions.Unset(sweep.End), at.Sweep.Closed, at.Tolerances.Absolute,
                    rebuild, count, refit, sweep.MaintainHeight, sweep.AutoAdjust));
            },
            railsPlaced: static (at, sweep) =>
                from sweeper in IO.lift(() => new SweepTwoRail {
                    SweepTolerance = at.Tolerances.Absolute, AngleToleranceRadians = at.Tolerances.Angle, ClosedSweep = at.Sweep.Closed, MaintainHeight = sweep.MaintainHeight, UseLegacySweeper = true,
                })
                let shapes = sweep.Shapes.Map(static row => row.Shape)
                let first = sweep.Shapes.Map(static row => row.First)
                let second = sweep.Shapes.Map(static row => row.Second)
                from swept in at.Sweep.Fit.Switch(
                    (Sweeper: sweeper, Sweep: sweep, Shapes: shapes, First: first, Second: second),
                    asIs: static (run, _) => Products.Many(() => run.Sweeper.PerformSweep(run.Sweep.First, run.Sweep.Second, run.Shapes, run.First, run.Second)),
                    rebuild: static (run, rebuild) => Products.Many(() => run.Sweeper.PerformSweepRebuild(run.Sweep.First, run.Sweep.Second, run.Shapes, run.First, run.Second, rebuild.Count)),
                    refit: static (run, refit) => Products.Many(() => run.Sweeper.PerformSweepRefit(run.Sweep.First, run.Sweep.Second, run.Shapes, run.First, run.Second, refit.Tolerance)))
                select swept,
            pipe: static (at, sweep) =>
                from sampled in IO.lift(() => sweep.Spacing.Along(at.Tolerances, sweep.Rail))
                let domain = sweep.Rail.Domain
                let parameters = sampled.Map(row => domain.NormalizedParameterAt(row.Parameter))
                let outer = sampled.Map(row => sweep.Radius.At(row.Normalized))
                from piped in sweep.Inner.Match(
                    Some: inner => Products.Many(() => Brep.CreateThickPipe(
                        sweep.Rail, parameters, sampled.Map(row => inner.At(row.Normalized)), outer, sweep.LocalBlending, sweep.Cap, sweep.FitRail, at.Tolerances.Absolute, at.Tolerances.Angle)),
                    None: () => Products.Many(() => Brep.CreatePipe(sweep.Rail, parameters, outer, sweep.LocalBlending, sweep.Cap, sweep.FitRail, at.Tolerances.Absolute, at.Tolerances.Angle)))
                select piped);

    // --- [SUBDS]

    public IO<SubD> ToSubD(Tolerances tolerances, bool corners)
        => Switch(
            (Sweep: this, Tolerances: tolerances, Corners: corners),
            unplaced: static (at, sweep) => Railed(sweep.Rail, sweep.Shapes, at.Sweep.Closed, at.Corners),
            placed: static (at, sweep) => Railed(sweep.Rail, sweep.Shapes.Map(static row => row.Shape), at.Sweep.Closed, at.Corners),
            driven: static (at, sweep) => Positioned(at.Tolerances, sweep).Bind(shapes => Railed(sweep.Rail, shapes.Map(static row => row.Shape), at.Sweep.Closed, at.Corners)).Bracket(),
            rails: static (at, sweep) => Paired(sweep.First, sweep.Second, sweep.Shapes, at.Sweep.Closed, at.Corners),
            railsPlaced: static (at, sweep) => Paired(sweep.First, sweep.Second, sweep.Shapes.Map(static row => row.Shape), at.Sweep.Closed, at.Corners),
            pipe: static (_, _) => IO.fail<SubD>(Fault.Of(RhinoReason.Unsupported, nameof(Pipe))));

    // --- [LOWERING]

    private static IO<Seq<Brep>> Hosted((SweepDefinition Sweep, Tolerances Tolerances) at, SweepRail rail, Seq<Curve> shapes, Option<Point3d> start, Option<Point3d> end, SweepBlend blend, SweepMiter miter, bool refitRail)
        => from host in IO.lift(() => rail.Alignment.Host.ToFin(Fault.Of(RhinoReason.Unsupported, rail.Alignment)))
           let fit = at.Sweep.Fit.Parameters
           from swept in Products.Many(() => Brep.CreateFromSweep(
               rail.Alignment is Alignment.Surface surface ? surface.Trim : rail.Path, shapes, Conversions.Unset(start), Conversions.Unset(end),
               host.Frame, host.Normal, at.Sweep.Closed, blend, miter, at.Tolerances.Absolute, fit.RebuildType, fit.RebuildPointCount, fit.RefitTolerance, refitRail))
           select swept;

    private static IO<Seq<Brep>> OneRail((SweepDefinition Sweep, Tolerances Tolerances) at, SweepRail rail, SweepBlend blend, SweepMiter miter, Seq<(Curve Shape, double At)> stations)
        => rail.Alignment is Alignment.Surface
            ? Hosted(at, rail, toSeq(stations.OrderBy(static row => row.At)).Map(static row => row.Shape), None, None, blend, miter, refitRail: true)
            : Swept(at, rail, blend, miter, stations);

    private static IO<Seq<Brep>> Swept((SweepDefinition Sweep, Tolerances Tolerances) at, SweepRail rail, SweepBlend blend, SweepMiter miter, Seq<(Curve Shape, double At)> stations)
        => from host in IO.lift(() => Framed(rail))
           from sweeper in IO.lift(() => new SweepOneRail {
               SweepTolerance = at.Tolerances.Absolute, AngleToleranceRadians = at.Tolerances.Angle, ClosedSweep = at.Sweep.Closed, GlobalShapeBlending = blend is SweepBlend.Global, MiterType = (int)miter,
           })
           from aligned in when(host.Frame is SweepFrame.Roadlike, IO.lift(() => sweeper.SetRoadlikeUpDirection(host.Normal))).As()
           let ordered = toSeq(stations.OrderBy(static row => row.At))
           let shapes = ordered.Map(static row => row.Shape)
           let parameters = ordered.Map(static row => row.At)
           from swept in at.Sweep.Fit.Switch(
               (Sweeper: sweeper, rail.Path, Shapes: shapes, At: parameters),
               asIs: static (run, _) => Products.Many(() => run.Sweeper.PerformSweep(run.Path, run.Shapes, run.At)),
               rebuild: static (run, rebuild) => Products.Many(() => run.Sweeper.PerformSweepRebuild(run.Path, run.Shapes, run.At, rebuild.Count)),
               refit: static (run, refit) => Products.Many(() => run.Sweeper.PerformSweepRefit(run.Path, run.Shapes, run.At, refit.Tolerance)))
           select swept;

    private static IO<Seq<(Curve Shape, double At)>> Positioned(Tolerances tolerances, Driven sweep)
        => Products.Acquired(
            new Frames.Along(sweep.Rail, sweep.Spacing).Arrayed(tolerances, sweep.Shape, sweep.Basis, sweep.Placement)
                .Map(static placed => placed.Map(static row => (Shape: row.Copy, At: row.Station.Parameter)).Strict()),
            static placed => IO.lift(() => placed.Iter(static row => row.Shape.Dispose())));

    private static IO<SubD> Railed(SweepRail rail, Seq<Curve> shapes, bool closed, bool corners)
        => (from host in IO.lift(() => Framed(rail))
            from path in Products.Acquired(Products.Of(rail.Path.ToNurbsCurve))
            from sections in Products.Acquired(CurveLowerings.Nurbs(shapes))
            from made in Products.Of(() => SubD.CreateFromSweep(path, sections, closed, corners, host.Frame is SweepFrame.Roadlike, host.Normal))
            select made).Bracket();

    private static IO<SubD> Paired(Curve first, Curve second, Seq<Curve> shapes, bool closed, bool corners)
        => (from rails in Products.Acquired(CurveLowerings.Nurbs([first, second]))
            from sections in Products.Acquired(CurveLowerings.Nurbs(shapes))
            from made in Products.Of(() => SubD.CreateFromSweep(rails[0], rails[1], sections, closed, corners))
            select made).Bracket();

    private static Fin<(SweepFrame Frame, Vector3d Normal)> Framed(SweepRail rail)
        => rail.Alignment.Host.Filter(static held => held.Frame is not SweepFrame.AlignWithSurface).ToFin(Fault.Of(RhinoReason.Unsupported, rail.Alignment));
}
