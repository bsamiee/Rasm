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

public sealed record SweepProfile(Curve Shape, Plane Basis, Spacing Spacing) {
    public LawPlacement Placement { get; init; } = new();

    internal IO<Seq<(Curve Shape, double At)>> Along(Tolerances tolerances, Curve rail, Option<Vector3d> up)
        => Products.Acquired(
            new Frames.Along(new SweepRail(rail) { Alignment = up.Match(Some: Alignment (direction) => new Alignment.Roadlike(direction), None: static () => new Alignment.Freeform()) }, Spacing)
                .Arrayed(tolerances, Shape, Basis, Placement)
                .Map(static placed => placed.Map(static row => (Shape: row.Copy, At: row.Station.Parameter)).Strict()),
            static placed => IO.lift(() => placed.Iter(static row => row.Shape.Dispose())));
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SweepDefinition {

    // --- [STATE]

    public bool Closed { get; init; }

    public CurveFit Fit { get; init; } = new CurveFit.AsIs();

    // --- [CASES]

    public sealed record Unplaced(Curve Rail, Seq<Curve> Shapes) : SweepDefinition {
        public Option<Vector3d> Up { get; init; }

        public SweepBlend Blend { get; init; } = SweepBlend.Local;

        public SweepMiter Miter { get; init; } = SweepMiter.None;

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }

        public bool RefitRail { get; init; } = true;
    }

    public sealed record OnSurface(BrepTrim Rail, Seq<Curve> Shapes) : SweepDefinition {
        public SweepBlend Blend { get; init; } = SweepBlend.Local;

        public SweepMiter Miter { get; init; } = SweepMiter.None;

        public Option<Point3d> Start { get; init; }

        public Option<Point3d> End { get; init; }

        public bool RefitRail { get; init; } = true;
    }

    public sealed record Placed(Curve Rail, Seq<(Curve Shape, double At)> Shapes) : SweepDefinition {
        public Option<Vector3d> Up { get; init; }

        public SweepBlend Blend { get; init; } = SweepBlend.Local;

        public SweepMiter Miter { get; init; } = SweepMiter.None;
    }

    public sealed record Driven(Curve Rail, SweepProfile Profile) : SweepDefinition {
        public Option<Vector3d> Up { get; init; }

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

    // --- [BREPS]

    public IO<Seq<Brep>> ToBreps(Tolerances tolerances)
        => Switch(
            (Sweep: this, Tolerances: tolerances, Fit: Fit.Parameters),
            unplaced: static (at, sweep) => Products.Many(() => Brep.CreateFromSweep(
                sweep.Rail, sweep.Shapes, Conversions.Unset(sweep.Start), Conversions.Unset(sweep.End),
                sweep.Up.IsSome ? SweepFrame.Roadlike : SweepFrame.Freeform, Conversions.Unset(sweep.Up), at.Sweep.Closed, sweep.Blend, sweep.Miter,
                at.Tolerances.Absolute, at.Fit.RebuildType, at.Fit.RebuildPointCount, at.Fit.RefitTolerance, sweep.RefitRail)),
            onSurface: static (at, sweep) => Products.Many(() => Brep.CreateFromSweep(
                sweep.Rail, sweep.Shapes, Conversions.Unset(sweep.Start), Conversions.Unset(sweep.End),
                SweepFrame.AlignWithSurface, Vector3d.Unset, at.Sweep.Closed, sweep.Blend, sweep.Miter,
                at.Tolerances.Absolute, at.Fit.RebuildType, at.Fit.RebuildPointCount, at.Fit.RefitTolerance, sweep.RefitRail)),
            placed: static (at, sweep) => at.Sweep.Swept(at.Tolerances, sweep.Rail, sweep.Up, sweep.Blend, sweep.Miter, sweep.Shapes),
            driven: static (at, sweep) => sweep.Profile.Along(at.Tolerances, sweep.Rail, sweep.Up)
                .Bind(shapes => at.Sweep.Swept(at.Tolerances, sweep.Rail, sweep.Up, sweep.Blend, sweep.Miter, shapes)).Bracket(),
            rails: static (at, sweep) => Products.Many(() => Brep.CreateFromSweep(
                sweep.First, sweep.Second, sweep.Shapes, Conversions.Unset(sweep.Start), Conversions.Unset(sweep.End), at.Sweep.Closed, at.Tolerances.Absolute,
                at.Fit.RebuildType, at.Fit.RebuildPointCount, at.Fit.RefitTolerance, sweep.MaintainHeight, sweep.AutoAdjust)),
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
                select swept);

