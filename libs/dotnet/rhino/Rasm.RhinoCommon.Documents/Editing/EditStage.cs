using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Telemetry;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class {
    public Option<Func<T, bool>> Holds { get; init; }
}

public sealed record EditStage<T>(Func<T, IO<T>> Copy, Func<T, T, bool> Unchanged, Func<T, T, IO<T>> Commit) where T : class {

    // --- [APPLICATION]

    public IO<T> Apply(T live, Seq<Step<T>> steps)
        => Products.OnGeometry(live is GeometryBase geometry ? [geometry] : [], IO.lift(() =>
                steps.AsEnumerable().TakeWhile(step => step.Holds.Exists(holds => holds(live))).Count())
            .Bind(prefix => prefix == steps.Count
                ? IO.pure(live)
                : Staged(live, steps, prefix, static _ => unitIO).Map(static edited => edited.Value)));

    public IO<(T Value, TResult Result)> Apply<TResult>(T live, Func<T, IO<TResult>> edit)
        => Products.OnGeometry(live is GeometryBase geometry ? [geometry] : [], Staged(live, [], 0, edit));

    private IO<(T Value, TResult Result)> Staged<TResult>(T live, Seq<Step<T>> steps, int prefix, Func<T, IO<TResult>> edit)
        => IO.env.Bind(IO<(T Value, TResult Result)> (EnvIO scope) => (
            from staged in Copy(live).Scoped(Some(scope))
            from versions in steps.Map(static (step, index) => (Step: step, Index: index)).Skip(prefix).FoldM(Seq(staged), IO<Seq<T>> (Seq<T> held, (Step<T> Step, int Index) row) => {
                T current = held[^1];
                return Products.OnGeometry(current is GeometryBase geometry ? [geometry] : [],
                        IO.lift(bool () => row.Index > prefix && row.Step.Holds.Exists(holds => holds(current)))
                            .Bind(IO<T> (bool skip) => skip ? IO.pure(current) : row.Step.Run(current)).Scoped(Some(scope)))
                    .Map(next => ReferenceEquals(current, next) ? held : held.Add(next))
                    | @catch(error => Dropped(live, held) >> IO.fail<Seq<T>>(Indexed(error, row.Step.Subject, row.Index)));
            })
            let current = versions[^1]
            from result in Products.OnGeometry(toSeq(new[] { live, current }.OfType<GeometryBase>()),
                    (from value in IO.pure(current).Bind(edit)
                     from written in !Unchanged(live, current) || steps.Skip(prefix).Exists(step => step.Holds.Exists(holds => !holds(live)))
                         ? Commit(live, current)
                         : IO.pure(live)
                     select (Value: written, Result: value)).Scoped(Some(scope)))
                | @catch(error => Dropped(live, versions) >> IO.fail<(T Value, TResult Result)>(error))
            from dropped in Dropped(live, versions.Filter(version => !ReferenceEquals(version, result.Value)))
            select result).Uninterrupted);

    private static IO<Unit> Dropped(T live, Seq<T> versions)
        => IO.lift(() => Products.Disposed(versions.Filter(version => !ReferenceEquals(version, live))));

    private static Error Indexed(Error error, object subject, int index)
        => error switch {
            _ when error.IsCancellation => error,
            _ when error.Count is 1 && error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault => fault with { Index = index },
            _ => Fault.Of(RhinoReason.Declined, subject, index, error),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Step {

    // --- [STEPS]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => Products.Accepted(() => call(target), member, line), member, line);

    public static Step<T> Then<T>(Func<T, IO<T>> derive, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class => new(derive, (member, line));

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => write(target, value)), member, line) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(read(target), value)) };

    public static Step<T> Write<T>(Func<T, IO<Unit>> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Then<T>(target => write(target).Map(_ => target), member, line);

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => call(target)).Bind(count => IO.lift(Fault.Unless(accepts(count), RhinoReason.Declined, count))), member, line);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : GeometryBase
        => Write<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, (member, line)))), member, line);

    // --- [TRANSFORMS]

    public static Step<T> Transformed<T>(Transform xform) where T : GeometryBase
        => new(copy =>
            from shape in copy is Curve or Surface && xform.SimilarityType is TransformSimilarityType.NotSimilarity && !copy.IsDeformable ? Deformed(copy, None) : IO.pure(copy)
            let reversed = xform.Determinant < 0d && shape switch {
                Brep brep => brep.SolidOrientation is BrepSolidOrientation.Outward,
                Mesh mesh => Conversions.SignedVolume(mesh).Exists(static volume => volume > 0d),
                SubD subdivision => subdivision.IsSolid,
                _ => false,
            }
            from oriented in Products.Accepted(() => shape.Transform(xform)).Bind(_ => shape switch {
                Brep brep when reversed && brep.SolidOrientation is BrepSolidOrientation.Inward => IO.lift(brep.Flip),
                Mesh mesh when reversed => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true)),
                SubD subdivision when reversed => Products.Accepted(subdivision.Flip),
                _ => IO.pure(unit),
            })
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

    public static EditStage<T> InPlace<T>() where T : class => new(Copy: IO.pure, Unchanged: ReferenceEquals, Commit: static (_, staged) => IO.pure(staged));

    public static EditStage<T> Geometry<T>() where T : GeometryBase
        => new(
            Copy: static live => live is SubD original
                ? Products.Copied(live, copy => Optional(copy as SubD).Iter(edited => edited.CopyEvaluationCache(in original)))
                : Products.Copied(live),
            Unchanged: ReferenceEquals,
            Commit: static (_, staged) =>
                IO.lift(() => Optional(staged as SubD).Iter(static subd => {
                    subd.UpdateAllTagsAndSectorCoefficients();
                    subd.ClearEvaluationCache();
                })) >> IO.lift(() => staged.IsValidWithLog(out string log) ? Fin.Succ(staged) : Fault.Of(RhinoReason.Invalid, staged.ObjectType, inner: Error.New(log))));

    public static Func<T, T, bool> Archived<T>(Func<T, T> copy) where T : CommonObject
        => (live, staged) => {
            using T untouched = copy(live);
            return untouched.ToJSON(options: null) is { } archived && string.Equals(archived, staged.ToJSON(options: null), StringComparison.Ordinal);
        };

    public static bool Held<T>(T live, Seq<Step<T>> steps) where T : class => steps.ForAll(step => step.Holds.Exists(holds => holds(live)));
}
