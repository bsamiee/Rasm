using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Step<T>(Func<T, IO<T>> Run, object Subject) where T : class {
    public Option<Func<T, bool>> Holds { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Step {
    private static readonly Option<Func<int, bool>> s_nonNegative = Some<Func<int, bool>>(static index => index >= 0);

    // --- [CONSTRUCTION]

    public static Step<T> Of<T>(Func<T, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => Calls.Accepted(() => call(target), member, line), member, line);

    public static Step<T> Then<T>(Func<T, IO<T>> derive, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class => new(derive, (member, line));

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, TValue value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => write(target, value)), member, line) with { Holds = Some<Func<T, bool>>(target => Conversions.Same(read(target), value)) };

    public static Step<T> Set<T, TValue>(
        Func<T, TValue> read, Action<T, TValue> write, Fin<TValue> value, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => value.Match(
            Succ: valid => Set(read, write, valid, member, line),
            Fail: error => Write<T>(_ => IO.fail<Unit>(error), member, line));

    public static Step<T> Write<T>(Func<T, IO<Unit>> write, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Then<T>(target => write(target).Map(_ => target), member, line);

    public static Step<T> Count<T>(Func<T, long> call, Func<long, bool> accepts, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : class
        => Write<T>(target => IO.lift(() => call(target)).Bind(count => IO.lift(Fault.Unless(accepts(count), RhinoReason.Declined, count))), member, line);

    public static Step<T> At<T>(ComponentIndexType kind, Seq<int> indices, Func<T, Seq<int>, bool> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : GeometryBase => Write<T>(target => IO.lift(() => target.Within(kind, indices).Bind(held => Fault.Unless(call(target, held), RhinoReason.Declined, (member, line)))), member, line);

    // --- [TRANSFORMS]

    public static Step<T> Transformed<T>(Transform xform) where T : GeometryBase
        => new(copy =>
            from shape in copy is Curve or Surface or Extrusion && xform.SimilarityType is TransformSimilarityType.NotSimilarity && !copy.IsDeformable ? Deformed(copy, None) : IO.pure(copy)
            let reversed = xform.Determinant < 0d && shape switch {
                Brep brep => brep.SolidOrientation is BrepSolidOrientation.Outward,
                Mesh mesh => mesh.SolidOrientation() > 0,
                SubD subdivision => subdivision.IsSolid,
                _ => false,
            }
            from oriented in Calls.Accepted(() => shape.Transform(xform)).Bind(_ => shape switch {
                Brep brep when reversed && brep.SolidOrientation is BrepSolidOrientation.Inward => IO.lift(brep.Flip),
                Mesh mesh when reversed => IO.lift(() => mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true)),
                SubD subdivision when reversed => Calls.Accepted(subdivision.Flip),
                _ => IO.pure(unit),
            })
                | @catch(error => IO.lift(() => Calls.Disposed(Seq(shape).Filter(made => !ReferenceEquals(made, copy)))) >> IO.fail<Unit>(error))
            select shape, xform);

    public static Step<T> Deformable<T>(Option<int> index = default) where T : GeometryBase => new(copy => Deformed(copy, index), index);

    private static IO<T> Deformed<T>(T copy, Option<int> index) where T : GeometryBase
        => IO.lift(copy.MakeDeformable).Bind(ready => ready ? IO.pure(copy) : copy switch {
            Extrusion extrusion when typeof(T).IsAssignableFrom(typeof(Brep)) =>
                Scopes.Transfer(Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)), static made => IO.lift(Conversions.Cast<T>(made))),
            Extrusion => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, (copy.ObjectType, typeof(T)), index)),
            Surface surface => Scopes.Transfer(Calls.Of<GeometryBase>(surface.ToNurbsSurface), static made => IO.lift(Conversions.Cast<T>(made))),
            Curve curve => Scopes.Transfer(Calls.Of<GeometryBase>(curve.ToNurbsCurve), static made => IO.lift(Conversions.Cast<T>(made))),
            _ => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, copy.ObjectType, index)),
        });

    // --- [COMPONENTS]

    extension(GeometryBase geometry) {
        public Fin<Seq<ComponentIndex>> Within(Seq<ComponentIndex> components) {
            return components.Head.Match(
                Some: first => components.ForAll(component => component.ComponentIndexType == first.ComponentIndexType)
                    ? Validate(geometry, components, Tested(geometry, first.ComponentIndexType), static component => component)
                    : ValidateMixed(geometry, components),
                None: static () => Seq<ComponentIndex>());

            static Fin<Seq<ComponentIndex>> ValidateMixed(GeometryBase owner, Seq<ComponentIndex> requested) {
                HashMap<ComponentIndexType, Option<Func<int, bool>>> tests = toHashMap(
                    requested.Map(static component => component.ComponentIndexType).Distinct().Map(kind => (kind, Tested(owner, kind))));
                return Calls.Each(requested, (component, at) => Checked(owner, component, component, tests.Find(component.ComponentIndexType).Flatten(), at));
            }
        }

        public Fin<Seq<int>> Within(ComponentIndexType kind, Seq<int> indices)
            => indices.IsEmpty ? Seq<int>() : Validate(geometry, indices, Tested(geometry, kind), index => new ComponentIndex(kind, index));
    }

    private static Fin<Seq<TItem>> Validate<TItem>(GeometryBase geometry, Seq<TItem> items, Option<Func<int, bool>> test, Func<TItem, ComponentIndex> indexed)
        => Calls.Each(items, (item, at) => Checked(geometry, item, indexed(item), test, at));

    private static Fin<TItem> Checked<TItem>(GeometryBase geometry, TItem item, ComponentIndex component, Option<Func<int, bool>> test, int at)
        => test.Match(
            Some: holds => holds(component.Index)
                ? Fin.Succ(item)
                : Fault.Of(RhinoReason.OutOfRange, (component, Geometry: geometry.ObjectType), at),
            None: () => Fault.Of(RhinoReason.Mismatched, (Component: component.ComponentIndexType, Geometry: geometry.ObjectType), at));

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
            (InstanceReferenceGeometry, ComponentIndexType.InstanceDefinitionPart) => s_nonNegative,
            (PolyCurve polycurve, ComponentIndexType.PolycurveSegment) => Below(polycurve.SegmentCount),
            (PointCloud cloud, ComponentIndexType.PointCloudPoint) => Below(cloud.Count),
            (_, ComponentIndexType.GroupMember) => s_nonNegative,
            (Extrusion extrusion, ComponentIndexType.ExtrusionBottomProfile or ComponentIndexType.ExtrusionTopProfile or ComponentIndexType.ExtrusionWallSurface) =>
                Below(extrusion.ProfileCount),
            (Extrusion extrusion, ComponentIndexType.ExtrusionWallEdge) => Below(2 * extrusion.ProfileCount),
            (Extrusion extrusion, ComponentIndexType.ExtrusionCapSurface) =>
                Some<Func<int, bool>>(index => (index is 0 && extrusion.IsCappedAtBottom) || (index is 1 && extrusion.IsCappedAtTop)),
            (Extrusion, ComponentIndexType.ExtrusionPath) => Some<Func<int, bool>>(static index => index is >= -1 and <= 1),
            (SubD subd, ComponentIndexType.SubdVertex or ComponentIndexType.SubdEdge or ComponentIndexType.SubdFace) =>
                Some<Func<int, bool>>(id => id is not 0 && subd.ComponentFromComponentIndex(new ComponentIndex(kind, id)) is not null),
            (Hatch hatch, ComponentIndexType.HatchLoop) => Below(Native.Available
                ? Native.Value<int>(hatch.ObjectType, count => DocumentNative.rhino_hatch_loop_count((void*)Interop.NativeGeometryConstPointer(hatch), count), hatch)
                    .IfFail(_ => CountHatchLoops(hatch))
                : CountHatchLoops(hatch)),
            (LinearDimension, ComponentIndexType.DimLinearPoint) => s_nonNegative,
            (RadialDimension, ComponentIndexType.DimRadialPoint) => s_nonNegative,
            (AngularDimension, ComponentIndexType.DimAngularPoint) => s_nonNegative,
            (OrdinateDimension, ComponentIndexType.DimOrdinatePoint) => s_nonNegative,
            (TextEntity, ComponentIndexType.DimTextPoint) => s_nonNegative,
            (Centermark, ComponentIndexType.DimCentermarkPoint) => s_nonNegative,
            (Leader leader, ComponentIndexType.DimLeaderPoint) => Below(leader.Points2D.Length),
            _ => None,
        };

    private static int CountHatchLoops(Hatch hatch)
        => hatch.Get2dCurves(outer: true).Concat(hatch.Get2dCurves(outer: false)).Count(static curve => {
            using Curve? held = curve;
            return held is not null;
        });

    private static Option<Func<int, bool>> Below(int count) => Some<Func<int, bool>>(index => index >= 0 && index < count);
}
