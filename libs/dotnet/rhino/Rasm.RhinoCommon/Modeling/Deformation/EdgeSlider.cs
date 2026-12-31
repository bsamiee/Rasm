using Rasm.ClangSharp;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Bindings;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeSlide : IDomains<EdgeSlide> {
    public static Seq<DomainRule<EdgeSlide>> Domains { get; } = [DomainRule.Of<EdgeSlide, double>(static slide => slide.Smoothness, static _ => Scale.Free.Within(0d, 1d))];

    public bool Across { get; init; } = true;
    public bool Absolute { get; init; }
    public double Smoothness { get; init; }
    public double Amount { get; init; }

    internal rhino_edge_slide Lowered => new() { across = Across, absolute = Absolute, smoothness = Smoothness, amount = Amount };
}

public sealed unsafe class EdgeSlider<TGeometry> where TGeometry : GeometryBase {
    private readonly NativeResource _native;

    internal EdgeSlider(NativeResource native) => _native = native;

    public IO<Option<(TGeometry Geometry, EdgeSlide Slide, Point3d Point)>> Track(EdgeSlide slide, Point3d point) => IO.lift(() => Slid(slide, point).Found).OnMainThread;
    public IO<TGeometry> Apply(EdgeSlide slide) => IO.lift(() => Slid(slide, None).Map(static made => made.Geometry)).OnMainThread;

    private Fin<(TGeometry Geometry, EdgeSlide Slide, Point3d Point)> Slid(EdgeSlide slide, Option<Point3d> toward)
        => Native.Value<rhino_edge_slide_result>(slide, result => Native.Sent(toward, point =>
                Held(slider => NativeMethods.rhino_edge_slider_slide((rhino_edge_slider*)slider, slide.Lowered, point, result))))
            .Bind(made => {
                GeometryBase? adopted = Native.AdoptedGeometry((nint)made.geometry);
                return Conversions.Cast<TGeometry>(adopted, slide)
                    .MapFail(error => Calls.Disposed(Seq(adopted)).Return(error))
                    .Map(geometry => (Geometry: geometry, Slide: slide with { Amount = made.amount }, Point: made.point));
            });

    private rhino_status Held(Func<nint, rhino_status> call) {
        try {
            return _native.Retained(call);
        } catch (ObjectDisposedException) when (_native.IsClosed) {
            return rhino_status.missing;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class EdgeSlider {
    public static IO<EdgeSlider<TGeometry>> Open<TGeometry>(TGeometry geometry, Seq<ComponentIndex> components, double minimumEdgeLength) where TGeometry : GeometryBase
        => Scopes.Acquired(Scopes.Acquired(Calls.Copied(geometry)).Bind(own => IO.lift(() => Created(own, components, minimumEdgeLength))).Bracket())
            .Map(static native => new EdgeSlider<TGeometry>(native));

    private static Fin<NativeResource> Created(GeometryBase geometry, Seq<ComponentIndex> components, double minimumEdgeLength)
        => from valid in geometry.Within(components)
           from rows in Calls.Each(valid, (component, at) => (component.ComponentIndexType, geometry) switch {
               (ComponentIndexType.MeshTopologyEdge, Mesh) or (ComponentIndexType.SubdEdge, SubD) => Fin.Succ((Edge: Some(component.Index), Vertex: Option<int>.None)),
               (ComponentIndexType.MeshTopologyVertex, Mesh) or (ComponentIndexType.SubdVertex, SubD) => (Edge: Option<int>.None, Vertex: Some(component.Index)),
               (ComponentIndexType.MeshVertex, Mesh mesh) => (Edge: Option<int>.None, Vertex: Some(mesh.TopologyVertices.TopologyVertexIndex(component.Index))),
               (var kind, _) => Fault.Of(RhinoReason.Mismatched, kind, at),
           })
           let edges = rows.Choose(static row => row.Edge).Distinct().ToArray()
           let vertices = rows.Choose(static row => row.Vertex).Distinct().ToArray()
           from created in Native.Value<nint>(geometry.ObjectType, made => Created(geometry, edges, vertices, minimumEdgeLength, made), geometry, edges, vertices)
           select new NativeResource(created, static address => NativeMethods.rhino_edge_slider_destroy((rhino_edge_slider*)address));

    private static rhino_status Created(GeometryBase geometry, int[] edges, int[] vertices, double minimumEdgeLength, nint* made) {
        fixed (int* edge = edges, vertex = vertices) {
            return NativeMethods.rhino_edge_slider_create(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(geometry), edge, (nuint)edges.Length, vertex, (nuint)vertices.Length, minimumEdgeLength, (rhino_edge_slider**)made);
        }
    }
}
