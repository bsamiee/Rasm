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

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BlendCenter {
    public sealed record Automatic : BlendCenter;

    public sealed record Position(Point3d Point) : BlendCenter;

    public sealed record Oriented(Point3d Point, Vector3d Normal) : BlendCenter;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Patch : IOperation<Seq<GeometryBase>, Shapes<Brep>> {

    // --- [CASES]

    public sealed record Planar : Patch;

    public sealed record Edges : Patch;

    public sealed record Network : Patch {
        public NetworkContinuity Continuity { get; init; } = NetworkContinuity.Curvature;
        public Option<NetworkCrossing> Crossing { get; init; }
        public Option<double> Interior { get; init; }
    }

    public sealed record Fitted : Patch {
        public (int U, int V) Spans { get; init; } = (10, 10);
        public bool Trim { get; init; } = true;
        public bool Tangent { get; init; }
        public double PointSpacing { get; init; } = 1d;
        public double Flexibility { get; init; } = 1d;
        public Option<(Surface Surface, double Pull)> Start { get; init; }
        public Seq<IsoStatus> FixedSides { get; init; }
    }

    public sealed record Variational : Patch {
        public Map<int, Continuity> EdgeContinuity { get; init; }
        public Seq<(Curve Curve, Continuity Continuity)> Inner { get; init; }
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
        public Option<bool> PreserveEdges { get; init; }
    }

    public sealed record Blend : Patch {
        public int Spans { get; init; } = 1;
        public BlendContinuity Continuity { get; init; } = BlendContinuity.Tangency;
        public BlendCenter Center { get; init; } = new BlendCenter.Automatic();
    }

    // --- [RUN]

    public unsafe IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
        => this switch {
            Planar => IO.lift(() => Curves(boundary))
                .Bind(curves => Products.Many(() => (Brep.CreatePlanarBrepsWithIndexMap(curves, conditions.Tolerances.Absolute, out int[][] sources), sources))
                    .Map(static made => new Shapes<Brep>(made.Values) { Sources = toSeq(made.Out).Map(static row => toSeq(row)).Strict() })
                    .Map(made => made with { Findings = made.Unused(curves.Count) })),
            Edges => IO.lift(() => Curves(boundary)).Bind(curves => curves.Count switch {
                >= 2 and <= 4 => Products.Of(() => Brep.CreateEdgeSurface(curves)).Map(static brep => new Shapes<Brep>(brep)),
                var count => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Edges), count))),
            }),
            Network { Continuity: var continuity, Crossing: var crossing, Interior: var interior } =>
                (from curves in IO.lift(() => Curves(boundary))
                 from made in IO.lift(() => crossing.Match(
                     Some: across => (Surface: NurbsSurface.CreateNetworkSurface(
                         curves, across.UEnds.Start, across.UEnds.End, across.V, across.VEnds.Start, across.VEnds.End,
                         conditions.Tolerances.Absolute, interior.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle, out int error), Failure: (NetworkFailure)error),
                     None: () => (Surface: NurbsSurface.CreateNetworkSurface(
                         curves, continuity, conditions.Tolerances.Absolute, interior.IfNone(conditions.Tolerances.Absolute), conditions.Tolerances.Angle, out int error), Failure: (NetworkFailure)error)))
                 from surface in Products.Acquired(Products.Maybe(() => made.Surface))
                 from held in IO.lift(made.Failure switch {
                     NetworkFailure.None => surface.ToFin(Fault.Of(RhinoReason.Missing, nameof(NurbsSurface.CreateNetworkSurface))),
                     var failure => Fault.Of(RhinoReason.Declined, Seq<Finding>(new Finding.Code(failure))),
                 })
                 from brep in Products.Of(() => Brep.CreateFromSurface(held))
                 select new Shapes<Brep>(brep)).Bracket(),
            Fitted { Spans: var spans, Trim: var trim, Tangent: var tangent, PointSpacing: var spacing, Flexibility: var flexibility, Start: var start, FixedSides: var fixedSides } =>
                Products.Of(() => Brep.CreatePatch(
                        boundary, start.Map(static held => held.Surface).ValueUnsafe(), spans.U, spans.V, trim, tangent, spacing, flexibility,
                        start.Map(static held => held.Pull).IfNone(0d), [.. s_sides.Map(side => fixedSides.Exists(held => held == side))], conditions.Tolerances.Absolute))
                    .Map(static brep => new Shapes<Brep>(brep)),
            Variational variational =>
                (from curves in IO.lift(() => Curves(boundary))
                 from defaults in IO.lift(static () => new Brep.VariationalPatchSettings())
                 let settings = new Brep.VariationalPatchSettings {
                     Tolerance = conditions.Tolerances.Absolute,
                     AngleToleranceRadians = conditions.Tolerances.Angle,
                     InternalTolerance = variational.InternalTolerance.IfNone(defaults.InternalTolerance / defaults.Tolerance * conditions.Tolerances.Absolute),
                     CurvatureRelativeTolerance = variational.Curvature.Map(static held => held.Relative).IfNone(defaults.CurvatureRelativeTolerance),
                     CurvatureZeroTolerance = variational.Curvature.Map(static held => held.Zero).IfNone(defaults.CurvatureZeroTolerance),
                     DegreeU = variational.Degree.Map(static held => held.U).IfNone(defaults.DegreeU),
                     DegreeV = variational.Degree.Map(static held => held.V).IfNone(defaults.DegreeV),
                     SpanCountU = variational.Spans.Map(static held => held.U).IfNone(defaults.SpanCountU),
                     SpanCountV = variational.Spans.Map(static held => held.V).IfNone(defaults.SpanCountV),
                     Domain = variational.Domain.IfNone(defaults.Domain),
                     Stretching = variational.Energy.Map(static held => held.Stretching).IfNone(defaults.Stretching),
                     Bending = variational.Energy.Map(static held => held.Bending).IfNone(defaults.Bending),
                     RocBending = variational.Energy.Map(static held => held.RocBending).IfNone(defaults.RocBending),
                     UVRotation = variational.UVRotation.IfNone(defaults.UVRotation),
                     MaxRefinements = variational.MaxRefinements.IfNone(defaults.MaxRefinements),
                     InitialSurface = variational.Initial.ValueUnsafe() ?? defaults.InitialSurface,
                     PreserveEdges = variational.PreserveEdges.IfNone(defaults.PreserveEdges),
                 }
                 from environment in IO.env
                 from patched in IO.lift(() => (Patch: Brep.CreateVariationalPatch(
                     curves.Map((curve, index) => new Brep.CurveConstraint(curve, variational.EdgeContinuity.Find(index).IfNone(Continuity.C0_continuous))),
                     variational.Inner.Map(static inner => new Brep.CurveConstraint(inner.Curve, inner.Continuity)),
                     variational.Points.Map(static point => new Brep.PointConstraint(point)),
                     settings, variational.Threaded, environment.Token, conditions.Progress.ValueUnsafe(), out Brep.VariationalPatchResult result), Result: result))
                 from held in Products.Acquired(Products.Maybe(() => patched.Patch))
                 from made in IO.lift(environment.Token.IsCancellationRequested
                     ? Errors.Cancelled
                     : Conversions.Unreported(held.IsNone ? patched.Result.Error : null).Bind(_ => Conversions.Required(held)))
                 select new Shapes<Brep>(made) {
                     Findings = s_checks.Choose(check => Optional(check.Read(patched.Result)).Map(met => met switch { true => check.Met, false => check.Missed }))
                         + Conversions.Present(patched.Result.Warning).Map<Finding>(static warning => new Finding.Log(warning)).ToSeq(),
                 }).BracketFail(),
            Blend { Continuity: not (BlendContinuity.Position or BlendContinuity.Tangency or BlendContinuity.Curvature) } blend => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(Blend), blend.Continuity))),
            Blend { Spans: var spans, Continuity: var continuity, Center: var center } =>
                (from curves in IO.lift(() => Curves(boundary))
                 from profile in use(() => new SimpleArrayCurvePointer(curves))
                 from surfaces in use(static () => new SimpleArrayGeometryPointer())
                 from made in IO.lift(() => Native.Value<byte>(nameof(Blend), _ => {
                     rasm_rhino_multi_blend options = center switch {
                         BlendCenter.Automatic => new rasm_rhino_multi_blend { kind = rasm_rhino_multi_blend_center_kind.automatic },
                         BlendCenter.Position { Point: var point } => new rasm_rhino_multi_blend { kind = rasm_rhino_multi_blend_center_kind.center, center = point },
                         BlendCenter.Oriented { Point: var point, Normal: var normal } => new rasm_rhino_multi_blend {
                             kind = rasm_rhino_multi_blend_center_kind.center_and_normal, center = point, normal = normal,
                         },
                     } with { tolerance = conditions.Tolerances.Absolute, angle_tolerance = conditions.Tolerances.Angle, spans = spans, continuity = (int)continuity };
                     return ModelingNative.rasm_rhino_multi_blend_create((void*)profile.ConstPointer(), &options, (void*)surfaces.NonConstPointer());
                 }, [.. curves]))
                 from patches in Products.Acquired(Products.Many(surfaces.ToNonConstArray))
                 from faces in IO.lift(Products.Each(patches, static (piece, index) => piece switch {
                     Surface face => Fin.Succ(face),
                     var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
                 }))
                 from breps in Products.Transfer(faces.Map(static face => Products.Of(() => Brep.CreateFromSurface(face))))
                 select new Shapes<Brep>(breps)).Bracket(),
        };

    // --- [LOWERING]

    private static readonly Seq<IsoStatus> s_sides = [IsoStatus.West, IsoStatus.South, IsoStatus.East, IsoStatus.North];

    private static readonly Seq<(Func<Brep.VariationalPatchResult, bool?> Read, Finding Met, Finding Missed)> s_checks = [
        (static result => result.G0, new Finding.Smoothness.EdgeMet(Continuity.C0_continuous), new Finding.Smoothness.EdgeMissed(Continuity.C0_continuous)),
        (static result => result.G1, new Finding.Smoothness.EdgeMet(Continuity.G1_continuous), new Finding.Smoothness.EdgeMissed(Continuity.G1_continuous)),
        (static result => result.G2, new Finding.Smoothness.EdgeMet(Continuity.G2_continuous), new Finding.Smoothness.EdgeMissed(Continuity.G2_continuous)),
        (static result => result.G0Int, new Finding.Smoothness.InteriorMet(), new Finding.Smoothness.InteriorMissed()),
    ];

    private static Fin<Seq<Curve>> Curves(Seq<GeometryBase> boundary)
        => Products.Each(boundary, static (item, index) => item switch {
            Curve curve => Fin.Succ(curve),
            null => Fault.Of(RhinoReason.Mismatched, typeof(Curve), index),
            var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
        });
}
