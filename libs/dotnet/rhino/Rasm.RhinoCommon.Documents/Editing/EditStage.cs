using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class {
    public Option<Func<T, bool>> Holds { get; init; }
}

public sealed record EditStage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class {

    // --- [APPLICATION]

    public IO<T> Apply(T live, Seq<Step<T>> steps)
        => IO.lift(() => EditStage.Held(live, steps)).Bind(held => held
            ? IO.pure(live)
            : (this with { Unchanged = (prior, staged) => steps.ForAll(step => step.Holds.ForAll(holds => holds(prior))) && Unchanged(prior, staged) })
                .Staged(live, staged => steps.Map(static (step, index) => (Step: step, Index: index))
                    .FoldM((Current: staged, Versions: Seq(staged)), (edit, entry) =>
                        Products.OnGeometry(edit.Current is GeometryBase geometry ? [geometry] : [],
                                IO.lift(() => entry.Step.Holds.Exists(holds => holds(edit.Current))).Bind(skipped => skipped ? IO.pure(edit.Current) : entry.Step.Run(edit.Current)))
                            .Map(next => (Current: next, Versions: ReferenceEquals(edit.Current, next) ? edit.Versions : edit.Versions.Add(next)))
                        | @catch(error => Dropped(live, edit.Versions)
                            >> IO.fail<(T Current, Seq<T> Versions)>(error.Is(Errors.Cancelled) ? error : Indexed(error, entry.Step.Subject, entry.Index))))
                    .Map(static edited => (edited.Current, edited.Versions, unit)))
                .Map(static edited => edited.Value));

    public IO<(T Value, TResult Result)> Apply<TResult>(T live, Func<T, IO<TResult>> edit)
        => Staged(live, staged => edit(staged).Map(result => (staged, Seq(staged), result))
            | @catch(error => Dropped(live, Seq(staged)) >> IO.fail<(T, Seq<T>, TResult)>(error)));

    private IO<(T Value, TResult Result)> Staged<TResult>(T live, Func<T, IO<(T Current, Seq<T> Versions, TResult Result)>> edit)
        => from staged in Products.OnGeometry(live is GeometryBase source ? [source] : [], Copy(live))
           from edited in edit(staged)
           from committed in Products.OnGeometry(toSeq(new[] { live, edited.Current }.OfType<GeometryBase>()),
                   IO.lift(() => Unchanged(live, edited.Current)).Bind(unchanged => unchanged ? IO.pure(live) : Commit(live, edited.Current)))
               | @catch(error => Dropped(live, edited.Versions) >> IO.fail<T>(error))
           from dropped in Dropped(live, edited.Versions.Filter(version => !ReferenceEquals(version, committed)))
           select (committed, edited.Result);

    private static IO<Unit> Dropped(T live, Seq<T> versions) => IO.lift(() => Products.Disposed(versions.Filter(version => !ReferenceEquals(version, live))));

    private static Fault<RhinoReason> Indexed(Error error, object subject, int index)
        => error.Count is 1 && error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault
            ? fault with { Index = index }
            : Fault.Of(RhinoReason.Declined, subject, index, error);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Step {

    // --- [STEPS]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Then<T>(target => Products.Accepted(() => call(target), member, line).Map(_ => target), member, line);

    public static Step<T> Then<T>(Func<T, IO<T>> derive, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class => new(derive, (member, line));

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => write(target, value)), member, line) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(read(target), value)) };

    public static Step<T> Write<T>(Func<T, IO<Unit>> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Then<T>(target => write(target).Map(_ => target), member, line);

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Then<T>(target => IO.lift(() => call(target)).Bind(count => IO.lift(Fault.Unless(accepts(count), RhinoReason.Declined, count)).Map(_ => target)), member, line);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : GeometryBase
        => Then<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, (member, line))).Map(_ => target)), member, line);

    // --- [TRANSFORMS]

    public static Step<T> Transformed<T>(Transform xform) where T : GeometryBase
        => new(copy =>
            from shape in copy is Curve or Surface && xform.SimilarityType is TransformSimilarityType.NotSimilarity ? Deformed(copy, None) : IO.pure(copy)
            let reversed = xform.Determinant < 0d && shape switch {
                Brep brep => brep.SolidOrientation is BrepSolidOrientation.Outward,
                Mesh mesh => mesh.SolidOrientation() > 0,
                SubD subdivision => subdivision.IsSolid,
                _ => false,
            }
            from oriented in (from moved in Products.Accepted(() => shape.Transform(xform))
                              from flipped in shape switch {
                                  Brep brep when reversed && brep.SolidOrientation is BrepSolidOrientation.Inward => IO.lift(brep.Flip),
                                  Mesh mesh when reversed => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true)),
                                  SubD subdivision when reversed => Products.Accepted(subdivision.Flip),
                                  _ => IO.pure(unit),
                              }
                              select flipped)
                | @catch(error => IO.lift(() => Products.Disposed(Seq(shape).Filter(made => !ReferenceEquals(made, copy)))) >> IO.fail<Unit>(error))
            select shape, xform);

    public static Step<T> Deformable<T>(Option<int> index = default) where T : GeometryBase => new(copy => Deformed(copy, index), index);

    private static IO<T> Deformed<T>(T copy, Option<int> index) where T : GeometryBase
        => IO.lift(copy.MakeDeformable).Bind(ready => ready ? IO.pure(copy) : Products.Transfer(copy switch {
            Extrusion extrusion => Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)),
            Surface surface => Products.Of<GeometryBase>(surface.ToNurbsSurface),
            Curve curve => Products.Of<GeometryBase>(curve.ToNurbsCurve),
            _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, copy.ObjectType, index)),
        }, static made => IO.lift(Conversions.Cast<T>(made))));

    // --- [COMPONENTS]

    extension(GeometryBase geometry) {
        public Fin<Seq<ComponentIndex>> Within(Seq<ComponentIndex> components) => Held(geometry, components, static component => component);

        public Fin<Seq<int>> Within(ComponentIndexType kind, Seq<int> indices) => Held(geometry, indices, index => new ComponentIndex(kind, index));
    }

    private static Fin<Seq<TItem>> Held<TItem>(GeometryBase geometry, Seq<TItem> items, Func<TItem, ComponentIndex> indexed) {
        Func<ComponentIndexType, Option<Func<int, bool>>> tests = memoUnsafe((ComponentIndexType kind) => Tested(geometry, kind));
        return Products.Each(items.Map(item => (Item: item, Component: indexed(item))), (held, at) => tests(held.Component.ComponentIndexType).Match(
            Some: holds => holds(held.Component.Index)
                ? Fin.Succ(held.Item)
                : Fault.Of(RhinoReason.OutOfRange, (held.Component, Geometry: geometry.ObjectType), at),
            None: () => Fault.Of(RhinoReason.Mismatched, (Component: held.Component.ComponentIndexType, Geometry: geometry.ObjectType), at)));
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

public static class EditStage {

    // --- [STAGES]

    private static readonly SerializationOptions s_archive = new();

    public static EditStage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    public static EditStage<T> Geometry<T>() where T : GeometryBase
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

    public static Func<T, T, bool> Archived<T>(Func<T, T> copy) where T : CommonObject
        => (live, staged) => {
            using T untouched = copy(live);
            return untouched.ToJSON(s_archive) is { } archived && string.Equals(archived, staged.ToJSON(s_archive), StringComparison.Ordinal);
        };

    public static bool Held<T>(T live, Seq<Step<T>> steps) where T : class => steps.ForAll(step => step.Holds.Exists(holds => holds(live)));
}
