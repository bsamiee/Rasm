using System.Runtime.InteropServices.Marshalling;
using Microsoft.Win32.SafeHandles;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeSlide : IDomains<EdgeSlide> {
    public bool Across { get; init; } = true;
    public bool Absolute { get; init; }
    public double Smoothness { get; init; }
    public double Amount { get; init; }

    public static Seq<DomainRule<EdgeSlide>> Domains { get; } = [DomainRule.Of<EdgeSlide, double>(static slide => slide.Smoothness, static _ => Scale.Free.Within(0d, 1d))];

    internal rhino_edge_slide Lowered => new() { across = Across, absolute = Absolute, smoothness = Smoothness, amount = Amount };
}

public sealed unsafe class EdgeSlider<TGeometry> where TGeometry : GeometryBase {
    private sealed class Handle : SafeHandleZeroOrMinusOneIsInvalid {
        public Handle(nint address) : base(ownsHandle: true) => SetHandle(address);

        protected override bool ReleaseHandle() {
            ModelingNative.rhino_edge_slider_destroy((rhino_edge_slider*)handle);
            return true;
        }
    }

    private readonly Handle _handle;

    private EdgeSlider(Handle handle) => _handle = handle;

    public static IO<EdgeSlider<TGeometry>> Open(TGeometry geometry, Seq<ComponentIndex> components, double minimumEdgeLength)
        => Scopes.Acquired(Scopes.Acquired(Calls.Copied(geometry)).Bind(own => IO.lift(() => Created(own, components, minimumEdgeLength))).Bracket())
            .Map(static handle => new EdgeSlider<TGeometry>(handle));

    private static Fin<Handle> Created(TGeometry geometry, Seq<ComponentIndex> components, double minimumEdgeLength)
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
           select new Handle(created);

    private static rhino_status Created(GeometryBase geometry, int[] edges, int[] vertices, double minimumEdgeLength, nint* made) {
        fixed (int* edge = edges, vertex = vertices) {
            return ModelingNative.rhino_edge_slider_create(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(geometry), edge, (nuint)edges.Length, vertex, (nuint)vertices.Length, minimumEdgeLength, (rhino_edge_slider**)made);
        }
    }

    public IO<Option<(TGeometry Geometry, EdgeSlide Slide, Point3d Point)>> Track(EdgeSlide slide, Point3d point) => IO.lift(() => Slid(slide, point).Found).OnMainThread;

    public IO<TGeometry> Apply(EdgeSlide slide) => IO.lift(() => Slid(slide, None).Map(static made => made.Geometry)).OnMainThread;

    private Fin<(TGeometry Geometry, EdgeSlide Slide, Point3d Point)> Slid(EdgeSlide slide, Option<Point3d> toward)
        => Native.Value<rhino_edge_slide_result>(slide, result => Native.Sent<Point3d, rhino_status>(toward, point =>
                Held(slider => ModelingNative.rhino_edge_slider_slide((rhino_edge_slider*)slider, slide.Lowered, point, result))))
            .Bind(made => {
                GeometryBase? adopted = Native.AdoptedGeometry((nint)made.geometry);
                return Conversions.Cast<TGeometry>(adopted, slide)
                    .MapFail(error => Calls.Disposed(Seq(adopted)).Return(error))
                    .Map(geometry => (Geometry: geometry, Slide: slide with { Amount = made.amount }, Point: made.point));
            });

    private rhino_status Held(Func<nint, rhino_status> call) {
        SafeHandleMarshaller<Handle>.ManagedToUnmanagedIn held = new();
        try {
            held.FromManaged(_handle);
            return call(held.ToUnmanaged());
        } catch (ObjectDisposedException) when (_handle.IsClosed) {
            return rhino_status.missing;
        } finally {
            held.Free();
        }
    }
}
