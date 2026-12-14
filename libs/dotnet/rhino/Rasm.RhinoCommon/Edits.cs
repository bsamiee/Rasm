using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.Traversals;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class {
    public Option<Func<T, bool>> Holds { get; init; }
}

public sealed record Stage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Step {

    // --- [STEPS]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => Products.Accepted(() => call(target), member, line).Map(_ => target), member, line);

    public static Step<T> Then<T>(Func<T, T?> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => Products.Of(() => call(target), member, line), member, line);

    public static Step<T> Derived<T>(Func<T, IO<T>> run, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class => new(run, (member, line));

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => write(target, value)), member, line) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(read(target), value)) };

    public static Step<T> Write<T>(Func<T, IO<Unit>> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => write(target).Map(_ => target), member, line);

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Derived<T>(target => IO.lift(() => {
            long count = call(target);
            return Fault.Unless(accepts(count), RhinoReason.Declined, count).Map(_ => target);
        }), member, line);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : GeometryBase
        => Derived<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, (member, line))).Map(_ => target)), member, line);

    // --- [COMPONENTS]

    extension(GeometryBase geometry) {
        public Fin<Seq<ComponentIndex>> Within(Seq<ComponentIndex> components) => Held(geometry, components, static component => component);

        public Fin<Seq<int>> Within(ComponentIndexType kind, Seq<int> indices) => Held(geometry, indices, index => new ComponentIndex(kind, index));
    }

    private static Fin<Seq<T>> Held<T>(GeometryBase geometry, Seq<T> items, Func<T, ComponentIndex> indexed) {
        Func<ComponentIndexType, Option<Func<int, bool>>> tests = memoUnsafe((ComponentIndexType kind) => Tested(geometry, kind));
        return Products.Each(items, (item, at) => {
            ComponentIndex component = indexed(item);
            return tests(component.ComponentIndexType).Match(
                Some: holds => holds(component.Index)
                    ? Fin.Succ(item)
                    : Fault.Of(RhinoReason.OutOfRange, (Component: component, Geometry: geometry.ObjectType), at),
                None: () => Fault.Of(RhinoReason.Mismatched, (Component: component.ComponentIndexType, Geometry: geometry.ObjectType), at));
        });
    }

    private static Option<Func<int, bool>> Tested(GeometryBase geometry, ComponentIndexType kind)
        => (geometry, kind) switch {
            (Brep brep, ComponentIndexType.BrepVertex) => Below(brep.Vertices.Count),
            (Brep brep, ComponentIndexType.BrepEdge) => Below(brep.Edges.Count),
            (Brep brep, ComponentIndexType.BrepFace) => Below(brep.Faces.Count),
            (Brep brep, ComponentIndexType.BrepTrim) => Below(brep.Trims.Count),
            (Brep brep, ComponentIndexType.BrepLoop) => Below(brep.Loops.Count),
            (Mesh mesh, ComponentIndexType.MeshVertex) => Below(mesh.Vertices.Count),
            (Mesh mesh, ComponentIndexType.MeshTopologyVertex) => Below(mesh.TopologyVertices.Count),
            (Mesh mesh, ComponentIndexType.MeshTopologyEdge) => Below(mesh.TopologyEdges.Count),
            (Mesh mesh, ComponentIndexType.MeshFace) => Below(mesh.Faces.Count),
            (Mesh mesh, ComponentIndexType.MeshNgon) => Below(mesh.Ngons.Count),
            (PolyCurve polycurve, ComponentIndexType.PolycurveSegment) => Below(polycurve.SegmentCount),
            (PointCloud cloud, ComponentIndexType.PointCloudPoint) => Below(cloud.Count),
            (Extrusion extrusion, ComponentIndexType.ExtrusionBottomProfile or ComponentIndexType.ExtrusionTopProfile or ComponentIndexType.ExtrusionWallSurface) => Below(extrusion.ProfileCount),
            (Extrusion extrusion, ComponentIndexType.ExtrusionWallEdge) => Below(2 * extrusion.ProfileCount),
            (Extrusion extrusion, ComponentIndexType.ExtrusionCapSurface) => Some<Func<int, bool>>(index => (index is 0 && extrusion.IsCappedAtBottom) || (index is 1 && extrusion.IsCappedAtTop)),
            (Extrusion, ComponentIndexType.ExtrusionPath) => Some<Func<int, bool>>(static index => index is >= -1 and <= 1),
            (SubD subd, ComponentIndexType.SubdVertex or ComponentIndexType.SubdEdge or ComponentIndexType.SubdFace) =>
                Some<Func<int, bool>>(id => id > 0 && subd.ComponentFromComponentIndex(new ComponentIndex(kind, id)) is not null),
            (Hatch hatch, ComponentIndexType.HatchLoop) => Below(Seq(hatch.Get2dCurves(outer: true), hatch.Get2dCurves(outer: false)).Sum(static loops => loops.Count(static curve => {
                using Curve? held = curve;
                return held is not null;
            }))),
            _ => None,
        };

    private static Option<Func<int, bool>> Below(int count) => Some<Func<int, bool>>(index => index >= 0 && index < count);
}

