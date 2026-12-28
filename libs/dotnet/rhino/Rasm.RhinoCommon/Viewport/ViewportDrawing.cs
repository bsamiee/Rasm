using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportDrawing {
    public Option<ObjectTarget> Objects { get; init; }

    public Option<uint> LevelOfDetail { get; init; }

    public Option<int> Samples { get; init; }

    public Option<Transform> ModelTransform { get; init; }

    public Option<(int Mark, Transform Transform)> MarkedObject { get; init; }

    public Option<double> FrameRate { get; init; }

    public Option<bool> Downgrades { get; init; }

    public IO<T> During<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => Viewports.With(doc, target, row =>
            from found in Objects.Traverse(objects => objects.In(doc)).As()
            let flags = (Objects.IsSome ? rhino_viewport_flags.objects : default)
                | (LevelOfDetail.IsSome ? rhino_viewport_flags.level_of_detail : default)
                | (Samples.IsSome ? rhino_viewport_flags.samples : default)
                | (ModelTransform.IsSome ? rhino_viewport_flags.model_xform : default)
                | (MarkedObject.IsSome ? rhino_viewport_flags.marked_object_xform : default)
                | (FrameRate.IsSome ? rhino_viewport_flags.frame_rate : default)
                | (Downgrades.IsSome ? rhino_viewport_flags.downgrade : default)
            let serial = doc.RuntimeSerialNumber
            let pinned = found.ToSeq().Flatten().Map(held => new rhino_object { document = serial, id = held.Id }).Strict()
            from applied in when(flags is not rhino_viewport_flags.none, Applied(serial, row.Id, pinned, flags).Map(unit)).As()
            from value in body
            select value);

    private unsafe IO<rhino_handle> Applied(uint document, Guid viewport, Seq<rhino_object> objects, rhino_viewport_flags flags)
        => Native.Acquire(viewport, (session, handle) => {
            fixed (rhino_object* pinned = objects.AsSpan()) {
                rhino_viewport_settings settings = new() {
                    document = document,
                    viewport = viewport,
                    objects = pinned,
                    object_count = (nuint)objects.Count,
                    model_xform = Conversions.Unset(ModelTransform),
                    marked_object_xform = Conversions.Unset(MarkedObject.Map(static marked => marked.Transform)),
                    mark = Conversions.Unset(MarkedObject.Map(static marked => marked.Mark)),
                    level_of_detail = Conversions.Unset(LevelOfDetail),
                    frame_rate = Conversions.Unset(FrameRate),
                    samples = Conversions.Unset(Samples),
                    flags = flags,
                    downgrade = Downgrades.IfNone(noneValue: false),
                };
                return HostNative.rhino_viewport_settings_add(session, &settings, handle);
            }
        });

    public static unsafe IO<uint> MeasuredRate(RhinoDoc doc, ViewportTarget target)
        => Viewports.With(doc, target, row => IO.lift(() => row.View.DisplayPipeline).Bind(pipeline => IO.lift(() => Native.Value<rhino_frame>(target,
                frame => HostNative.rhino_frame_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), RhinoMath.ZeroTolerance, frame, pass: null), pipeline)
            .Map(static frame => frame.frames_per_second))));
}
