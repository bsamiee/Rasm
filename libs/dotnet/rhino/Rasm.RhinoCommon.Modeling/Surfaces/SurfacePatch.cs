using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public enum NetworkFailure {
    None = 0,
    Sorting = 1,
    Initialization = 2,
    Build = 3,
    Validity = 4,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class NetworkContinuity {
    public static readonly NetworkContinuity Loose = new(0);
    public static readonly NetworkContinuity Position = new(1);
    public static readonly NetworkContinuity Tangency = new(2);
    public static readonly NetworkContinuity Curvature = new(3);
}

public sealed record NetworkCrossing(Seq<Curve> V) {
    public (NetworkContinuity Start, NetworkContinuity End) UEnds { get; init; } = (NetworkContinuity.Position, NetworkContinuity.Position);
    public (NetworkContinuity Start, NetworkContinuity End) VEnds { get; init; } = (NetworkContinuity.Position, NetworkContinuity.Position);
}

public closed record BlendCenter {
    public sealed record Automatic : BlendCenter;

    public sealed record Position(Point3d Point) : BlendCenter;

    public sealed record Oriented(Point3d Point, Vector3d Normal) : BlendCenter;

    public sealed record Refined(Point3d Point, Vector3d Normal, (double Relative, double Zero) Curvature, int MaxRefinements) : BlendCenter;

    internal rhino_multi_blend Parameters => this switch {
        Automatic => new() { kind = rhino_multi_blend_center_kind.automatic },
        Position position => new() { kind = rhino_multi_blend_center_kind.center, center = position.Point },
        Oriented oriented => new() { kind = rhino_multi_blend_center_kind.center_and_normal, center = oriented.Point, normal = oriented.Normal },
        Refined refined => new() {
            kind = rhino_multi_blend_center_kind.refined,
            center = refined.Point,
            normal = refined.Normal,
            curvature_relative_tolerance = refined.Curvature.Relative,
            curvature_zero_tolerance = refined.Curvature.Zero,
            max_refinements = refined.MaxRefinements,
        },
    };
}

public closed record SurfacePatch : IOperation<Seq<GeometryBase>, Shapes<Brep>> {

    // --- [CASES]

    public sealed record Planar : SurfacePatch;

    public sealed record Edges : SurfacePatch;

    public sealed record Network : SurfacePatch {
        public NetworkContinuity Continuity { get; init; } = NetworkContinuity.Curvature;
        public Option<NetworkCrossing> Crossing { get; init; }
        public Option<double> Interior { get; init; }
    }

    public sealed record Fitted : SurfacePatch {
        public (int U, int V) Spans { get; init; } = (10, 10);
        public bool Trim { get; init; } = true;
        public bool Tangent { get; init; }
        public double PointSpacing { get; init; } = 1d;
        public double Flexibility { get; init; } = 1d;
        public Option<(Surface Surface, double Pull)> Start { get; init; }
        public Seq<IsoStatus> FixedSides { get; init; }
    }

    public sealed record Variational : SurfacePatch {
        public Map<int, Continuity> EdgeContinuity { get; init; }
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
        public BlendContinuity Continuity { get; init; } = BlendContinuity.Tangency;
        public BlendCenter Center { get; init; } = new BlendCenter.Automatic();
    }

    // --- [RUN]

    public unsafe IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
        => Calls.OnGeometry([.. boundary.Filter(static item => item is not null), .. this switch {
            Network network => network.Crossing.ToSeq().Bind(static cross => cross.V.Map(static GeometryBase (curve) => curve)),
            Fitted fitted => fitted.Start.ToSeq().Map(static GeometryBase (start) => start.Surface),
            Variational patch => [.. patch.Inner, .. patch.Initial.ToSeq()],
            Planar or Edges or Blend => Seq<GeometryBase>(),
        }], this switch {
            Planar => IO.lift(() => Shapes<Curve>.Typed(boundary))
                .Bind(curves => Shapes<Brep>.Mapped(() => (Brep.CreatePlanarBrepsWithIndexMap(curves, conditions.Tolerances.Absolute, out int[][] sources), sources), minimum: 1)
                    .Map(made => made with { Findings = made.Unused(curves.Count) })),
            Edges => IO.lift(() => Shapes<Curve>.Typed(boundary)).Bind(curves => curves.Count switch {
                >= 2 and <= 4 => Calls.Of(() => Brep.CreateEdgeSurface(curves)).Map(static brep => new Shapes<Brep>(brep)),
                var count => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Edges), count))),
            }),
            Network { Continuity: var continuity, Crossing: var crossing, Interior: var interior } =>
                (from curves in IO.lift(() => Shapes<Curve>.Typed(boundary))
                 let accuracy = interior.IfNone(conditions.Tolerances.Absolute)
                 from made in Shapes.Captured(() => crossing.Match(
                     Some: across => (Surface: NurbsSurface.CreateNetworkSurface(
                         curves, across.UEnds.Start, across.UEnds.End, across.V, across.VEnds.Start, across.VEnds.End,
                         conditions.Tolerances.Absolute, accuracy, conditions.Tolerances.Angle, out int error), Failure: (NetworkFailure)error),
                     None: () => (Surface: NurbsSurface.CreateNetworkSurface(
                         curves, continuity, conditions.Tolerances.Absolute, accuracy, conditions.Tolerances.Angle, out int error), Failure: (NetworkFailure)error)), static answer => [answer.Surface])
                 from held in IO.lift(made.Failure switch {
                     NetworkFailure.None => Conversions.Required(made.Surface, subject: nameof(NurbsSurface.CreateNetworkSurface)),
                     var failure => Fault.Of(RhinoReason.Declined, Seq<Finding>(new Finding.Code(failure))),
                 })
                 from valid in Calls.Of(() => held)
                 from brep in Calls.Of(() => Brep.CreateFromSurface(valid))
                 select new Shapes<Brep>(brep)).Bracket(),
            Fitted {
                Spans: var spans, Trim: var trim, Tangent: var tangent, PointSpacing: var spacing,
                Flexibility: var flexibility, Start: var start, FixedSides: var fixedSides,
            } =>
                Calls.Of(() => Brep.CreatePatch(
                        boundary, start.Map(static held => held.Surface).ValueUnsafe(), spans.U, spans.V, trim, tangent, spacing, flexibility,
                        start.Map(static held => held.Pull).IfNone(0d), [.. s_sides.Map(side => fixedSides.Exists(held => held == side))], conditions.Tolerances.Absolute))
                    .Map(static brep => new Shapes<Brep>(brep)),
            Variational variational =>
                (from curves in IO.lift(() => Shapes<Curve>.Typed(boundary))
                 from bounded in IO.lift(Calls.Each(toSeq(variational.EdgeContinuity.Keys), (index, _) => Conversions.Within(index, curves.Count)))
                 from domain in IO.lift(variational.Domain.Traverse(static mode => Conversions.Known(mode)).As())
                 from settings in IO.lift(() => {
                     Brep.VariationalPatchSettings options = new() {
                         Tolerance = conditions.Tolerances.Absolute,
                         InternalTolerance = variational.InternalTolerance.IfNone(conditions.Tolerances.Absolute),
                         AngleToleranceRadians = conditions.Tolerances.Angle,
                         PreserveEdges = variational.PreserveEdges,
                     };
                     variational.Curvature.Iter(value => (options.CurvatureRelativeTolerance, options.CurvatureZeroTolerance) = value);
                     variational.Degree.Iter(value => (options.DegreeU, options.DegreeV) = value);
                     variational.Spans.Iter(value => (options.SpanCountU, options.SpanCountV) = value);
                     domain.Iter(value => options.Domain = value);
                     variational.Energy.Iter(value => (options.Stretching, options.Bending, options.RocBending) = value);
                     variational.UVRotation.Iter(value => options.UVRotation = value);
                     variational.MaxRefinements.Iter(value => options.MaxRefinements = value);
                     variational.Initial.Iter(value => options.InitialSurface = value);
                     return options;
                 })
                 from environment in IO.env
                 from patched in Shapes.Captured(() => (Patch: Brep.CreateVariationalPatch(
                     curves.Map((curve, index) => variational.EdgeContinuity.Find(index)
                         .Map(kind => new Brep.CurveConstraint(curve, kind)).IfNone(() => new Brep.CurveConstraint(curve))),
                     variational.Inner.Map(static inner => new Brep.CurveConstraint(inner)),
                     variational.Points.Map(static point => new Brep.PointConstraint(point)),
                     settings, variational.Threaded, environment.Token, conditions.Progress.ValueUnsafe(), out Brep.VariationalPatchResult result), Result: result), static made => [made.Patch])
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
            Blend { Continuity: not (BlendContinuity.Position or BlendContinuity.Tangency or BlendContinuity.Curvature) } blend
                => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(Blend), blend.Continuity))),
            Blend { Spans: var spans, Continuity: var continuity, Center: var center } =>
                (from curves in IO.lift(() => Shapes<Curve>.Typed(boundary))
                 from profile in use(() => new SimpleArrayCurvePointer(curves))
                 from surfaces in use(static () => new SimpleArrayGeometryPointer())
                 from faces in Scopes.Acquired(Shapes<Surface>.Created(() => Native.Value<byte>(nameof(Blend), _ => {
                     rhino_multi_blend options = center.Parameters with {
                         tolerance = conditions.Tolerances.Absolute,
                         angle_tolerance = conditions.Tolerances.Angle,
                         spans = spans,
                         continuity = (int)continuity,
                     };
                     return ModelingNative.rhino_multi_blend_create((void*)profile.ConstPointer(), &options, (void*)surfaces.NonConstPointer());
                 }, [.. curves]), surfaces.ToNonConstArray))
                 from breps in Scopes.Transfer(faces.Map(static face => Calls.Of(() => Brep.CreateFromSurface(face))))
                 select new Shapes<Brep>(breps)).Bracket(),
        });

    // --- [LOWERING]

    private static readonly Seq<IsoStatus> s_sides = [IsoStatus.West, IsoStatus.South, IsoStatus.East, IsoStatus.North];

}
