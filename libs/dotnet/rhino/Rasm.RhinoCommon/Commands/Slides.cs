using System.Drawing;
using System.Runtime.InteropServices.Marshalling;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.Display;
using Rhino.Input.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EdgeSlide(bool Across, bool Absolute, double Smoothness, double Amount) {
    internal rasm_rhino_edge_slide Lowered
        => new() { across = Across, absolute = Absolute, smoothness = Smoothness, amount = Amount };

    internal static EdgeSlide Of(rasm_rhino_edge_slide slide)
        => new(slide.across, slide.absolute, slide.smoothness, slide.amount);
}

public sealed record EdgeSlideRequest<TGeometry, T>(string Prompt, TGeometry Geometry, Seq<ComponentIndex> Components) : GetterRequest<GetPoint, T>(Prompt) where TGeometry : GeometryBase {
    public EdgeSlide Slide { get; init; } = new(Across: true, Absolute: false, Smoothness: 0d, Amount: 0d);
}

internal sealed record EdgeTrack<TGeometry>(Point3d At, EdgeSlide Slide, TGeometry Geometry) where TGeometry : GeometryBase;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class EdgeSlider : SafeHandleZeroOrMinusOneIsInvalid {
    private delegate rasm_rhino_status SliderEntry<T>(rasm_rhino_edge_slider* slider, T* result) where T : unmanaged;

    private EdgeSlider(nint created) : base(ownsHandle: true) => SetHandle(created);

    public static IO<EdgeSlider> Of(GeometryBase geometry, Seq<ComponentIndex> components, double minimumEdgeLength)
        => from sorted in IO.lift(
            from held in geometry.Within(components)
            from rows in Products.Each(held, (component, at) => (component.ComponentIndexType, geometry) switch {
                (ComponentIndexType.MeshTopologyEdge or ComponentIndexType.SubdEdge, _) => Fin.Succ((Edge: Some(component.Index), Vertex: Option<int>.None)),
                (ComponentIndexType.MeshTopologyVertex or ComponentIndexType.SubdVertex, _) => (Edge: Option<int>.None, Vertex: Some(component.Index)),
                (ComponentIndexType.MeshVertex, Mesh mesh) => (Edge: Option<int>.None, Vertex: Some(mesh.TopologyVertices.TopologyVertexIndex(component.Index))),
                (var kind, _) => Fault.Of(RhinoReason.Mismatched, kind, at),
            })
            select (Edges: rows.Map(static row => row.Edge).Somes(), Vertices: rows.Map(static row => row.Vertex).Somes()))
           from created in Native.Call<nint>(geometry.ObjectType, (_, made) => {
               fixed (int* edges = sorted.Edges.AsSpan(), vertices = sorted.Vertices.AsSpan()) {
                   rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_edge_slider_create(
                       (void*)Interop.NativeGeometryConstPointer(geometry), edges, (nuint)sorted.Edges.Count, vertices, (nuint)sorted.Vertices.Count, minimumEdgeLength, (rasm_rhino_edge_slider**)made);
                   GC.KeepAlive(geometry);
                   return status;
               }
           })
           select new EdgeSlider(created);

    public IO<EdgeTrack<TGeometry>> Track<TGeometry>(EdgeSlide slide, Point3d point) where TGeometry : GeometryBase
        => (from tracked in Native.Call<rasm_rhino_edge_slider_track_result>(point,
             (_, made) => WhileOpen(made, (slider, result) => NativeMethods.rasm_rhino_modeling_edge_slider_track(slider, point, slide.Lowered, result)))
            from typed in IO.lift(() => {
                GeometryBase? geometry = Interop.CreateFromNativePointer((nint)tracked.geometry);
                return Conversions.Cast<TGeometry>(geometry, point).BindFail(Fin<TGeometry> (error) => {
                    geometry?.Dispose();
                    return error;
                });
            })
            select new EdgeTrack<TGeometry>(tracked.point, EdgeSlide.Of(tracked.slide), typed)).Uninterruptible();

    public IO<TGeometry> Slide<TGeometry>(EdgeSlide slide) where TGeometry : GeometryBase
        => Native.Made<TGeometry>(slide, (_, made) => WhileOpen(made, (slider, result) => NativeMethods.rasm_rhino_modeling_edge_slider_slide(slider, slide.Lowered, (void**)result)));

    private rasm_rhino_status WhileOpen<T>(T* result, SliderEntry<T> entry) where T : unmanaged {
        SafeHandleMarshaller<EdgeSlider>.ManagedToUnmanagedIn held = new();
        try {
            held.FromManaged(this);
            return entry((rasm_rhino_edge_slider*)held.ToUnmanaged(), result);
        } catch (ObjectDisposedException) when (IsClosed) {
            return rasm_rhino_status.missing;
        } finally {
            held.Free();
        }
    }

