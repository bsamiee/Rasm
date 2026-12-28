using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public enum NetworkFailure {
    None = 0,
    Sorting = 1,
    Initialization = 2,
    Build = 3,
    Validity = 4,
}

public closed record SurfacePatch : IOperation<Seq<BoundaryCurve>, Shapes<Brep>> {
    public static SurfacePatch Edges { get; } = new Plain(nameof(Edges));

    private sealed record Plain(string Name) : SurfacePatch {
        public override string ToString() => Name;
    }

    public sealed record Planar : SurfacePatch {
        public Option<Plane> Frame { get; init; }
    }

    public sealed record Network : SurfacePatch {
        public Seq<BoundaryCurve> Across { get; init; }
        public Option<double> Interior { get; init; }
    }

    public sealed record Fitted : SurfacePatch {
        public Seq<GeometryBase> Inside { get; init; }
        public (int U, int V) Spans { get; init; } = (10, 10);
        public bool Trim { get; init; } = true;
        public double PointSpacing { get; init; } = 1d;
        public double Flexibility { get; init; } = 1d;
        public Option<(Surface Surface, double Pull)> Start { get; init; }
        public Seq<IsoStatus> FixedSides { get; init; }
    }

    public sealed record Variational : SurfacePatch {
        public Seq<Curve> Inner { get; init; }
        public Seq<Point3d> Points { get; init; }
        public bool Threaded { get; init; } = true;
        public Option<RhinoVariationalDomain> Domain { get; init; }
        public Option<int> MaxRefinements { get; init; }
        public Option<(int U, int V)> Degree { get; init; }
        public Option<(int U, int V)> Spans { get; init; }
        public Option<(double Stretching, double Bending, double RocBending)> Energy { get; init; }
        public Option<double> UVRotation { get; init; }
        public Option<(double Relative, double Zero)> Curvature { get; init; }
        public Option<double> InternalTolerance { get; init; }
        public Option<Surface> Initial { get; init; }
        public bool PreserveEdges { get; init; }
    }

    public sealed record Blend : SurfacePatch {
        public int Spans { get; init; } = 1;
        public Option<Point3d> Center { get; init; }
        public Option<Vector3d> Normal { get; init; }
        public Option<(double Relative, double Zero, int MaxRefinements)> Refinement { get; init; }
    }

    private static readonly Seq<IsoStatus> s_sides = [IsoStatus.West, IsoStatus.South, IsoStatus.East, IsoStatus.North];

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<BoundaryCurve> boundary) {
        Seq<GeometryBase> guides = this switch {
            Network network => network.Across.Bind(static curve => curve.Held),
            Fitted fitted => [.. fitted.Inside, .. fitted.Start.ToSeq().Map(static start => start.Surface)],
            Variational patch => [.. patch.Inner, .. patch.Initial.ToSeq()],
            Planar or Plain or Blend => [],
        };
        double tolerance = conditions.Tolerances.Absolute;
        return Calls.OnGeometry(boundary.Bind(static curve => curve.Held) + guides, (this switch {
            Planar { Frame: { IsSome: true } frame } =>
                from curves in Drawn(boundary, BlendContinuity.Position)
                from brep in Calls.Of(() => Brep.CreateTrimmedPlane(frame.IfNone(Plane.Unset), curves))
                select new Shapes<Brep>(brep) { Sources = [toSeq(Range(0, curves.Count))] },
            Planar =>
                from curves in Drawn(boundary, BlendContinuity.Position)
                from made in Shapes<Brep>.Mapped(() => (Brep.CreatePlanarBrepsWithIndexMap(curves, tolerance, out int[][] sources), sources), minimum: 1)
                select made with { Findings = made.Unused(curves.Count) },
            Plain => Drawn(boundary, BlendContinuity.Position).Bind(curves => curves.Count is >= 2 and <= 4
                ? Calls.Of(() => Brep.CreateEdgeSurface(curves)).Map(static brep => new Shapes<Brep>(brep))
                : IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Edges), curves.Count)))),
            Network network => Networked(conditions, network, boundary),
            Fitted fitted =>
                from curves in Drawn(boundary, BlendContinuity.Tangency)
                from brep in Calls.Of(() => Brep.CreatePatch(
                    [.. curves, .. fitted.Inside], fitted.Start.Map(static held => held.Surface).ValueUnsafe(), fitted.Spans.U, fitted.Spans.V, fitted.Trim,
                    boundary.Exists(static curve => curve.Continues), fitted.PointSpacing, fitted.Flexibility, fitted.Start.Map(static held => held.Pull).IfNone(0d),
                    [.. s_sides.Map(side => fitted.FixedSides.Exists(held => held == side))], tolerance))
                select new Shapes<Brep>(brep),
            Variational patch =>
                (from curves in Drawn(boundary, BlendContinuity.Curvature)
                 let edges = curves.Zip(boundary, static (curve, stated) => new Brep.CurveConstraint(curve, stated.Continuity.Map(EdgeConnection.Geometric).IfNone(Continuity.None)))
                 from domain in IO.lift(patch.Domain.Traverse(static mode => Conversions.Known(mode)).As())
                 from settings in IO.lift(() => {
                     Brep.VariationalPatchSettings options = new() {
                         Tolerance = conditions.Tolerances.Absolute,
                         InternalTolerance = patch.InternalTolerance.IfNone(conditions.Tolerances.Absolute),
                         AngleToleranceRadians = conditions.Tolerances.Angle,
                         PreserveEdges = patch.PreserveEdges,
                     };
                     patch.Curvature.Iter(value => (options.CurvatureRelativeTolerance, options.CurvatureZeroTolerance) = value);
                     patch.Degree.Iter(value => (options.DegreeU, options.DegreeV) = value);
                     patch.Spans.Iter(value => (options.SpanCountU, options.SpanCountV) = value);
                     domain.Iter(value => options.Domain = value);
                     patch.Energy.Iter(value => (options.Stretching, options.Bending, options.RocBending) = value);
                     patch.UVRotation.Iter(value => options.UVRotation = value);
                     patch.MaxRefinements.Iter(value => options.MaxRefinements = value);
                     patch.Initial.Iter(value => options.InitialSurface = value);
                     return options;
                 })
                 from environment in IO.env
                 from patched in Scopes.Captured(() => (Patch: Brep.CreateVariationalPatch(
                     edges, patch.Inner.Map(static inner => new Brep.CurveConstraint(inner)), patch.Points.Map(static point => new Brep.PointConstraint(point)),
                     settings, patch.Threaded, environment.Token, conditions.Progress.ValueUnsafe(), out Brep.VariationalPatchResult result), Result: result), static made => [made.Patch])
                 from held in Calls.Maybe(() => patched.Patch)
                 from made in IO.lift(environment.Token.IsCancellationRequested
                     ? Errors.Cancelled
                     : Conversions.Unreported(held.IsNone ? patched.Result.Error : null).Bind(_ => Conversions.Required(held)))
                 select new Shapes<Brep>(made) {
                     Findings = [
                         .. Conversions.Present<Finding>(patched.Result is { G0: not null } or { G1: not null } or { G2: not null } or { G0Int: not null },
                             new Finding.Smoothness(patched.Result)).ToSeq(),
                         .. Conversions.Present(patched.Result.Warning).Map<Finding>(static warning => new Finding.Log(warning)).ToSeq(),
                     ],
                 }).BracketFail(),
            Blend blend => Blended(conditions, blend, boundary),
        }).Bracket());
    }

    private static IO<Seq<Curve>> Drawn(Seq<BoundaryCurve> boundary, BlendContinuity most)
        => boundary.Map(static (curve, index) => (Curve: curve, Index: index)).MapM(row => row.Curve switch {
            { Continues: false, Curve: BrepEdge or BrepTrim } when most is not BlendContinuity.Position => row.Curve.Drawn(row.Index).Bind(static edge => Scopes.Acquired(Calls.Of(edge.DuplicateCurve))),
            { Continues: false } => row.Curve.Drawn(row.Index),
            _ => IO.lift(() => (row.Curve.Asked(most, row.Index), row.Curve.Edged(row.Index)).Apply(static Curve (_, edged) => edged.Edge).As()),
        });

    private static IO<Shapes<Brep>> Networked(Conditions conditions, Network network, Seq<BoundaryCurve> along)
        => from curves in Drawn(along, BlendContinuity.Curvature)
           from across in Drawn(network.Across, BlendContinuity.Curvature)
           from shared in IO.lift(() => BoundaryCurve.Shared(along))
           let interior = network.Interior.IfNone(conditions.Tolerances.Absolute)
           from made in Scopes.Captured(() => across.IsEmpty
               ? (Surface: NurbsSurface.CreateNetworkSurface(curves, Fitting(shared), conditions.Tolerances.Absolute, interior, conditions.Tolerances.Angle, out int error),
                   Failure: (NetworkFailure)error)
               : (Surface: NurbsSurface.CreateNetworkSurface(
                   curves, Fitting(along[0].Continuity), Fitting(along[^1].Continuity), across, Fitting(network.Across[0].Continuity), Fitting(network.Across[^1].Continuity),
                   conditions.Tolerances.Absolute, interior, conditions.Tolerances.Angle, out int crossed), Failure: (NetworkFailure)crossed), static answer => [answer.Surface])
           from surface in IO.lift(made.Failure is NetworkFailure.None
               ? Conversions.Required(made.Surface, subject: nameof(NurbsSurface.CreateNetworkSurface))
               : Fault.Of(RhinoReason.Declined, Seq<Finding>(new Finding.Code(made.Failure))))
           from valid in Calls.Of(() => surface)
           from brep in Calls.Of(() => Brep.CreateFromSurface(valid))
           select new Shapes<Brep>(brep);

    private static int Fitting(Option<BlendContinuity> continuity) => continuity.Map(static asked => (int)asked + 1).IfNone(0);

    private static unsafe IO<Shapes<Brep>> Blended(Conditions conditions, Blend blend, Seq<BoundaryCurve> boundary)
        => from curves in Drawn(boundary, BlendContinuity.Curvature)
           from continuity in IO.lift(() => BoundaryCurve.Shared(boundary))
           from kind in IO.lift((blend.Center.IsSome, blend.Normal.IsSome, blend.Refinement.IsSome) switch {
               (false, false, false) => rhino_multi_blend_center_kind.automatic,
               (true, false, false) => rhino_multi_blend_center_kind.center,
               (true, true, false) => rhino_multi_blend_center_kind.center_and_normal,
               (true, true, true) => rhino_multi_blend_center_kind.refined,
               _ => Fin.Fail<rhino_multi_blend_center_kind>(Fault.Of(RhinoReason.Unsupported, blend)),
           })
           let refinement = blend.Refinement.IfNone((0d, 0d, 0))
           let loop = curves.Map(static curve => Interop.NativeGeometryConstPointer(curve)).ToArray()
           from faces in Scopes.Acquired(IO.lift(() => Native.GeometryRows(nameof(Blend), static made => Calls.Validated<Surface>(made.ValueUnsafe(), nameof(Blend)), surfaces => {
               rhino_multi_blend options = new() {
                   kind = kind,
                   center = blend.Center.IfNone(Point3d.Origin),
                   normal = blend.Normal.IfNone(Vector3d.ZAxis),
                   curvature_relative_tolerance = refinement.Relative,
                   curvature_zero_tolerance = refinement.Zero,
                   max_refinements = refinement.MaxRefinements,
                   tolerance = conditions.Tolerances.Absolute,
                   angle_tolerance_radians = conditions.Tolerances.Angle,
                   spans = blend.Spans,
                   continuity = (int)continuity.IfNone(BlendContinuity.Position),
               };
               fixed (nint* first = loop)
                   return ModelingNative.rhino_multi_blend_create((ON_Geometry**)first, (nuint)loop.Length, &options, *surfaces);
           }, [.. curves])))
           from breps in Scopes.Transfer(faces.Map(static face => Calls.Of(() => Brep.CreateFromSurface(face))))
           select new Shapes<Brep>(breps);
}
