using System.Runtime.InteropServices.Marshalling;
using Microsoft.Win32.SafeHandles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SlideDirection { Along, Across }

public enum SlideOffset { Proportional, Absolute }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EdgeSlide(SlideDirection Direction, SlideOffset Offset, double Smoothness, double Amount) : IDomains<EdgeSlide> {
    public static Seq<DomainRule<EdgeSlide>> Domains { get; } = [DomainRule.Of<EdgeSlide, double>(static slide => slide.Smoothness, static _ => Scale.Free.Within(0d, 1d))];

    internal rasm_rhino_edge_slide Lowered
        => new() { across = Direction is SlideDirection.Across, absolute = Offset is SlideOffset.Absolute, smoothness = Smoothness, amount = Amount };

    internal static EdgeSlide Of(rasm_rhino_edge_slide slide)
        => new(slide.across ? SlideDirection.Across : SlideDirection.Along, slide.absolute ? SlideOffset.Absolute : SlideOffset.Proportional, slide.smoothness, slide.amount);
}

public sealed record SlidEdges<TGeometry>(TGeometry Geometry, EdgeSlide Slide) where TGeometry : GeometryBase;

public sealed record EdgeSlideRequest<TGeometry>(TGeometry Geometry, Seq<ComponentIndex> Components) : Request<SlidEdges<TGeometry>> where TGeometry : GeometryBase {
    public EdgeSlide Slide { get; init; } = new(SlideDirection.Across, SlideOffset.Proportional, Smoothness: 0d, Amount: 0d);

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<SlidEdges<TGeometry>, IO<T>> answered)
        => (from slid in IO.lift(Geometry switch {
            Mesh or SubD => Fin.Succ(Geometry),
            var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType),
        })
            from tolerances in Tolerances.Read(doc, Space.Model)
            from slider in Products.Acquired(IO.lift(() => EdgeSlider.Of(slid, Components, tolerances.Absolute)))
            from bounds in IO.lift(() => Conversions.Present(slid.GetBoundingBox(accurate: true)))
            from answer in new Stages<EdgeSlide, T>(Slide, slide => Staged(asked.Bind(static value => Done(value)), slider, bounds, slide, answered)) {
                Properties = Property.Derived<EdgeSlide>(),
            }.Ask(doc)
            select answer).Bracket();

    private Prompt<StageStep<EdgeSlide, T>> Staged<T>(
        Asked<StageStep<EdgeSlide, T>> asked, EdgeSlider slider, Option<BoundingBox> bounds, EdgeSlide slide, Func<SlidEdges<TGeometry>, IO<T>> answered)
        => Prompt.Of(asked.Text, new PointRequest {
            Guide = new Guide { Constraint = new GuideConstraint.OnGeometry(Geometry) { PicksOffGeometry = true }, DrawBounds = bounds },
            Preview = move => new Widget(new WidgetPart(new Primitive.Built((move.At, slide), _ =>
                IO.lift(() => slider.Tracked<TGeometry>(slide, move.At)).Map(static tracked => Seq<GeometryBase>(tracked.Geometry)).OnMainThread))),
        }, pick => IO.lift(() => slider.Tracked<TGeometry>(slide, pick.Point)).Bind(tracked => answered(new SlidEdges<TGeometry>(tracked.Geometry, tracked.Slide)).Bind(static value => Done(value)))) with {
            Options = asked.Options,
            Accepts = asked.Accepts with {
                Nothing = asked.Accepts.Nothing || Some(new NothingEntry<StageStep<EdgeSlide, T>>(Some(string.Create(LocalText.Culture, $"{slide.Amount}")), Applied(slider, slide, answered))),
                Values = asked.Accepts.Values.Add(AcceptedValue<StageStep<EdgeSlide, T>>.Of(new Domain<double>.Measured(Scale.Free), amount => Applied(slider, slide with { Amount = amount }, answered))),
            },
            TransparentCommands = asked.TransparentCommands,
        };

    private static IO<StageStep<EdgeSlide, T>> Applied<T>(EdgeSlider slider, EdgeSlide slide, Func<SlidEdges<TGeometry>, IO<T>> answered)
        => IO.lift(() => slider.Slid<TGeometry>(slide)).Bind(geometry => answered(new SlidEdges<TGeometry>(geometry, slide))).Bind(static value => Done(value));

    private static IO<StageStep<EdgeSlide, T>> Done<T>(T value) => IO.pure<StageStep<EdgeSlide, T>>(new StageStep<EdgeSlide, T>.Done(value));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class EdgeSlider : SafeHandleZeroOrMinusOneIsInvalid {
    private EdgeSlider(nint created) : base(ownsHandle: true) => SetHandle(created);

    public static Fin<EdgeSlider> Of(GeometryBase geometry, Seq<ComponentIndex> components, double minimumEdgeLength)
        => from rows in Products.Each(components, (component, at) => (component.ComponentIndexType, geometry) switch {
            (ComponentIndexType.MeshTopologyEdge or ComponentIndexType.SubdEdge, _) => Fin.Succ((Edge: Some(component.Index), Vertex: Option<int>.None)),
            (ComponentIndexType.MeshTopologyVertex or ComponentIndexType.SubdVertex, _) => (Edge: Option<int>.None, Vertex: Some(component.Index)),
            (ComponentIndexType.MeshVertex, Mesh mesh) => (Edge: Option<int>.None, Vertex: Some(mesh.TopologyVertices.TopologyVertexIndex(component.Index))),
            (var kind, _) => Fault.Of(RhinoReason.Mismatched, kind, at),
        })
           let edges = rows.Choose(static row => row.Edge).ToArray()
           let vertices = rows.Choose(static row => row.Vertex).ToArray()
           from created in Native.Value<nint>(geometry.ObjectType, made => Created(geometry, edges, vertices, minimumEdgeLength, made), geometry, edges, vertices)
           select new EdgeSlider(created);

    public Fin<(Point3d At, EdgeSlide Slide, TGeometry Geometry)> Tracked<TGeometry>(EdgeSlide slide, Point3d point) where TGeometry : GeometryBase
        => Native.Value<rasm_rhino_edge_slide_track>(point, track => Held(slider => HostNative.rasm_rhino_edge_slider_track((rasm_rhino_edge_slider*)slider, point, slide.Lowered, track)))
            .Bind(track => Conversions.Cast<TGeometry>(Interop.CreateFromNativePointer((nint)track.geometry), point)
                .Map(geometry => (At: track.point, Slide: EdgeSlide.Of(track.slide), Geometry: geometry)));

    public Fin<TGeometry> Slid<TGeometry>(EdgeSlide slide) where TGeometry : GeometryBase
        => Native.Geometry<TGeometry>(slide, made => Held(slider => HostNative.rasm_rhino_edge_slider_apply((rasm_rhino_edge_slider*)slider, slide.Lowered, (void**)made)));

    private rasm_rhino_status Held(Func<nint, rasm_rhino_status> call) {
        SafeHandleMarshaller<EdgeSlider>.ManagedToUnmanagedIn held = new();
        try {
            held.FromManaged(this);
            return call(held.ToUnmanaged());
        } catch (ObjectDisposedException) when (IsClosed) {
            return rasm_rhino_status.missing;
        } finally {
            held.Free();
        }
    }

    private static rasm_rhino_status Created(GeometryBase geometry, int[] edges, int[] vertices, double minimumEdgeLength, nint* made) {
        fixed (int* edge = edges, vertex = vertices) {
            return HostNative.rasm_rhino_edge_slider_create(
                (void*)Interop.NativeGeometryConstPointer(geometry), edge, (nuint)edges.Length, vertex, (nuint)vertices.Length, minimumEdgeLength, (rasm_rhino_edge_slider**)made);
        }
    }

    protected override bool ReleaseHandle() {
        HostNative.rasm_rhino_edge_slider_destroy((rasm_rhino_edge_slider*)handle);
        return true;
    }
}