    protected override bool ReleaseHandle() {
        NativeMethods.rasm_rhino_modeling_edge_slider_destroy((rasm_rhino_edge_slider*)handle);
        return true;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Getters {
    [SupportedOSPlatform("macos27.0")]
    public static IO<T> Slide<TGeometry, T>(RhinoDoc doc, EdgeSlideRequest<TGeometry, T> request, Func<TGeometry, EdgeSlide, IO<T>> slid) where TGeometry : GeometryBase
        => (from draw in IO.lift(request.Geometry switch {
            Mesh => Fin.Succ<Action<DisplayPipeline, TGeometry, Color>>(static (display, mesh, color) => display.DrawMeshWires((Mesh)(GeometryBase)mesh, color)),
            SubD => Fin.Succ<Action<DisplayPipeline, TGeometry, Color>>(static (display, subd, color) => display.DrawSubDWires((SubD)(GeometryBase)subd, color, thickness: 1f)),
            var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType),
        })
            from tolerances in Tolerances.Read(doc, Space.Model)
            from slider in Products.Acquired(EdgeSlider.Of(request.Geometry, request.Components, tolerances.Absolute))
            from scope in IO.env
            from preview in IO.lift(static () => Ref(Option<Owned<EdgeTrack<TGeometry>>>.None))
            from color in RhinoTheme.InViewport(WidgetStyleSheet.Feedback)
            from bounds in IO.lift(() => Conversions.Present(request.Geometry.GetBoundingBox(accurate: true)))
            let guide = new PointGuide {
                Constraint = Some<DragConstraint>(new DragConstraint.OnGeometry(request.Geometry)),
                Permits = DragPermits.Standard | DragPermits.OffObject,
                DrawBounds = bounds,
            }
            from value in Stages<EdgeSlide, T>(request.Slide, (slide, transitions) => Products.Clear(preview) >> Point(
                doc,
                Prompted(request, slide, transitions, chosen => slider.Slide<TGeometry>(chosen).Bind(geometry => slid(geometry, chosen)).Bind(transitions.Done)) with {
                    Guide = guide,
                    Handlers = [
                        PointHandler.MouseMove(args => Conversions.Present(args.Point).Match(
                            Some: point => Products.Replace(preview,
                                Products.Acquired(slider.Track<TGeometry>(slide, point), static tracked => IO.lift(tracked.Geometry.Dispose))).Map(unit)
                                | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> { Reason: var reason }
                                    && reason == RhinoReason.Declined, _ => Products.Clear(preview)),
                            None: () => Products.Clear(preview)).Scoped(scope)),
                        PointHandler.DynamicDraw(args => IO.lift(() => preview.Value.Iter(shown => {
                            args.Display.DrawPoint(shown.Value.At, color);
                            draw(args.Display, shown.Value.Geometry, color);
                        }))),
                    ],
                },
                pick => slider.Track<TGeometry>(slide, pick.Pick.Point).Bind(tracked => slid(tracked.Geometry, tracked.Slide)).Bind(transitions.Done)))
            select value).Bracket();

    private static PointRequest<StageStep<EdgeSlide, T>> Prompted<TGeometry, T>(
        EdgeSlideRequest<TGeometry, T> request, EdgeSlide slide, StageTransitions<EdgeSlide, T> transitions, Func<EdgeSlide, IO<StageStep<EdgeSlide, T>>> committed) where TGeometry : GeometryBase
        => new(request.Prompt) {
            Accept = request.Accept.Bind(transitions.Done) with {
                Nothing = request.Accept.Nothing.Map(entry => entry.Bind(transitions.Done))
                    | Some(new NothingEntry<StageStep<EdgeSlide, T>>(Some(string.Create(LocalText.Culture, $"{slide.Amount}")), committed(slide))),
                Number = request.Accept.Number.Map(entry => entry.Bind(transitions.Done))
                    | Some<NumberEntry<StageStep<EdgeSlide, T>>>(new NumberEntry<StageStep<EdgeSlide, T>>.Plain(Zero: true, amount => committed(slide with { Amount = amount }))),
            },
            Options = request.Options.Map(option => option.Bind(transitions.Done)) + Seq(
                OptionSpec.Of("Direction", OptionType.Toggle(new LabelPair("Along", "Across")), slide.Across, across => transitions.Replace(slide with { Across = across })),
                OptionSpec.Of("OffsetMode", OptionType.Toggle(new LabelPair("Proportional", "Absolute")), slide.Absolute, absolute => transitions.Replace(slide with { Absolute = absolute })),
                OptionSpec.Of(nameof(EdgeSlide.Smoothness), OptionType.Number(Some(0d), Some(1d)), slide.Smoothness, smoothness => transitions.Replace(slide with { Smoothness = smoothness }))),
            Configure = request.Configure,
        };
}
