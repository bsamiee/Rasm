using System.ComponentModel;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Views;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
[Description("What a viewport shows beside the model, whatever its display mode")]
public sealed partial class ViewportLook {
    public static readonly ViewportLook Grid = new(
        static viewport => viewport.ConstructionGridVisible, static (viewport, shown) => IO.lift(() => { viewport.ConstructionGridVisible = shown; }));

    public static readonly ViewportLook Axes = new(
        static viewport => viewport.ConstructionAxesVisible, static (viewport, shown) => IO.lift(() => { viewport.ConstructionAxesVisible = shown; }));

    public static readonly ViewportLook ConstructionZAxis = new(
        static viewport => Viewports.ReadInfo(viewport, static view => view.ShowConstructionZAxis),
        static (viewport, shown) => IO.lift(() => Viewports.WriteInfo(viewport, view => view.ShowConstructionZAxis = shown)));

    public static readonly ViewportLook WorldAxes = new(
        static viewport => viewport.WorldAxesVisible, static (viewport, shown) => IO.lift(() => { viewport.WorldAxesVisible = shown; }));

    public static readonly ViewportLook Wallpaper = new(
        static viewport => viewport.WallpaperVisible,
        static (viewport, shown) => Calls.Accepted(() => viewport.SetWallpaper(viewport.WallpaperFilename, viewport.WallpaperGrayscale, shown)));

    [UseDelegateFromConstructor]
    private partial bool Read(RhinoViewport viewport);

    [UseDelegateFromConstructor]
    private partial IO<Unit> Write(RhinoViewport viewport, bool shown);

    public Preference<bool> Of(RhinoDoc doc, ViewportTarget target) => Viewports.Member(doc, target, viewport => IO.lift(() => Read(viewport)), Write);
}

[Description("How a view is drawn while something runs, and as before once it has ended")]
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
                return DisplayNative.rhino_viewport_settings_add(session, &settings, handle);
            }
        });

    public static unsafe IO<uint> MeasuredRate(RhinoDoc doc, ViewportTarget target)
        => Viewports.With(doc, target, row => IO.lift(() => row.View.DisplayPipeline).Bind(pipeline => IO.lift(() => Native.Value<rhino_frame>(target,
                frame => DisplayNative.rhino_frame_read(
                    (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), RhinoMath.ZeroTolerance, draws: false, frame, pass: null, clip_planes: default), pipeline)
            .Map(static frame => frame.frames_per_second))));
}
