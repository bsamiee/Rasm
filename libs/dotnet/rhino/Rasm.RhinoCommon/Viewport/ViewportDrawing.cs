using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportDrawing {
    public Option<ObjectTarget> Objects { get; init; }

    public Option<uint> LevelOfDetail { get; init; }

    public Option<int> Samples { get; init; }

    public Option<Transform> ModelPose { get; init; }

    public Option<(int Mark, Transform Pose)> MarkedPose { get; init; }

    public Option<double> FrameRate { get; init; }

    public Option<bool> Downgrades { get; init; }

    public IO<T> During<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => Viewports.With(doc, target, row =>
            from found in Objects.Traverse(objects => objects.In(doc)).As()
            let flags = (Objects.IsSome ? rhino_viewport_flags.objects : default)
                | (LevelOfDetail.IsSome ? rhino_viewport_flags.level_of_detail : default)
                | (Samples.IsSome ? rhino_viewport_flags.samples : default)
                | (ModelPose.IsSome ? rhino_viewport_flags.model_pose : default)
                | (MarkedPose.IsSome ? rhino_viewport_flags.marked_pose : default)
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
                    model_pose = Conversions.Unset(ModelPose),
                    marked_pose = Conversions.Unset(MarkedPose.Map(static marked => marked.Pose)),
                    mark = Conversions.Unset(MarkedPose.Map(static marked => marked.Mark)),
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
        => Viewports.With(doc, target, row => IO.lift(() => Native.Value<uint>(target, rate => HostNative.rhino_viewport_frame_rate_read(doc.RuntimeSerialNumber, row.Id, rate))));
}