public static class Stage {

    // --- [IN_PLACE]

    public static Stage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    // --- [GEOMETRY]

    public static Stage<T> Geometry<T>() where T : GeometryBase
        => new(
            Copy: static live => Products.Copied(live, copy => Optional(copy as SubD)
                .Bind(edited => Optional(live as SubD).Map(original => (Edited: edited, Original: original)))
                .Iter(static pair => pair.Edited.CopyEvaluationCache(in pair.Original))),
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

    internal static bool Held<T>(T live, Seq<Step<T>> steps) where T : class => steps.ForAll(step => step.Holds.Exists(holds => holds(live)));

    internal static IO<T> Changed<T>(Stage<T> stage, T live, Seq<Step<T>> steps) where T : class
        => IO.lift(() => Held(live, steps)).Bind(held => held
            ? IO.pure(live)
            : Apply(stage with { Unchanged = (prior, staged) => steps.ForAll(step => step.Holds.ForAll(holds => holds(prior))) && stage.Unchanged(prior, staged) }, live, steps));

    internal static Func<T, T, bool> Archived<T>(Func<T, T> copy) where T : CommonObject
        => (live, staged) => {
            using T untouched = copy(live);
            return untouched.ToJSON(s_archive) is { } archived && string.Equals(archived, staged.ToJSON(s_archive), StringComparison.Ordinal);
        };

    private static readonly SerializationOptions s_archive = new();

    public static IO<T> Apply<T>(Stage<T> stage, T live, Seq<Step<T>> steps) where T : class
        => Staged(stage, live, staged => steps.Map(static (step, index) => (Step: step, Index: index))
            .FoldM((Current: staged, Versions: Seq(staged)), (edit, entry) =>
                from next in Retained(live, Products.OnGeometry(edit.Current is GeometryBase geometry ? [geometry] : [],
                        IO.lift(() => entry.Step.Holds.Exists(holds => holds(edit.Current))).Bind(held => held ? IO.pure(edit.Current) : entry.Step.Run(edit.Current)))
                    | @catch(static error => !error.Is(Errors.Cancelled), error => IO.fail<T>(Indexed(error, entry.Step.Subject, entry.Index))))
                select (Current: next, Versions: ReferenceEquals(edit.Current, next) ? edit.Versions : edit.Versions.Add(next)))
            .Map(static edited => (edited.Current, edited.Versions, unit)))
            .Map(static edited => edited.Value);

    internal static IO<(T Value, TResult Result)> Apply<T, TResult>(Stage<T> stage, T live, Func<T, IO<TResult>> edit) where T : class
        => Staged(stage, live, staged => edit(staged).Map(result => (staged, Seq(staged), result)));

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
