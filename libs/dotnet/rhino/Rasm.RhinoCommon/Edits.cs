using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class;

public sealed record Stage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Step {

    // --- [STEPS]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => Products.Accepted(() => call(target), member, line).Map(_ => target), member, line);

    public static Step<T> Then<T>(Func<T, T?> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => Products.Of(() => call(target), member, line), member, line);

    public static Step<T> Derived<T>(Func<T, IO<T>> run, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class => new(run, (member, line));

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => IO.lift(() => call(target) switch { var count => Fault.Unless(accepts(count), RhinoReason.Declined, count).Map(_ => target) }), member, line);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase
        => Derived<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, (member, line))).Map(_ => target)), member, line);

    // --- [COMPONENTS]

    extension(GeometryBase geometry) {
        public Fin<Seq<ComponentIndex>> Within(Seq<ComponentIndex> components)
            => Products.Each(components, (component, at) => Holds(geometry, component).Match(
                Some: held => held
                    ? Fin.Succ(component)
                    : Fault.Of(RhinoReason.OutOfRange, (Component: component, Geometry: geometry.ObjectType), at),
                None: () => Fault.Of(RhinoReason.Mismatched, (Component: component.ComponentIndexType, Geometry: geometry.ObjectType), at)));

        public Fin<Seq<int>> Within(ComponentIndexType kind, Seq<int> indices)
            => geometry.Within(indices.Map(index => new ComponentIndex(kind, index))).Map(static held => held.Map(static component => component.Index));
    }

    private static Option<bool> Holds(GeometryBase geometry, ComponentIndex component)
        => component.ComponentIndexType switch {
            ComponentIndexType.BrepVertex => Counted<Brep>(geometry, component.Index, static brep => brep.Vertices.Count),
            ComponentIndexType.BrepEdge => Counted<Brep>(geometry, component.Index, static brep => brep.Edges.Count),
            ComponentIndexType.BrepFace => Counted<Brep>(geometry, component.Index, static brep => brep.Faces.Count),
            ComponentIndexType.BrepTrim => Counted<Brep>(geometry, component.Index, static brep => brep.Trims.Count),
            ComponentIndexType.BrepLoop => Counted<Brep>(geometry, component.Index, static brep => brep.Loops.Count),
            ComponentIndexType.MeshVertex => Counted<Mesh>(geometry, component.Index, static mesh => mesh.Vertices.Count),
            ComponentIndexType.MeshTopologyVertex => Counted<Mesh>(geometry, component.Index, static mesh => mesh.TopologyVertices.Count),
            ComponentIndexType.MeshTopologyEdge => Counted<Mesh>(geometry, component.Index, static mesh => mesh.TopologyEdges.Count),
            ComponentIndexType.MeshFace => Counted<Mesh>(geometry, component.Index, static mesh => mesh.Faces.Count),
            ComponentIndexType.MeshNgon => Counted<Mesh>(geometry, component.Index, static mesh => mesh.Ngons.Count),
            ComponentIndexType.PolycurveSegment => Counted<PolyCurve>(geometry, component.Index, static polycurve => polycurve.SegmentCount),
            ComponentIndexType.PointCloudPoint => Counted<PointCloud>(geometry, component.Index, static cloud => cloud.Count),
            ComponentIndexType.ExtrusionBottomProfile or ComponentIndexType.ExtrusionTopProfile or ComponentIndexType.ExtrusionWallSurface =>
                Counted<Extrusion>(geometry, component.Index, static extrusion => extrusion.ProfileCount),
            ComponentIndexType.ExtrusionWallEdge => Counted<Extrusion>(geometry, component.Index, static extrusion => 2 * extrusion.ProfileCount),
            ComponentIndexType.ExtrusionCapSurface => Tested<Extrusion>(geometry, component.Index, static (extrusion, index) =>
                index is 0 ? extrusion.IsCappedAtBottom : index is 1 && extrusion.IsCappedAtTop),
            ComponentIndexType.ExtrusionPath => Tested<Extrusion>(geometry, component.Index, static (_, index) => index is >= -1 and <= 1),
            ComponentIndexType.SubdVertex or ComponentIndexType.SubdEdge or ComponentIndexType.SubdFace =>
                Tested<SubD>(geometry, component.Index, (subd, id) => id > 0 && subd.ComponentFromComponentIndex(component) is not null),
            ComponentIndexType.HatchLoop => Counted<Hatch>(geometry, component.Index, static hatch =>
                Seq(hatch.Get2dCurves(outer: true), hatch.Get2dCurves(outer: false)).Sum(static loops => loops.Count(static curve => {
                    using Curve? held = curve;
                    return held is not null;
                }))),
            ComponentIndexType.InvalidType or ComponentIndexType.NoType or ComponentIndexType.InstanceDefinitionPart or ComponentIndexType.GroupMember
                or ComponentIndexType.DimLinearPoint or ComponentIndexType.DimRadialPoint or ComponentIndexType.DimAngularPoint or ComponentIndexType.DimOrdinatePoint
                or ComponentIndexType.DimTextPoint or ComponentIndexType.DimCentermarkPoint or ComponentIndexType.DimLeaderPoint => None,
        };

    private static Option<bool> Counted<T>(GeometryBase geometry, int index, Func<T, int> count) where T : GeometryBase
        => Tested<T>(geometry, index, (held, at) => at >= 0 && at < count(held));

    private static Option<bool> Tested<T>(GeometryBase geometry, int index, Func<T, int, bool> holds) where T : GeometryBase
        => geometry is T held ? Some(holds(held, index)) : None;
}

