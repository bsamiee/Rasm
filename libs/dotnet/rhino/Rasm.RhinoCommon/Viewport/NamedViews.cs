using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record RestorePacing {
    public sealed record Immediate(bool MatchAspect = false) : RestorePacing;

    public sealed record ConstantSpeed(double UnitsPerFrame, NodaTime.Duration Delay) : RestorePacing;

    public sealed record ConstantTime(int Frames, NodaTime.Duration Delay) : RestorePacing;

    internal Fin<Unit> Restore(NamedViewTable table, int index, ViewInfo stored, RhinoViewport viewport)
        => this switch {
            Immediate { MatchAspect: true } =>
                from view in Optional(viewport.ParentView).Filter(parent => parent.MainViewport.Id == viewport.Id).ToFin(Fault.Of(RhinoReason.Unsupported, viewport.Id))
                from aspect in Conversions.Present(stored.Viewport.FrustumAspect).Filter(static ratio => ratio is > 0d and < double.PositiveInfinity)
                    .ToFin(Fault.Of(RhinoReason.Invalid, stored.Name))
                let port = viewport.Size
                let fitted = new Size(
                    (int)double.Round(double.Min(port.Width, port.Height * aspect), MidpointRounding.AwayFromZero),
                    (int)double.Round(double.Min(port.Height, port.Width / aspect), MidpointRounding.AwayFromZero))
                from sized in fitted == port ? unit : Viewports.Resize(view, fitted)
                from restored in Fault.Unless(table.Restore(index, viewport), RhinoReason.Declined, index)
                select restored,
            Immediate => Fault.Unless(table.Restore(index, viewport), RhinoReason.Declined, index),
            ConstantSpeed { UnitsPerFrame: var units, Delay: var delay } => Animated(index, delay, units,
                milliseconds => table.RestoreAnimatedConstantSpeed(index, viewport, units, milliseconds)),
            ConstantTime { Frames: var frames, Delay: var delay } => Animated(index, delay, frames,
                milliseconds => table.RestoreAnimatedConstantTime(index, viewport, frames, milliseconds)),
        };

    private Fin<Unit> Animated(int index, NodaTime.Duration delay, double step, Func<int, bool> restore)
        => from paced in Fault.Unless(step is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, this)
           from milliseconds in Conversions.Whole(delay, NodaTime.Duration.FromMilliseconds(1))
           from restored in Fault.Unless(restore(milliseconds), RhinoReason.Declined, index)
           select restored;
}

