using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SplitShapes<T>(params Seq<T> Values) : Shapes<T>(Values) where T : GeometryBase {
    [Description("The other side of a trim or refit, or what remains after extraction")]
    public Seq<T> CutAway { get; init; }
    public int Sections { get; init; }
    public Seq<Curve> Edges { get; init; }
    public Option<Curve> OnSurface { get; init; }
    public Option<Curve> Cut { get; init; }

    internal SplitShapes<T> BothSides() => this with { Values = Values + CutAway, CutAway = [] };

    public override Seq<GeometryBase> Geometry => [.. Values, .. CutAway, .. Edges, .. OnSurface.ToSeq(), .. Cut.ToSeq()];
}

[Description("Divides one shape by cutters, at places or into parts of its own. A curve or brep the cutters miss comes back as a copy")]
public closed record GeometrySplit : IOperation<GeometryBase, SplitShapes<GeometryBase>> {
    [Description("Returns every piece in Values")]
    public sealed record By(params Seq<Operand> Cutters) : GeometrySplit {
        public bool RaiseTolerance { get; init; }
        public MeshCutting Cutting { get; init; } = new();
    }

    [Description("Keeps one side in Values and returns the rest in CutAway. A plane keeps the negative side and points on it")]
    public sealed record Trim(params Seq<Operand> Cutters) : GeometrySplit {
        [Description("Close the openings a plane cuts through a solid")]
        public bool Cap { get; init; } = true;
    }

    public sealed record Projected(IterableNE<GeometryBase> Cutters, Vector3d Normal) : GeometrySplit {
        public bool PlanView { get; init; }
    }

    [Description("Cuts a solid by closed curves swept along a direction, or by one open curve with a trim")]
    public sealed record ByWire(IterableNE<Curve> Curves, Vector3d Direction) : GeometrySplit {
        [Description("How far the curves are swept, or through the whole solid")]
        public Option<double> Depth { get; init; }
        public bool BothSides { get; init; }
        [Description("Second direction that closes the sheet of an open curve into a cutter")]
        public Option<(Vector3d Direction, Option<double> Depth, bool BothSides)> ClosingSweep { get; init; }
        public bool SplitKinkyFaces { get; init; }
    }

    public sealed record AtStations(Spacing Spacing) : GeometrySplit;

    public sealed record Beziers : GeometrySplit { public Option<double> CubicAccuracy { get; init; } }

    public sealed record At(SurfaceDirection Direction, double Parameter) : GeometrySplit;

    public sealed record Refit(Curve Cutter) : GeometrySplit {
        public Vector3d Projection { get; init; }
        public Seq<double> Knots { get; init; }
        [Range(0, int.MaxValue)] public int AddedKnots { get; init; }
        public bool PerSpan { get; init; }
        public RefitTrimSectionMode Sections { get; init; } = RefitTrimSectionMode.NoSections;
        public int CrossSpans { get; init; }
        public bool MeetCurve { get; init; }
        public Option<Point3d> Kept { get; init; }
        public bool OutputSurface { get; init; } = true;
        public bool OutputCurve { get; init; } = true;
    }

    public sealed record IntoFaces : GeometrySplit { public bool Meshes { get; init; } }

    public sealed record AtTangents : GeometrySplit {
        public bool Meshes { get; init; }
        public Option<double> Angle { get; init; }
    }

    public sealed record AtEdges(Seq<int> Edges) : GeometrySplit;

    public sealed record BySelf : GeometrySplit { public MeshCutting Cutting { get; init; } = new(); }

    public sealed record Partitioned(int Vertices, int Faces) : GeometrySplit;

    public sealed record Batched(int Maximum) : GeometrySplit {
        public bool Sum { get; init; }
        public bool Triangles { get; init; }
    }

    public sealed record ExtractNonManifoldEdges : GeometrySplit { public bool HangingOnly { get; init; } }

    public sealed record ExtractFaces(Seq<int> Indices) : GeometrySplit;

    public static GeometrySplit Segments { get; } = new Segmented();
    public static GeometrySplit Regions { get; } = new Enclosed();
    public static GeometrySplit Disjoint { get; } = new Separated();
    public static GeometrySplit ExtractDuplicateFaces { get; } = new Duplicates();
    public static GeometrySplit NonManifoldEdges { get; } = new Along(nameof(NonManifoldEdges), static (mesh, options) =>
        mesh.SplitNon2Manifolds(options.TextLog, options.CancellationToken, options.ProgressReporter));
    public static GeometrySplit UnweldedEdges { get; } = new Along(nameof(UnweldedEdges), static (mesh, _) => mesh.ExplodeAtUnweldedEdges());

    private sealed record Segmented : GeometrySplit { public override string ToString() => nameof(Segments); }
    private sealed record Enclosed : GeometrySplit { public override string ToString() => nameof(Regions); }
    private sealed record Separated : GeometrySplit { public override string ToString() => nameof(Disjoint); }
    private sealed record Duplicates : GeometrySplit { public override string ToString() => nameof(ExtractDuplicateFaces); }
    private sealed record Along(string Name, Func<Mesh, MeshSplitOptions, Mesh[]?> Parts) : GeometrySplit { public override string ToString() => Name; }

    // --- [RUNS]

    public IO<SplitShapes<GeometryBase>> Run(Conditions conditions, GeometryBase subject) => Run<GeometryBase>(conditions, subject);

    public IO<SplitShapes<T>> Run<T>(Conditions conditions, GeometryBase subject) where T : GeometryBase {
        Seq<GeometryBase> guides = this switch {
            By settings => settings.Cutters.Bind(static cutter => cutter.Geometry).Strict(),
            Trim trim => trim.Cutters.Bind(static cutter => cutter.Geometry).Strict(),
            Projected projected => [.. projected.Cutters],
            ByWire wire => [.. wire.Curves],
            Refit refit => [refit.Cutter],
            AtStations or Segmented or Beziers or At or Enclosed or Separated or IntoFaces or AtTangents or AtEdges or BySelf or Along
                or Partitioned or Batched or ExtractNonManifoldEdges or Duplicates or ExtractFaces => [],
        };
        return subject switch {
            Curve curve => Typed(Calls.OnGeometry([curve, .. guides], OnCurve(curve))),
            Surface surface when this is At or Refit => Typed(Calls.OnGeometry([surface, .. guides], OnSurface(surface))),
            Mesh mesh => Typed(OnMesh(conditions, mesh)),
            PointCloud cloud when this is By { RaiseTolerance: false, Cutting.Unchanged: true, Cutters: [{ Value: Plane plane }] } =>
                Typed(OnCloud(cloud, plane).Map(static pieces => pieces.BothSides())),
            PointCloud cloud when this is Trim { Cutters: [{ Value: Plane plane }] } => Typed(OnCloud(cloud, plane)),
            Brep or Surface or SubD => Typed(Calls.OnGeometry([subject, .. guides], BrepConversion.Scoped(subject).Bind(brep => OnBrep(conditions, brep)).Bracket())),
            _ => Unsupported<SplitShapes<T>>(subject),
        };

        // --- [CURVES]

        IO<SplitShapes<Curve>> OnCurve(Curve curve)
            => (this switch {
                AtStations { Spacing: var spacing } => IO.lift(() => spacing.On(conditions.Tolerances, curve)).Bind(stations => Calls.Many(() => curve.Split(stations))),
                By { RaiseTolerance: false, Cutting.Unchanged: true, Cutters: var cutters } =>
                    (from crossed in Scopes.Acquired(Scopes.Transfer(cutters.Map(cutter => new Crossing(cutter).Run(conditions, curve))))
                     let stations = crossed.Bind(static found => found.Contacts).Bind(static found => found.Span.ToSeq()).Bind(static span => Seq(span.T0, span.T1)).Distinct().Strict()
                     from pieces in stations.IsEmpty ? Calls.Copied(curve).Map(static whole => Seq(whole)) : Calls.Many(() => curve.Split(stations))
                     select pieces).Bracket(),
                Segmented => Calls.Many(curve.DuplicateSegments),
                Beziers { CubicAccuracy: var accuracy } =>
                    Scopes.Acquired(Calls.Many(() => accuracy.Match(
                            Some: tolerance => BezierCurve.CreateCubicBeziers(curve, tolerance, conditions.Tolerances.Angle),
                            None: () => BezierCurve.CreateBeziers(curve))))
                        .Bind(beziers => Calls.Many<Curve>(() => beziers.Map(static bezier => bezier.ToNurbsCurve())))
                        .Bracket(),
                _ => Unsupported<Seq<Curve>>(curve),
            }).Map(static pieces => new SplitShapes<Curve>(pieces));

        // --- [SURFACES]

        IO<SplitShapes<Surface>> OnSurface(Surface surface)
            => this switch {
                At { Direction.Index: var direction, Parameter: var parameter } =>
                    from at in IO.lift(() => Conversions.Within(surface.Domain(direction), parameter))
                    from pieces in Calls.Many(() => surface.Split(direction, at))
                    select new SplitShapes<Surface>(pieces),
                Refit { OutputSurface: false, OutputCurve: false } refit => IO.fail<SplitShapes<Surface>>(Fault.Of(RhinoReason.OutOfRange, refit)),
                Refit { Knots.IsEmpty: false, AddedKnots: > 0 } refit => IO.fail<SplitShapes<Surface>>(Fault.Of(RhinoReason.Unsupported, (refit.Knots, refit.AddedKnots))),
                Refit refit => Divided(conditions.Tolerances.Absolute, surface, refit),
                _ => Unsupported<SplitShapes<Surface>>(surface),
            };

        static IO<SplitShapes<T>> Typed<TPiece>(IO<SplitShapes<TPiece>> pieces) where TPiece : GeometryBase
            => Scopes.Transfer(pieces, made => made is SplitShapes<T> same ? IO.pure(same) : IO.lift(
                from kept in Shapes<T>.Typed([.. made.Values])
                from away in Shapes<T>.Typed([.. made.CutAway])
                select new SplitShapes<T>(kept) {
                    CutAway = away, Sections = made.Sections, Edges = made.Edges, OnSurface = made.OnSurface, Cut = made.Cut,
                    Sources = made.Sources, Findings = made.Findings, Refused = made.Refused,
                }));
    }

    private IO<T> Unsupported<T>(GeometryBase subject)
        => Calls.OnGeometry([subject], IO.lift(() => Fin.Fail<T>(Fault.Of(RhinoReason.Unsupported, (this, subject.ObjectType)))));

    private static IO<SplitShapes<Surface>> Divided(double tolerance, Surface surface, Refit refit)
        => (from lists in Scopes.Captured(static () => (Lower: new List<Surface>(), Upper: new List<Surface>(), Edges: new List<Curve>()),
                static rows => [.. rows.Lower, .. rows.Upper, .. rows.Edges])
            from result in Scopes.Captured(() => {
                int sections = 0;
                double deviation = 0d;
                Curve? onSurface = null;
                Curve? cut = null;
                RefitTrimKnotMode mode = (refit.Knots.IsEmpty, refit.AddedKnots, refit.PerSpan) switch {
                    (false, _, _) => RefitTrimKnotMode.Custom,
                    (_, <= 0, _) => RefitTrimKnotMode.None,
                    (_, _, true) => RefitTrimKnotMode.UniformPerSpan,
                    _ => RefitTrimKnotMode.UniformEntireSurface,
                };
                bool accepted = surface.RefitSimplySplitSurface(
                    refit.Cutter, refit.Projection, tolerance, mode, refit.AddedKnots, refit.Knots, refit.Sections, refit.CrossSpans, refit.MeetCurve,
                    refit.Kept.IsSome, Conversions.Unset(refit.Kept), refit.OutputSurface, refit.OutputCurve,
                    ref sections, lists.Lower, lists.Upper, lists.Edges, ref deviation, ref onSurface, ref cut);
                return (Accepted: accepted, Sections: sections, Deviation: Conversions.Present(deviation), OnSurface: onSurface, Cut: cut);
            }, static answer => [answer.OnSurface, answer.Cut])
            from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, refit))
            from lower in Calls.Many(() => lists.Lower, minimum: 0)
            from upper in Calls.Many(() => lists.Upper, minimum: 0)
            from edges in Calls.Many(() => lists.Edges, minimum: 0)
            from onSurface in Calls.Maybe(() => result.OnSurface)
            from cut in Calls.Maybe(() => result.Cut)
            select new SplitShapes<Surface>(lower) {
                Sections = result.Sections,
                CutAway = upper,
                Edges = edges,
                OnSurface = onSurface,
                Cut = cut,
                Findings = result.Deviation.Map(static Finding (deviation) => new Finding.Deviation(deviation)).ToSeq(),
            }).BracketFail();

    // --- [POINT CLOUDS]

    private static IO<SplitShapes<PointCloud>> OnCloud(PointCloud cloud, Plane plane)
        => Operations.Abandonable(Seq(cloud), held => IO.lift(Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)).Bind(_ =>
            Shapes<PointCloud>.Accepted(() => (held[0].Split(plane, out PointCloud? above, out PointCloud? below), [above, below]), plane)
                .Map(static parts => new SplitShapes<PointCloud>(parts[1]) { CutAway = [parts[0]] })
            | @catch(static error => error.Only(RhinoReason.Missing, RhinoReason.Declined), _ => held[0].AsReadOnlyListOfPoints()
                .Select(point => plane.DistanceTo(point) > 0d).Distinct().Take(2).ToArray() switch {
                    [] => IO.pure(new SplitShapes<PointCloud>()),
                    [true] => Calls.Copied(held[0]).Map(static copy => new SplitShapes<PointCloud>() { CutAway = [copy] }),
                    [false] => Calls.Copied(held[0]).Map(static copy => new SplitShapes<PointCloud>(copy)),
                    _ => IO.fail<SplitShapes<PointCloud>>(Fault.Of(RhinoReason.Declined, plane)),
                })));

    // --- [BREPS]

    private IO<SplitShapes<Brep>> OnBrep(Conditions conditions, Brep brep)
        => this switch {
            By { Cutting.Unchanged: false } => IO.fail<SplitShapes<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(By.Cutting), brep.ObjectType))),
            By { Cutters: [{ Value: Plane plane }], RaiseTolerance: false } =>
                Trimmed(brep, new Trim(plane), conditions.Tolerances.Absolute).Map(static pieces => pieces.BothSides()),
            By settings => Operand.Resolved(settings.Cutters).Bind(cutters => Cut(conditions.Tolerances.Absolute, brep, settings, cutters)).Bracket(),
            Trim trim => Trimmed(brep, trim, conditions.Tolerances.Absolute),
            Projected view => Divided(brep, toSeq(view.Cutters).Count, () => brep.Split(view.Cutters, view.Normal, view.PlanView, conditions.Tolerances.Absolute)),
            ByWire wire => (
                from closed in IO.lift(() => Calls.Each(toSeq(wire.Curves), (curve, index) =>
                    Fault.Unless(wire.ClosingSweep.IsSome ? index is 0 : curve.IsClosed, RhinoReason.Mismatched, (nameof(ByWire.ClosingSweep), curve.IsClosed), index)))
                from cut in Scopes.Captured(() => wire.ClosingSweep.Match(
                    Some: trim => (
                        Accepted: brep.WireCut(toSeq(wire.Curves)[0], wire.Direction, trim.Direction, Conversions.Unset(wire.Depth), Conversions.Unset(trim.Depth), wire.BothSides, trim.BothSides,
                            conditions.Tolerances.Absolute, wire.SplitKinkyFaces, out Brep[] kept, out Brep[] away),
                        Kept: kept, Away: away),
                    None: () => (
                        Accepted: brep.WireCut(wire.Curves, wire.Direction, Conversions.Unset(wire.Depth), wire.BothSides,
                            conditions.Tolerances.Absolute, wire.SplitKinkyFaces, out Brep[] kept, out Brep[] away),
                        Kept: kept, Away: away)), static made => [.. made.Kept ?? [], .. made.Away ?? []])
                from accepted in IO.lift(Fault.Unless(cut.Accepted, RhinoReason.Declined, wire))
                from kept in Calls.Many(() => cut.Kept, minimum: 0)
                from away in Calls.Many(() => cut.Away, minimum: 0)
                select new SplitShapes<Brep>(kept) { CutAway = away }).BracketFail(),
            Separated => Shells(brep),
            Enclosed =>
                from regions in IO.lift(() => toSeq(brep.GetRegions()).Filter(static region => region.IsFinite).Strict())
                from pieces in Scopes.Transfer(regions.Map(static region => Calls.Of(region.BoundaryBrep)).Strict())
                select new SplitShapes<Brep>(pieces) {
                    Sources = regions.Map(static region => toSeq(region.GetFaceSides().Select(static side => side.Face.FaceIndex).Distinct())).Strict(),
                },
            IntoFaces { Meshes: var meshes } =>
                from pieces in Scopes.Transfer(toSeq(brep.Faces).Map(face => Calls.Of(() => face.DuplicateFace(meshes))))
                select new SplitShapes<Brep>(pieces) { Sources = pieces.Map(static (_, index) => Seq(index)).Strict() },
            AtTangents { Angle: var angle, Meshes: var meshes } =>
                Divided(brep, 0, () => brep.GetTangentConnectedComponents(angle.IfNone(conditions.Tolerances.Angle), includeMeshes: meshes)),
            AtEdges { Edges: var edges } => IO.lift(() => brep.Within(ComponentIndexType.BrepEdge, edges)).Bind(held => Divided(brep, held.Count, () => brep.UnjoinEdges(held))),
            _ => Unsupported<SplitShapes<Brep>>(brep),
        };

    private static IO<SplitShapes<Brep>> Cut(double tolerance, Brep brep, By settings, Seq<GeometryBase> cutters)
        => cutters switch {
            [] => IO.fail<SplitShapes<Brep>>(Fault.Of(RhinoReason.Missing, nameof(By.Cutters))),
            [_, _, ..] when settings.RaiseTolerance => IO.fail<SplitShapes<Brep>>(Fault.Of(RhinoReason.Unsupported, nameof(By.RaiseTolerance))),
            _ when !settings.RaiseTolerance && cutters.ForAll(static shape => shape is Curve) => Divided(brep, cutters.Count, () => brep.Split(cutters.OfType<Curve>(), tolerance)),
            _ when cutters.Exists(static shape => shape is Curve) => IO.fail<SplitShapes<Brep>>(Fault.Of(RhinoReason.Unsupported, settings)),
            _ => cutters.MapM(BrepConversion.Scoped).Bind(tools => tools switch {
                [var cutter] => (
                    from split in Scopes.Captured(Calls.Many(() => (brep.Split(cutter, tolerance, out bool raised), raised), minimum: 0), static made => made.Values.AsEnumerable())
                    let findings = Conversions.Present<Finding>(split.Out, new Finding.ToleranceRaised(2d * tolerance, [0])).ToSeq()
                    from accepted in IO.lift(Fault.Unless(settings.RaiseTolerance || !split.Out, RhinoReason.Declined, findings))
                    from pieces in split.Values.IsEmpty ? Undivided(brep, 1) : IO.pure(new SplitShapes<Brep>(split.Values) { Findings = findings })
                    select pieces).BracketFail(),
                _ => Divided(brep, tools.Count, () => brep.Split(tools, tolerance)),
            }),
        };

    private static IO<SplitShapes<Brep>> Trimmed(Brep brep, Trim trim, double tolerance) {
        Seq<Operand> cutters = trim.Cutters.Bind(static cutter => cutter.Value is Seq<GeometryBase> group
            ? group.Map(static Operand (shape) => shape) : Seq(cutter)).Strict();
        return cutters.IsEmpty ? IO.fail<SplitShapes<Brep>>(Fault.Of(RhinoReason.Missing, nameof(Trim.Cutters)))
            : Shapes.Successive((Kept: Seq(brep), Away: Seq<Brep>()), cutters, (held, cutter) =>
                Scopes.Captured(Halves(held.Kept, cutter).Bracket(), static parts => parts[1].AsEnumerable())
                    .Map(parts => (Kept: parts[0], Away: held.Away + parts[1])), static prior => prior.Kept.AsEnumerable())
                .Map(static held => new SplitShapes<Brep>(held.Kept) { CutAway = held.Away });

        IO<Seq<Seq<Brep>>> Halves(Seq<Brep> kept, Operand cutter)
            => cutter.Value is Plane plane
                ? Both(kept, plane, new Plane(plane.Origin, plane.YAxis, plane.XAxis), (piece, side) => {
                    IO<Seq<Brep>> half = Calls.Many(() => piece.Trim(side, tolerance), minimum: 0);
                    return trim.Cap && piece.IsSolid ? BrepEdit.Outward(half, tolerance, requireSolid: true) : half;
                })
                : from resolved in Operand.Resolved([cutter])
                  from solid in BrepConversion.Scoped(resolved[0])
                  from flipped in Scopes.Acquired(Calls.Copied(solid, static copy => copy.Flip()))
                  from halves in Both(kept, solid, flipped, (piece, side) => Calls.Many(() => piece.Trim(side, tolerance), minimum: 0))
                  select halves;

        static IO<Seq<Seq<Brep>>> Both<T>(Seq<Brep> kept, T first, T second, Func<Brep, T, IO<Seq<Brep>>> cut)
            => Scopes.Transfer(Seq(first, second).Map(side => Scopes.Transfer(kept.Map(piece => cut(piece, side))).Map(static pieces => pieces.Flatten().Strict())));
    }

    private static IO<SplitShapes<Brep>> Divided(Brep brep, int cutters, Func<Brep[]?> cut, [CallerArgumentExpression(nameof(cut))] string expression = "")
        => Calls.Many(cut, minimum: 0, expression).Bind(pieces => pieces.IsEmpty ? Undivided(brep, cutters) : IO.pure(new SplitShapes<Brep>(pieces)));

    private static IO<SplitShapes<Brep>> Undivided(Brep brep, int cutters)
        => Calls.Copied(brep).Map(whole => new SplitShapes<Brep>(whole) { Findings = cutters is 0 ? [] : [new Finding.Unused(toSeq(Range(0, cutters)))] });

    internal static IO<SplitShapes<Brep>> Shells(Brep brep)
        => Shapes<Brep>.Mapped(() => (Brep.SplitDisjointPieces(brep, out List<int[]> map), map)).Bind(parts => parts.Values.IsEmpty
            ? Scopes.Transfer(Calls.Of(brep.DuplicateBrep), BrepEdit.Outward).Map(whole => new SplitShapes<Brep>(whole) { Sources = [toSeq(Range(0, brep.Faces.Count))] })
            : IO.pure(new SplitShapes<Brep>(parts.Values) { Sources = parts.Sources }));

    // --- [MESHES]

    private IO<SplitShapes<Mesh>> OnMesh(Conditions conditions, Mesh mesh) {
        return this switch {
            By { RaiseTolerance: true } or By { Cutters: [{ Value: Plane }], Cutting.Unchanged: false } =>
                Unsupported<SplitShapes<Mesh>>(mesh),
            By { Cutters: [{ Value: Plane }] } => Held([]),
            By settings => Operand.Resolved(settings.Cutters).Bind(guides => guides is [PolylineCurve, ..] && guides.ForAll(static guide => guide is PolylineCurve)
                ? Held(guides)
                : guides.MapM(guide => Crossing.Meshed(conditions, guide)).Bind(meshes => Held([.. meshes]))).Bracket(),
            Trim or Projected or ByWire or AtStations or Beziers or At or Refit or IntoFaces or AtTangents or AtEdges or BySelf or Partitioned or Batched
                or ExtractNonManifoldEdges or ExtractFaces or Segmented or Enclosed or Separated or Duplicates or Along => Held([]),
        };

        IO<SplitShapes<Mesh>> Held(Seq<GeometryBase> guides)
            => cancelToken.Bind(token => Operations.Abandonable(Seq<GeometryBase>(mesh) + guides, held =>
                IO.lift(Conversions.Cast<Mesh>(held[0])).Bind(source => Cut(conditions.Until(token), source, held.Tail))));
    }

    private IO<SplitShapes<Mesh>> Cut(Conditions conditions, Mesh mesh, Seq<GeometryBase> cutters) {
        IO<SplitShapes<Mesh>> Split(MeshCutting cutting, Func<MeshSplitOptions, Mesh[]?> cut)
            => cutting.Options(conditions, static () => new MeshSplitOptions()).Bind(options =>
                (from answer in Scopes.Captured(() => cut(options) ?? [], static rows => rows)
                 from complete in options.CancellationToken.Active
                 from pieces in Calls.Many(() => answer, minimum: 0)
                 select new SplitShapes<Mesh>(pieces) { Findings = MeshCutting.Diagnostics(options) }).BracketFail()).Bracket();

        static IO<SplitShapes<Mesh>> Pieces(Func<Mesh[]?> cut, [CallerArgumentExpression(nameof(cut))] string expression = "")
            => Calls.Many(() => cut() ?? [], minimum: 0, expression).Map(static pieces => new SplitShapes<Mesh>(pieces));

        static IO<SplitShapes<Mesh>> Divided(SplitShapes<Mesh> pieces) => pieces.Values.Count is 1 ? IO.lift(pieces.Dispose).Map(static _ => new SplitShapes<Mesh>()) : IO.pure(pieces);

        IO<SplitShapes<Mesh>> Extract(Func<Mesh, IO<Option<Mesh>>> take)
            => Scopes.Transfer(Calls.Copied(mesh), copy => take(copy).Map(taken => new SplitShapes<Mesh>(taken.ToSeq()) { CutAway = [copy] }));

        return this switch {
            By { Cutters: [{ Value: Plane { IsValid: false } plane }] } => IO.fail<SplitShapes<Mesh>>(Fault.Of(RhinoReason.Invalid, plane)),
            By { Cutters: [{ Value: Plane plane }] } => Pieces(() => mesh.Split(plane)),
            By { Cutting.Unchanged: true } when cutters is [PolylineCurve, ..] => Split(new(), options => mesh.SplitWithProjectedPolylines(
                cutters.OfType<PolylineCurve>(), conditions.Tolerances.Absolute, options.TextLog, options.CancellationToken, options.ProgressReporter)),
            By settings when cutters.ForAll(static cutter => cutter is Mesh) => Split(settings.Cutting, options => mesh.Split(cutters.OfType<Mesh>(), options)),
            BySelf cut => Split(cut.Cutting, mesh.SelfSplit),
            Along along => Split(new(), options => along.Parts(mesh, options)).Bind(Divided),
            Separated => Split(new(), _ => mesh.SplitDisjointPieces()).Bind(Divided),
            Partitioned { Vertices: <= 0 } or Partitioned { Faces: <= 0 } => IO.fail<SplitShapes<Mesh>>(Fault.Of(RhinoReason.OutOfRange, this)),
            Partitioned part => Pieces(() => Mesh.PartitionMesh(mesh, part.Vertices, part.Faces)),
            Batched { Maximum: <= 0 } batch => IO.fail<SplitShapes<Mesh>>(Fault.Of(RhinoReason.OutOfRange, batch.Maximum)),
            Batched batch => Pieces(() => Mesh.SplitMesh(mesh, batch.Maximum, batch.Sum, batch.Triangles)),
            ExtractNonManifoldEdges edges => Extract(copy => Calls.Maybe(() => copy.ExtractNonManifoldEdges(edges.HangingOnly))),
            Duplicates => Extract(static copy => Calls.Maybe(copy.Faces.ExtractDuplicateFaces)),
            ExtractFaces faces => Extract(copy => IO.lift(() => copy.Within(ComponentIndexType.MeshFace, faces.Indices))
                .Bind(held => Calls.Maybe(() => copy.Faces.ExtractFaces(held.Distinct())))),
            _ => Unsupported<SplitShapes<Mesh>>(mesh),
        };
    }
}
