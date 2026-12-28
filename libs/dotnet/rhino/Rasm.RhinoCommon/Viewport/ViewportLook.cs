using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ViewportLook {
    public static readonly ViewportLook Grid = new(
        static viewport => IO.lift(() => viewport.ConstructionGridVisible),
        static (viewport, value) => IO.lift(() => { viewport.ConstructionGridVisible = value; }));

    public static readonly ViewportLook Axes = new(
        static viewport => IO.lift(() => viewport.ConstructionAxesVisible),
        static (viewport, value) => IO.lift(() => { viewport.ConstructionAxesVisible = value; }));

    public static readonly ViewportLook ConstructionZAxis = new(
        static viewport => use(() => new ViewInfo(viewport)).Map(static view => view.ShowConstructionZAxis).Bracket(),
        ConstructionPlanes.ShowZAxis);

    public static readonly ViewportLook WorldAxes = new(
        static viewport => IO.lift(() => viewport.WorldAxesVisible),
        static (viewport, value) => IO.lift(() => { viewport.WorldAxesVisible = value; }));

    public static readonly ViewportLook Wallpaper = new(
        static viewport => IO.lift(() => viewport.WallpaperVisible),
        static (viewport, value) => Calls.Accepted(() => viewport.SetWallpaper(viewport.WallpaperFilename, viewport.WallpaperGrayscale, value)));

    [UseDelegateFromConstructor]
    internal partial IO<bool> Read(RhinoViewport viewport);

    [UseDelegateFromConstructor]
    internal partial IO<Unit> Write(RhinoViewport viewport, bool value);

    public Preference<bool> Of(RhinoDoc doc, ViewportTarget target) => Viewports.Member(doc, target, Read, Write);
}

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
                frame => HostNative.rhino_frame_read(
                    (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), RhinoMath.ZeroTolerance, draws: false, frame, pass: null, clip_planes: default), pipeline)
            .Map(static frame => frame.frames_per_second))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ViewportClipping {
    public static IO<Seq<(ViewportTarget Target, HashSet<Guid> Planes)>> Read(RhinoDoc doc, ViewportSet set)
        => Viewports.Resolve(doc, set).Map(rows => rows.Map(row => (row.Target, Linked(doc, row))).Strict()).Bracket().OnMainThread;

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet set, Func<ViewportTarget, HashSet<Guid>, HashSet<Guid>> change, Redraw redraw)
        => Commits.Drawn(doc, redraw, Viewports.Resolve(doc, set).Bind(rows => Planned(doc, rows, change)).Bracket()).OnMainThread;

    public static Preference<ViewSectionBehavior> SectionBehavior(RhinoDoc doc, ViewportTarget target)
        => Viewports.Member(doc, target, static viewport => use(() => new ViewInfo(viewport)).Map(static view => view.SectionBehavior).Bracket(), SetSectionBehavior);

    internal static IO<Unit> SetSectionBehavior(RhinoViewport viewport, ViewSectionBehavior behavior)
        => IO.lift(() => Conversions.Known(behavior)).Bind(valid => IO.lift(() => {
            ignore(Interop.NativeNonConstPointer(viewport));
            using ViewInfo view = new(viewport);
            view.SectionBehavior = valid;
        })).OnMainThread;

    internal static HashSet<Guid> Linked(RhinoDoc doc, ViewportRef row)
        => toHashSet(Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(row.Viewport, includeHidden: true)).Map(static clip => clip.Id));

    internal static IO<Unit> Restore(RhinoDoc doc, ViewportRef row, HashSet<Guid> planes)
        => Planned(doc, Seq(row), (_, _) => planes).Map(unit);

    private static IO<Seq<Guid>> Planned(RhinoDoc doc, Seq<ViewportRef> rows, Func<ViewportTarget, HashSet<Guid>, HashSet<Guid>> change)
        => (from edits in IO.lift(() => rows.Bind(row => {
            HashSet<Guid> current = Linked(doc, row);
            HashSet<Guid> wanted = change(row.Target, current);
            return toSeq(wanted - current).Map(plane => (Plane: plane, Viewport: row.Id, Enable: true))
                + toSeq(current - wanted).Map(plane => (Plane: plane, Viewport: row.Id, Enable: false));
        }).Strict())
            let byPlane = edits.ToLookup(static edit => edit.Plane)
            let target = new ObjectTarget.Ids(toSeq(byPlane.Select(static edits => edits.Key)))
            from found in target.In(doc)
            from planes in IO.lift(Calls.Each(found, static (obj, _) => Conversions.Cast<ClippingPlaneObject>(obj, obj.Id)))
            from changed in planes.IsEmpty ? IO.pure(Seq<Guid>()) : Commits.Write(doc, planes.MapM(plane =>
                Assigned(plane, byPlane[plane.Id].Aggregate(toHashSet(plane.ClippingPlaneGeometry.ViewportIds()), static (ids, edit) =>
                    edit.Enable ? ids.Add(edit.Viewport) : ids.Remove(edit.Viewport))).Map(_ => plane.Id)))
            select changed).OnMainThread;

    private static IO<Unit> Assigned(ClippingPlaneObject plane, HashSet<Guid> viewports)
        => IO.lift(() => plane.ClippingPlaneGeometry).Bind(surface => unless(toHashSet(surface.ViewportIds()) == viewports,
            EditStage.InPlace<ClippingPlaneSurface>().Apply(surface, [ClippingPlanes.Viewports(toSeq(viewports))])
                .Bind(_ => Calls.Accepted(plane.CommitChanges))).As());
}