    private IO<Seq<Brep>> Swept(Tolerances tolerances, Curve rail, Option<Vector3d> up, SweepBlend blend, SweepMiter miter, Seq<(Curve Shape, double At)> stations)
        => from sweeper in IO.lift(() => new SweepOneRail {
               SweepTolerance = tolerances.Absolute, AngleToleranceRadians = tolerances.Angle, ClosedSweep = Closed, GlobalShapeBlending = blend is SweepBlend.Global, MiterType = (int)miter,
           })
           from aligned in IO.lift(() => up.Iter(sweeper.SetRoadlikeUpDirection))
           let ordered = toSeq(stations.OrderBy(static row => row.At))
           let shapes = ordered.Map(static row => row.Shape)
           let parameters = ordered.Map(static row => row.At)
           from swept in Fit.Switch(
               (Sweeper: sweeper, Rail: rail, Shapes: shapes, At: parameters),
               asIs: static (run, _) => Products.Many(() => run.Sweeper.PerformSweep(run.Rail, run.Shapes, run.At)),
               rebuild: static (run, rebuild) => Products.Many(() => run.Sweeper.PerformSweepRebuild(run.Rail, run.Shapes, run.At, rebuild.Count)),
               refit: static (run, refit) => Products.Many(() => run.Sweeper.PerformSweepRefit(run.Rail, run.Shapes, run.At, refit.Tolerance)))
           select swept;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record SubDSweep {

    // --- [STATE]

    public bool Closed { get; init; }

    public bool Corners { get; init; }

    // --- [CASES]

    public sealed record OneRail(Curve Rail, Seq<Curve> Shapes) : SubDSweep {
        public Option<Vector3d> Up { get; init; }
    }

    public sealed record Driven(Curve Rail, SweepProfile Profile) : SubDSweep {
        public Option<Vector3d> Up { get; init; }
    }

    public sealed record TwoRails(Curve First, Curve Second, Seq<Curve> Shapes) : SubDSweep;

    // --- [SUBDS]

    public IO<SubD> ToSubD(Tolerances tolerances)
        => Switch(
            (Sweep: this, Tolerances: tolerances),
            oneRail: static (at, sweep) => at.Sweep.Railed(sweep.Rail, sweep.Up, sweep.Shapes),
            driven: static (at, sweep) => sweep.Profile.Along(at.Tolerances, sweep.Rail, sweep.Up)
                .Bind(shapes => at.Sweep.Railed(sweep.Rail, sweep.Up, shapes.Map(static row => row.Shape))).Bracket(),
            twoRails: static (at, sweep) =>
                (from rails in Products.Acquired(CurveLowerings.Nurbs([sweep.First, sweep.Second]))
                 from sections in Products.Acquired(CurveLowerings.Nurbs(sweep.Shapes))
                 from made in Products.Of(() => SubD.CreateFromSweep(rails[0], rails[1], sections, at.Sweep.Closed, at.Sweep.Corners))
                 select made).Bracket());

    private IO<SubD> Railed(Curve rail, Option<Vector3d> up, Seq<Curve> shapes)
        => (from path in Products.Acquired(Products.Of(rail.ToNurbsCurve))
            from sections in Products.Acquired(CurveLowerings.Nurbs(shapes))
            from made in Products.Of(() => SubD.CreateFromSweep(path, sections, Closed, Corners, up.IsSome, Conversions.Unset(up)))
            select made).Bracket();
}

public sealed record Pipe(Curve Rail, Law Radius, Spacing Spacing) {
    public Option<Law> Inner { get; init; }

    public PipeCapMode Cap { get; init; } = PipeCapMode.Round;

    public bool LocalBlending { get; init; }

    public bool FitRail { get; init; }

    public IO<Seq<Brep>> ToBreps(Tolerances tolerances)
        => from sampled in IO.lift(() => Spacing.Along(tolerances, Rail))
           let domain = Rail.Domain
           let parameters = sampled.Map(row => domain.NormalizedParameterAt(row.Parameter))
           let outer = sampled.Map(row => Radius.At(row.Normalized))
           from piped in Inner.Match(
               Some: inner => Products.Many(() => Brep.CreateThickPipe(
                   Rail, parameters, sampled.Map(row => inner.At(row.Normalized)), outer, LocalBlending, Cap, FitRail, tolerances.Absolute, tolerances.Angle)),
               None: () => Products.Many(() => Brep.CreatePipe(Rail, parameters, outer, LocalBlending, Cap, FitRail, tolerances.Absolute, tolerances.Angle)))
           select piped;
}