public static class Stage {

    // --- [IN_PLACE]

    public static Stage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    // --- [GEOMETRY]

    public static Stage<T> Geometry<T>() where T : GeometryBase
        => new(
            Copy: static live => Products.Copied(live, copy => ignore((Copy: copy, Live: live) switch {
                (SubD edited, SubD original) => edited.CopyEvaluationCache(in original),
                _ => false,
            })),
            Unchanged: ReferenceEquals,
            Commit: static (_, staged) =>
                IO.lift(() => Optional(staged as SubD).Iter(static subd => {
                    subd.UpdateAllTagsAndSectorCoefficients();
                    subd.ClearEvaluationCache();
                })) >> IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log))));
}

public static class Edits {

    // --- [TRANSFORMS]

    public static IO<T> Transformed<T>(T source, Transform xform) where T : GeometryBase
        => Staged(Stage.Geometry<T>(), source, copy =>
                from shape in copy is Curve or Surface && xform.SimilarityType is TransformSimilarityType.NotSimilarity
                    ? Retained(copy, Deformable(copy, None)) : IO.pure(copy)
                let reversed = xform.Determinant < 0d && shape switch {
                    Brep brep => brep.SolidOrientation is BrepSolidOrientation.Outward,
                    Mesh mesh => mesh.SolidOrientation() > 0,
                    SubD subdivision => subdivision.IsSolid,
                    _ => false,
                }
                from moved in Products.Accepted(() => shape.Transform(xform))
                from oriented in shape switch {
                    Brep brep when reversed && brep.SolidOrientation is BrepSolidOrientation.Inward => IO.lift(brep.Flip),
                    Mesh mesh when reversed => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true)),
                    SubD subdivision when reversed => Products.Accepted(subdivision.Flip),
                    _ => IO.pure(unit),
                }
                select (shape, ReferenceEquals(shape, copy) ? Seq(copy) : Seq(copy, shape), unit))
            .Map(static edited => edited.Value);

    internal static IO<T> Deformable<T>(T copy, Option<int> index) where T : GeometryBase
        => IO.lift(copy.MakeDeformable).Bind(ready => ready ? IO.pure(copy) : Products.Acquired(copy switch {
            Extrusion extrusion => Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)),
            Surface surface => Products.Of<GeometryBase>(surface.ToNurbsSurface),
            Curve curve => Products.Of<GeometryBase>(curve.ToNurbsCurve),
            _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, copy.ObjectType, index)),
        }).Bind(static made => IO.lift(Conversions.Cast<T>(made))).BracketFail());

    // --- [APPLICATION]

    public static IO<T> Apply<T>(Stage<T> stage, T live, Seq<Step<T>> steps) where T : class
        => Staged(stage, live, staged => steps.Map(static (step, index) => (Step: step, Index: index))
            .FoldM((Current: staged, Versions: Seq(staged)), (edit, entry) =>
                from next in Retained(live, Products.OnGeometry(edit.Current is GeometryBase geometry ? [geometry] : [], IO.pure(edit.Current).Bind(entry.Step.Run))
                    | @catch(static error => !error.Is(Errors.Cancelled), error => IO.fail<T>(Indexed(error, entry.Step.Subject, entry.Index))))
                select (Current: next, Versions: ReferenceEquals(edit.Current, next) ? edit.Versions : edit.Versions.Add(next))).As()
            .Map(static edited => (edited.Current, edited.Versions, unit)))
            .Map(static edited => edited.Value);

    internal static IO<(T Value, TResult Result)> Apply<T, TResult>(T live, Func<T, IO<TResult>> edit) where T : GeometryBase
        => Staged(Stage.Geometry<T>(), live, staged => edit(staged).Map(result => (staged, Seq(staged), result)));

    private static IO<(T Value, TResult Result)> Staged<T, TResult>(Stage<T> stage, T live, Func<T, IO<(T Current, Seq<T> Versions, TResult Result)>> edit) where T : class
        => (from staged in Retained(live, Products.OnGeometry(live is GeometryBase source ? [source] : [], IO.pure(live).Bind(stage.Copy)))
            from edited in edit(staged)
            from committed in Retained(live, Products.OnGeometry(toSeq(new[] { live, edited.Current }.OfType<GeometryBase>()),
                IO.lift(() => stage.Unchanged(live, edited.Current)).Bind(unchanged => unchanged ? IO.pure(live) : stage.Commit(live, edited.Current))))
            from released in Products.Each(toSeq(edited.Versions.Reverse().DistinctBy(static value => value, ReferenceEqualityComparer.Instance))
                .Filter(value => value is IDisposable && !ReferenceEquals(value, committed) && !ReferenceEquals(value, live)).Map(static value => release(value)))
            select (committed, edited.Result)).BracketFail();

    internal static IO<T> Retained<T>(T live, IO<T> acquire) where T : class
        => IO.env.Bind(environment => acquire.Scoped(environment).Bind(value =>
            !ReferenceEquals(value, live) && value is IDisposable owned and not CommonObject { IsDocumentControlled: true }
                ? Products.Acquired(IO.pure(value), _ => IO.lift(owned.Dispose))
                : IO.pure(value)).Uninterruptible());

    private static Fault<RhinoReason> Indexed(Error error, object subject, int index)
        => error.Count is 1 && error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault
            ? fault with { Index = index }
            : Fault.Of(RhinoReason.Declined, subject, index, error);
}