public sealed record NamedViewState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => NamedViews.Rows(doc, static view => IO.pure<NamedState>(NamedViews.State(view)))) {
        Hold = static (doc, viewports) => NamedViews.Held(doc, ViewportSet.Of(viewports)),
        Importing = Some<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>>(NamedViews.Merged),
    };

    [Description("Saves what this viewport shows. With neither a source nor a camera, the stored view is saved again")]
    public Option<ViewportTarget> Source { get; init; }

    public Option<CameraView> Camera { get; init; }

    [Description("Changes the view before it is stored")]
    public Func<ViewInfo, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    public ViewportSet Viewports { get; init; } = new ViewportTarget.Active();

    public RestorePacing Pacing { get; init; } = new RestorePacing.Immediate();

    public HostSetting Projection { get; init; }

    public HostSetting ConstructionPlane { get; init; }

    public HostSetting ClippingPlanes { get; init; }

    public HostSetting DisplayMode { get; init; }

    protected override IO<Unit> SaveCore(RhinoDoc doc) => NamedViews.Saved(doc, this);

    protected override IO<Unit> RestoreCore(RhinoDoc doc) => NamedViews.Restored(doc, this);

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to) => Calls.Accepted(() => doc.NamedViews.Rename(from, to));

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => NamedViews.Deleted(doc, Name);

    protected override IO<Unit> ArchiveCore(RhinoDoc doc, File3dm archive) => NamedViews.Read(doc, Name, view => IO.lift(() => archive.AllNamedViews.Add(view)));

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => NamedViews.Held(doc, Viewports);

    [Description("Moves, turns or scales the stored view with the model around it")]
    public IO<Unit> TransformBy(RhinoDoc doc, Transform xform) => Edited(doc, NamedViews.Transformed(doc, this, xform), new Redraw.AllViews(Deferred: true));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class NamedViews {

    // --- [ROWS]

    [Description("Finds the named view a viewport shows")]
    public static IO<Option<NamedViewState>> Current(RhinoDoc doc, Guid viewport)
        => Viewports.With(doc, new ViewportTarget.Id(viewport), row =>
            from shown in CameraSource.Read(doc, row)
            let space = Viewports.SpaceIn(Some(row.Viewport))
            from tolerances in Tolerances.Read(doc, space)
            from matched in IO.lift(() => Matched(doc, row.Viewport, shown, space, tolerances))
            select matched);

    public static IO<TValue> Read<TValue>(RhinoDoc doc, string name, Func<ViewInfo, IO<TValue>> read)
        => Find(doc, name).Bind(index => use(Snapshot(doc, index)).Bind(read).Bracket()).OnMainThread;

    public static IO<TValue> Read<TValue>(RhinoDoc doc, Guid id, string lastName, Func<ViewInfo, IO<TValue>> read)
        => Find(doc, lastName, Some(id)).Bind(index => use(Snapshot(doc, index)).Bind(read).Bracket()).OnMainThread;

    public static IO<Seq<TValue>> Read<TValue>(RhinoDoc doc, Seq<Guid> ids, Func<ViewInfo, IO<TValue>> read) {
        HashSet<Guid> requested = toHashSet(ids);
        return from rows in Rows(doc, view => Identified(view).Filter(requested.Contains).Match(
                   Some: id => read(view).Map(value => Some((id, value))),
                   None: static () => IO.pure(Option<(Guid, TValue)>.None)))
               let values = toHashMap(rows.Somes())
               from resolved in IO.lift(ids.Traverse(id => values.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As())
               select resolved;
    }

    internal static IO<int> Find(RhinoDoc doc, string name, Option<Guid> identity = default)
        => IO.lift(() => {
            NamedViewTable table = doc.NamedViews;
            Option<int> named = Conversions.Present(table.FindByName(name));
            return identity.Match(
                Some: id => (named.Filter(index => Matches(table, index, id))
                    || toSeq(Range(0, table.Count)).Find(index => Matches(table, index, id)))
                    .ToFin(Fault.Of(RhinoReason.Missing, id)),
                None: () => named.ToFin(Fault.Of(RhinoReason.Missing, name)));
        }).OnMainThread;

    private static bool Matches(NamedViewTable table, int index, Guid id) {
        using ViewInfo view = table[index];
        return Identified(view) == Some(id);
    }

    internal static IO<Seq<T>> Rows<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read)
        => IO.lift(() => toSeq(Range(0, doc.NamedViews.Count)))
            .Bind(indices => indices.MapM(index => use(Calls.Of(() => doc.NamedViews[index])).Bind(read).Bracket())).OnMainThread;

    private static Option<Guid> Identified(ViewInfo view) => Conversions.Present(view.NamedViewId) || Conversions.Present(view.Viewport.Id);

    internal static NamedViewState State(ViewInfo view) => new(view.Name) { Id = Identified(view) };

    private static Option<NamedViewState> Matched(RhinoDoc doc, RhinoViewport viewport, CameraView camera, Space space, Tolerances tolerances) {
        using ViewInfo live = new(viewport);
        NamedViewTable table = doc.NamedViews;
        Option<NamedViewState> Match(int index) {
            using ViewInfo? view = table[index];
            return view is not null && (view.ViewType is ViewType.PageView) == (space == Space.Page)
                ? CameraSource.Viewed(view, doc).ToOption().Filter(stored => camera.Matches(stored, tolerances)).Map(_ => State(view))
                : None;
        }

        Option<NamedViewState> identity = Conversions.Present(live.NamedViewId).Bind(id => Conversions.Present(table.FindByName(live.Name))
            .Filter(index => Matches(table, index, id)).Bind(Match)
            || Range(0, table.Count).Where(index => Matches(table, index, id)).Select(Match).FirstOrDefault());
        return identity || (Range(0, table.Count).SelectMany(index => Match(index).ToSeq()).Take(2).ToArray() switch {
            [NamedViewState state] => Some(state),
            _ => None,
        });
    }

    // --- [WRITES]

    internal static IO<Unit> Saved(RhinoDoc doc, NamedViewState state)
        => state.Source.Match(
            Some: target => Viewports.With(doc, target, row =>
                (from copy in use(() => new RhinoViewport(row.Viewport))
                 from posed in state.Camera.Traverse(camera => IO.lift(() => Posed(copy, camera.In(Viewports.Units(doc, Some(row.Viewport)))))).As()
                 from saved in Staged(doc, state.Name, IO.lift(() => new ViewInfo(copy)), state.Stage)
                 select saved).Bracket()),
            None: () => Staged(doc, state.Name, state.Camera.Match(
                Some: camera => IO.lift(() => camera.In(doc.ModelUnits).Info()),
                None: () => Find(doc, state.Name).Bind(index => Snapshot(doc, index))), state.Stage));

    private static Fin<Unit> Posed(RhinoViewport copy, CameraView camera) {
        bool locked = copy.LockedProjection;
        copy.LockedProjection = false;
        return camera.Write(copy).Map(_ => ignore(copy.LockedProjection = locked));
    }

    private static IO<Unit> Staged(RhinoDoc doc, string name, IO<ViewInfo> source, Func<ViewInfo, IO<Unit>> stage)
        => use(source).Bind(view => stage(view) >> Saved(doc, name, view)).Bracket();

    private static IO<Unit> Saved(RhinoDoc doc, string name, ViewInfo view)
        => Written(doc, name, prior => IO.lift(() => {
            (view.Name, view.NamedViewId) = (name, prior.Bind(Identified).IfNone(Guid.NewGuid));
        }) >> Added(doc, view));

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => Rows(doc, view => moves.Find(view.DisplayModeId).Traverse(target => IO.lift(() => { view.DisplayModeId = target; }) >> Added(doc, view)).As()).Map(unit);

    private static IO<Unit> Written(RhinoDoc doc, string name, Func<Option<ViewInfo>, IO<Unit>> write)
        => from prior in Stored(doc, name)
           from written in write(prior)
           from next in Stored(doc, name)
           from registered in UndoRecords.Register(doc, name, Put(doc, name, prior), Put(doc, name, next))
           select registered;

    private static IO<Unit> Put(RhinoDoc doc, string name, Option<ViewInfo> row) => row.Match(Some: view => Added(doc, view), None: () => Calls.Accepted(() => doc.NamedViews.Delete(name)));

    private static IO<Option<ViewInfo>> Stored(RhinoDoc doc, string name)
        => IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name))).Bind(found => found.Traverse(index => Snapshot(doc, index)).As());

    private static IO<ViewInfo> Snapshot(RhinoDoc doc, int index)
        => from row in Calls.Of(() => doc.NamedViews[index])
           let name = row.Name
           from copied in IO.lift(() => { row.Name = name; })
           select row;

    private static IO<Unit> Added(RhinoDoc doc, ViewInfo view) => IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedViews.Add(view)))).Map(unit);

    internal static IO<Unit> Deleted(RhinoDoc doc, string name) => Written(doc, name, _ => Put(doc, name, None));

    // --- [VIEWPORTS]

    internal static IO<Unit> Restored(RhinoDoc doc, NamedViewState state)
        => (from index in Find(doc, state.Name, state.Id)
            from stored in use(Calls.Of(() => doc.NamedViews[index]))
            from applied in Viewports.Edit(doc, state.Viewports, row => Applied(doc, state, index, stored, row), new Redraw.Silent())
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Applied(RhinoDoc doc, NamedViewState request, int index, ViewInfo stored, ViewportRef row)
        => IO.lift(() => {
            (bool Projection, bool Plane, bool Clipping, bool Mode) prior = Settings;
            string title = row.Viewport.Name;
            return from projection in request.Projection.Apply(prior.Projection, identity)
                   from plane in request.ConstructionPlane.Apply(prior.Plane, identity)
                   from clipping in request.ClippingPlanes.Apply(prior.Clipping, identity)
                   from mode in request.DisplayMode.Apply(prior.Mode, identity)
                   from unlocked in Fault.Unless(!projection || !row.ProjectionLocked, RhinoReason.Declined, row.Target)
                   from compatible in Fault.Unless(!projection || (stored.ViewType is ViewType.PageView) == (row.Detail.IsNone && row.View is RhinoPageView),
                       RhinoReason.Mismatched, row.Target)
                   from applied in WithSettings((projection, plane, clipping, mode), () => {
                       try {
                           return request.Pacing.Restore(doc.NamedViews, index, stored, row.Viewport);
                       } finally {
                           row.Viewport.Name = title;
                       }
                   })
                   select (Mode: mode, Clipping: clipping);
        }).Bind(settings => when(settings.Mode, Moded(row.Viewport, stored.DisplayModeId)).As()
            >> when(settings.Clipping, ViewportClipping.SetSectionBehavior(row.Viewport, stored.SectionBehavior)).As());

    internal static IO<Unit> Applied(RhinoDoc doc, int index, ViewInfo stored, RhinoViewport viewport, RestorePacing pacing)
        => IO.lift(() => pacing.Restore(doc.NamedViews, index, stored, viewport))
            .Bind(_ => when(ViewSettings.DefinedViewSetDisplayMode, Moded(viewport, stored.DisplayModeId)).As());

    internal static IO<DocumentHold> Held(RhinoDoc doc, ViewportSet set)
        => Viewports.Held(doc, set,
            row => use(() => new RhinoViewport(row.Viewport)).Map(copy => (
                Copy: copy,
                Size: Conversions.Present(row.Detail.IsNone, row.Viewport.Size),
                Clipping: ViewportClipping.Linked(doc, row))),
            (row, state) => Restored(doc, row, state.Copy, state.Size, state.Clipping));

    private static IO<Unit> Restored(RhinoDoc doc, ViewportRef row, RhinoViewport copy, Option<Size> size, HashSet<Guid> planes)
        => Calls.Each(Seq(
            size.Traverse(held => unless(row.Viewport.Size == held, IO.lift(() => Viewports.Resize(row.View, held))).As()).As().Map(unit),
            IO.lift(() => Native.Available ? RestoreState(row, copy) : RestoreManaged(row.Viewport, copy)),
            ViewportClipping.Restore(doc, row, planes))).Map(unit);

    private static unsafe Fin<Unit> RestoreState(ViewportRef row, RhinoViewport copy)
        => Native.Value<Unit>(row.Target, _ => HostNative.rhino_viewport_state_restore(
            (CRhinoViewport*)Interop.NativeNonConstPointer(row.Viewport), (CRhinoViewport*)Interop.NativeNonConstPointer(copy)), row.Viewport, copy);

    private static Fin<Unit> RestoreManaged(RhinoViewport viewport, RhinoViewport copy) {
        using ViewInfo view = new(copy);
        return WithSettings((true, true, false, true), () => {
            viewport.Name = view.Name;
            return Fault.Unless(viewport.PushViewInfo(view, includeTraceImage: true), RhinoReason.Declined, view.Name);
        });
    }

    private static (bool Projection, bool Plane, bool Clipping, bool Mode) Settings
        => (ViewSettings.DefinedViewSetProjection, ViewSettings.DefinedViewSetCPlane, ViewSettings.DefinedViewSetClippingPlanes, ViewSettings.DefinedViewSetDisplayMode);

    private static Fin<Unit> WithSettings((bool Projection, bool Plane, bool Clipping, bool Mode) settings, Func<Fin<Unit>> restore) {
        (bool Projection, bool Plane, bool Clipping, bool Mode) prior = Settings;
        try {
            (ViewSettings.DefinedViewSetProjection, ViewSettings.DefinedViewSetCPlane, ViewSettings.DefinedViewSetClippingPlanes, ViewSettings.DefinedViewSetDisplayMode) = settings;
            return restore();
        } finally {
            (ViewSettings.DefinedViewSetProjection, ViewSettings.DefinedViewSetCPlane, ViewSettings.DefinedViewSetClippingPlanes, ViewSettings.DefinedViewSetDisplayMode) = prior;
        }
    }

    private static IO<Unit> Moded(RhinoViewport viewport, Guid id)
        => Conversions.Present(id).Traverse(found => DisplayModes.Select(viewport, found)).As().Map(unit);

    // --- [EXCHANGE]

    internal static IO<Unit> Transformed(RhinoDoc doc, NamedViewState state, Transform xform)
        => Staged(doc, state.Name, Find(doc, state.Name, state.Id).Bind(index => Snapshot(doc, index)), view => Moved(view, xform));

    internal static IO<Unit> Merged(RhinoDoc doc, FilePath path, Option<Seq<string>> names)
        => Imported(doc, path, names, static archive => archive.AllNamedViews, static view => view.Name, (view, scaling) => Moved(view, scaling) >> Saved(doc, view.Name, view));

    internal static IO<Unit> Imported<T>(
        RhinoDoc doc, FilePath path, Option<Seq<string>> names, Func<File3dm, IEnumerable<T>> rows, Func<T, string> name, Func<T, Transform, IO<Unit>> write)
        => Archives.Use(path, read =>
            from stored in IO.lift(() => Conversions.Rows(rows(read.Model)))
            let named = stored.ToLookup(name, StringComparer.OrdinalIgnoreCase)
            from chosen in IO.lift(names.Match(Some: wanted => wanted.Traverse(held => toSeq(named[held]).Head.ToFin(Fault.Of(RhinoReason.Missing, held))).As(), None: () => stored))
            from scaling in Archives.Scaling(read.Model, doc)
            from written in chosen.IterM(row => write(row, scaling))
            select written, Some((Tables: File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.None)));

    internal static Fin<double> Dilation(Transform xform)
        => Fault.Unless(xform.DecomposeSimilarity(out _, out double dilation, out _, RhinoMath.SqrtEpsilon) is not TransformSimilarityType.NotSimilarity, RhinoReason.Invalid, xform)
            .Map(_ => Math.Abs(dilation));

    private static IO<Unit> Moved(ViewInfo view, Transform xform)
        => from dilation in IO.lift(Dilation(xform))
           from posed in IO.lift(() => {
               ViewportInfo camera = view.Viewport;
               Point3d target = camera.TargetPoint;
               return Fault.Unless(camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
                   && camera.TransformCamera(xform)
                   && camera.SetFrustum(left * dilation, right * dilation, bottom * dilation, top * dilation, near * dilation, far * dilation), RhinoReason.Declined, xform)
                   .Map(_ => target.IsValid ? ignore(camera.TargetPoint = xform * target) : unit);
           })
           from plane in ConstructionPlanes.Read(view)
           from moved in ConstructionPlanes.Move(plane, xform, dilation)
           from written in ConstructionPlanes.Write(view, plane)
           from blurred in IO.lift(() => { view.FocalBlurDistance *= dilation; })
           select blurred;
}
