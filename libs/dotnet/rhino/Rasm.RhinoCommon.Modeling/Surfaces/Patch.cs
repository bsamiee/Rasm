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
}

public closed record Patch : IOperation<Seq<GeometryBase>, Shapes<Brep>> {
    public abstract IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary);

    private static Fin<Seq<Curve>> Curves(Seq<GeometryBase> boundary)
        => Products.Each(boundary, static (item, index) => item switch {
            Curve curve => Fin.Succ(curve),
            null => Fault.Of(RhinoReason.Mismatched, typeof(Curve), index),
            var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
        });

    public sealed record Planar : Patch {
        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
            => IO.lift(() => Curves(boundary))
                .Bind(curves => Products.Many(() => (Brep.CreatePlanarBrepsWithIndexMap(curves, conditions.Tolerances.Absolute, out int[][] sources), sources)))
                .Map(static made => new Shapes<Brep>(made.Values) { Sources = toSeq(made.Out).Map(static row => toSeq(row)) });
    }

    public sealed record Edges : Patch {
        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
            => IO.lift(() => Curves(boundary))
                .Bind(curves => curves.Count switch {
                    >= 2 and <= 4 => Products.Of(() => Brep.CreateEdgeSurface(curves)).Map(static brep => new Shapes<Brep>(brep)),
                    var count => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Edges), count))),
                });
    }

    public sealed record Network : Patch {
        public NetworkContinuity Continuity { get; init; } = NetworkContinuity.Curvature;
        public Option<NetworkCrossing> Crossing { get; init; }
        public Option<double> Interior { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
            => (from curves in IO.lift(() => Curves(boundary))
                let interior = Interior.IfNone(conditions.Tolerances.Absolute)
                from made in IO.lift(() => Crossing.Match(
                    Some: crossing => (Surface: NurbsSurface.CreateNetworkSurface(
                        curves, crossing.UEnds.Start, crossing.UEnds.End, crossing.V, crossing.VEnds.Start, crossing.VEnds.End,
                        conditions.Tolerances.Absolute, interior, conditions.Tolerances.Angle, out int error), Failure: (NetworkFailure)error),
                    None: () => (Surface: NurbsSurface.CreateNetworkSurface(
                        curves, Continuity, conditions.Tolerances.Absolute, interior, conditions.Tolerances.Angle, out int error), Failure: (NetworkFailure)error)))
                from surface in Products.Acquired(Products.Maybe(() => made.Surface))
                from held in IO.lift(made.Failure switch {
                    NetworkFailure.None => surface.ToFin(Fault.Of(RhinoReason.Missing, nameof(NurbsSurface.CreateNetworkSurface))),
                    var failure => Fault.Of(RhinoReason.Declined, failure),
                })
                from brep in Products.Of(() => Brep.CreateFromSurface(held))
                select new Shapes<Brep>(brep)).Bracket();
    }

    public sealed record Fitted : Patch {
        private static readonly Seq<IsoStatus> s_sides = [IsoStatus.West, IsoStatus.South, IsoStatus.East, IsoStatus.North];

        public (int U, int V) Spans { get; init; } = (10, 10);
        public bool Trim { get; init; } = true;
        public bool Tangent { get; init; }
        public double PointSpacing { get; init; } = 1d;
        public double Flexibility { get; init; } = 1d;
        public Option<(Surface Surface, double Pull)> Start { get; init; }
        public Seq<IsoStatus> FixedSides { get; init; }

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
            => Products.Of(() => Brep.CreatePatch(
                    boundary, Start.Map(static start => start.Surface).ValueUnsafe(), Spans.U, Spans.V, Trim, Tangent, PointSpacing, Flexibility,
                    Start.Map(static start => start.Pull).IfNone(0d), [.. s_sides.Map(side => FixedSides.Exists(held => held == side))], conditions.Tolerances.Absolute))
                .Map(static brep => new Shapes<Brep>(brep));
    }

    public sealed record Variational : Patch {
        private static readonly Seq<(Func<Brep.VariationalPatchResult, bool?> Read, Continuity Kind, bool Interior)> s_checks = [
            (static result => result.G0, Continuity.G0_continuous, false),
            (static result => result.G1, Continuity.G1_continuous, false),
            (static result => result.G2, Continuity.G2_continuous, false),
            (static result => result.G0Int, Continuity.G0_continuous, true),
        ];

        public new Map<int, Continuity> Edges { get; init; }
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

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
            => from curves in IO.lift(() => Curves(boundary))
               from settings in IO.lift(() => new Brep.VariationalPatchSettings { Tolerance = conditions.Tolerances.Absolute, AngleToleranceRadians = conditions.Tolerances.Angle })
               from shaped in IO.lift(() => Seq(
                   Domain.Iter(value => settings.Domain = value),
                   MaxRefinements.Iter(value => settings.MaxRefinements = value),
                   Degree.Iter(value => (settings.DegreeU, settings.DegreeV) = value),
                   Spans.Iter(value => (settings.SpanCountU, settings.SpanCountV) = value),
                   Energy.Iter(value => (settings.Stretching, settings.Bending, settings.RocBending) = value),
                   UVRotation.Iter(value => settings.UVRotation = value),
                   Curvature.Iter(value => (settings.CurvatureRelativeTolerance, settings.CurvatureZeroTolerance) = value),
                   InternalTolerance.Iter(value => settings.InternalTolerance = value),
                   Initial.Iter(value => settings.InitialSurface = value),
                   PreserveEdges.Iter(value => settings.PreserveEdges = value)))
               from environment in IO.env
               from patched in IO.lift(() => (Patch: Brep.CreateVariationalPatch(
                   curves.Map((curve, index) => new Brep.CurveConstraint(curve, Edges.Find(index).IfNone(Continuity.C0_continuous))),
                   Inner.Map(static inner => new Brep.CurveConstraint(inner.Curve, inner.Continuity)),
                   Points.Map(static point => new Brep.PointConstraint(point)),
                   settings, Threaded, environment.Token, conditions.Progress.ValueUnsafe(), out Brep.VariationalPatchResult result), Result: result))
               from held in Products.Maybe(() => patched.Patch)
               from patch in IO.lift(environment.Token.IsCancellationRequested
                   ? Fin.Fail<Brep>(Errors.Cancelled)
                   : Conversions.Unreported(held.IsNone ? patched.Result.Error : null).Bind(_ => Conversions.Required(held)))
               let checks = s_checks.Choose(check => Optional(check.Read(patched.Result)).Map(met => (check.Kind, check.Interior, Met: met)))
               select new Shapes<Brep>(patch) {
                   Findings = Seq(
                       Conversions.Present(!checks.IsEmpty, checks).Map<Finding>(static held => new Finding.Smoothness(held)),
                       Conversions.Present(patched.Result.Warning).Map<Finding>(static warning => new Finding.Log(warning))).Somes(),
               };
    }

    public sealed record Blend : Patch {
        public int Spans { get; init; } = 1;
        public BlendContinuity Continuity { get; init; } = BlendContinuity.Tangency;
        public BlendCenter Center { get; init; } = new BlendCenter.Automatic();

        public override unsafe IO<Shapes<Brep>> Run(Conditions conditions, Seq<GeometryBase> boundary)
            => Continuity switch {
                BlendContinuity.G3 or BlendContinuity.G4 => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(Blend), Continuity))),
                _ => (from curves in IO.lift(() => Curves(boundary))
                      from profile in use(() => new SimpleArrayCurvePointer(curves))
                      from surfaces in use(static () => new SimpleArrayGeometryPointer())
                      from made in IO.lift(() => Native.Value<byte>(nameof(Blend), _ => {
                          rasm_rhino_multi_blend options = Center switch {
                              BlendCenter.Automatic => new rasm_rhino_multi_blend { kind = rasm_rhino_multi_blend_center_kind.automatic },
                              BlendCenter.Position { Point: var point } => new rasm_rhino_multi_blend { kind = rasm_rhino_multi_blend_center_kind.center, center = point },
                              BlendCenter.Oriented { Point: var point, Normal: var normal } => new rasm_rhino_multi_blend {
                                  kind = rasm_rhino_multi_blend_center_kind.center_and_normal, center = point, normal = normal,
                              },
                          } with { tolerance = conditions.Tolerances.Absolute, spans = Spans, continuity = (int)Continuity };
                          return ModelingNative.rasm_rhino_multi_blend_create((void*)profile.ConstPointer(), &options, (void*)surfaces.NonConstPointer());
                      }, [.. curves]))
                      from patches in Products.Acquired(Products.Many<GeometryBase>(() => surfaces.ToNonConstArray()))
                      from faces in IO.lift(Products.Each(patches, static (patch, index) => patch switch {
                          Surface face => Fin.Succ(face),
                          var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
                      }))
                      from breps in Products.Transfer(faces.Map(static face => Products.Of(() => Brep.CreateFromSurface(face))))
                      select new Shapes<Brep>(breps)).Bracket(),
            };
    }
}
