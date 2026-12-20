using Rasm.RhinoCommon.Widgets.Drawing;
using System.Runtime.InteropServices.Marshalling;
using Microsoft.Win32.SafeHandles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EdgeSlide : IDomains<EdgeSlide> {
    public bool Across { get; init; } = true;
    public bool Absolute { get; init; }
    public double Smoothness { get; init; }
    public double Amount { get; init; }

    public static Seq<DomainRule<EdgeSlide>> Domains { get; } = [DomainRule.Of<EdgeSlide, double>(static slide => slide.Smoothness, static _ => Scale.Free.Within(0d, 1d))];

    internal rhino_edge_slide Lowered => new() { across = Across, absolute = Absolute, smoothness = Smoothness, amount = Amount };
}

public sealed record EdgeSlideRequest<TGeometry>(TGeometry Geometry, Seq<ComponentIndex> Components) : Request<(TGeometry Geometry, EdgeSlide Slide)>
    where TGeometry : GeometryBase {
    public EdgeSlide Slide { get; init; } = new();
    public Option<double> MinimumEdgeLength { get; init; }

    public IO<T> Within<T>(RhinoDoc doc, Func<EdgeSlider<TGeometry>, IO<T>> useSlider)
        => (from supported in IO.lift(() => Fault.Unless(Geometry is Mesh or SubD, RhinoReason.Mismatched, Geometry.ObjectType))
            from minimum in MinimumEdgeLength.Match(
                Some: static length => IO.pure(length),
                None: () => Tolerances.Read(doc, Space.Model).Map(static tolerances => tolerances.Absolute))
            from slider in EdgeSlider<TGeometry>.Open(Geometry, Components, minimum)
            from result in useSlider(slider)
            select result).Bracket().OnMainThread;

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<(TGeometry Geometry, EdgeSlide Slide), IO<T>> answered)
        => Within(doc, slider => IO.lift(() => Conversions.Present(Geometry.GetBoundingBox(accurate: true)))
            .Bind(bounds => new Stages<EdgeSlide, T>(Slide, slide => Staged(asked.Bind(static value => Done(value)), slider, bounds, slide, answered)) {
                Properties = Property.Derived<EdgeSlide>(),
            }.Ask(doc)));

    private Prompt<StageStep<EdgeSlide, T>> Staged<T>(
        Asked<StageStep<EdgeSlide, T>> asked, EdgeSlider<TGeometry> slider, Option<BoundingBox> bounds, EdgeSlide slide, Func<(TGeometry Geometry, EdgeSlide Slide), IO<T>> answered)
        => Prompt.Of(asked.Text, new PointRequest {
            Guide = new Guide { Constraint = new GuideConstraint.OnGeometry(Geometry) { PicksOffGeometry = true }, DrawBounds = bounds },
            Preview = Some((PointMove move) => new Widget(new WidgetPart(new Primitive.Built((move.At, slide), _ =>
                slider.Track(slide, move.At).Map(static tracked => tracked.Map<GeometryBase>(static sample => sample.Geometry).ToSeq()))))),
        }, pick => slider.Track(slide, pick.Point)
            .Bind(tracked => IO.lift(tracked.ToFin(Fault.Of(RhinoReason.Declined, pick.Point))))
            .Bind(tracked => answered((tracked.Geometry, tracked.Slide))).Bind(static value => Done(value))) with {
            Options = asked.Options,
            Accepts = asked.Accepts with {
                Nothing = asked.Accepts.Nothing
                    || Some(new NothingEntry<StageStep<EdgeSlide, T>>(Some(string.Create(LocalText.Culture, $"{slide.Amount}")), Applied(slider, slide, answered))),
                Values = asked.Accepts.Values.Add(AcceptedValue.Of(new Domain<double>.Measured(Scale.Free), amount => Applied(slider, slide with { Amount = amount }, answered))),
            },
            TransparentCommands = asked.TransparentCommands,
        };

    private static IO<StageStep<EdgeSlide, T>> Applied<T>(EdgeSlider<TGeometry> slider, EdgeSlide slide, Func<(TGeometry Geometry, EdgeSlide Slide), IO<T>> answered)
        => slider.Apply(slide).Bind(geometry => answered((geometry, slide))).Bind(static value => Done(value));

    private static IO<StageStep<EdgeSlide, T>> Done<T>(T value) => IO.pure<StageStep<EdgeSlide, T>>(new StageStep<EdgeSlide, T>.Done(value));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed unsafe class EdgeSlider<TGeometry> where TGeometry : GeometryBase {
    private readonly Handle _handle;

    private EdgeSlider(Handle handle) => _handle = handle;

    internal static IO<EdgeSlider<TGeometry>> Open(TGeometry geometry, Seq<ComponentIndex> components, double minimumEdgeLength)
        => Scopes.Acquired(IO.lift(() => Created(geometry, components, minimumEdgeLength))).Map(static handle => new EdgeSlider<TGeometry>(handle));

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

    public IO<Option<(TGeometry Geometry, EdgeSlide Slide, Point3d Point)>> Track(EdgeSlide slide, Point3d point)
        => IO.lift(() => Native.Value<rhino_edge_slide_track>(point, track => Held(slider => HostNative.rhino_edge_slider_track((rhino_edge_slider*)slider, point, slide.Lowered, track)))
            .Found.Bind(found => found.Traverse(track => {
                GeometryBase? adopted = Native.AdoptedGeometry((nint)track.geometry);
                return Conversions.Cast<TGeometry>(adopted, point)
                    .MapFail(error => Calls.Disposed(Seq(adopted)).Return(error))
                    .Map(geometry => (Geometry: geometry, Slide: slide with { Amount = track.slide.amount }, Point: track.point));
            }).As())).OnMainThread;

    public IO<TGeometry> Apply(EdgeSlide slide)
        => IO.lift(() => Native.Geometry<TGeometry>(slide, made => Held(slider => HostNative.rhino_edge_slider_apply((rhino_edge_slider*)slider, slide.Lowered, (void**)made)))).OnMainThread;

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

    private static rhino_status Created(GeometryBase geometry, int[] edges, int[] vertices, double minimumEdgeLength, nint* made) {
        fixed (int* edge = edges, vertex = vertices) {
            return HostNative.rhino_edge_slider_create(
                (void*)Interop.NativeGeometryConstPointer(geometry), edge, (nuint)edges.Length, vertex, (nuint)vertices.Length, minimumEdgeLength, (rhino_edge_slider**)made);
        }
    }

    private sealed class Handle : SafeHandleZeroOrMinusOneIsInvalid {
        public Handle(nint address) : base(ownsHandle: true) => SetHandle(address);

        protected override bool ReleaseHandle() {
            HostNative.rhino_edge_slider_destroy((rhino_edge_slider*)handle);
            return true;
        }
    }
}
