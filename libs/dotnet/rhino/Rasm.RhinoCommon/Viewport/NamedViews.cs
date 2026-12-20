using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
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

// --- [MODELS] --------------------------------------------------------------------------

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

public sealed record NamedViewState(StateName Name, ViewportTarget Source) : NamedState(NamedViews.Table, Name) {
    public Func<RhinoViewport, ViewInfo, IO<Unit>> Stage { get; init; } = static (_, _) => unitIO;

    protected override IO<NamedWrite> Save(RhinoDoc doc) => Viewports.With(doc, Source, row => NamedViews.Staged(doc, Name, () => new RhinoViewport(row.Viewport), Stage));
}

public sealed record NamedCameraState(StateName Name, CameraView Camera) : NamedState(NamedViews.Table, Name) {
    public Func<ViewInfo, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    public Option<ViewportTarget> Template { get; init; }

    protected override IO<NamedWrite> Save(RhinoDoc doc)
        => Template.Match(
            Some: target => Viewports.With(doc, target, row => NamedViews.Staged(doc, Name, () => new RhinoViewport(row.Viewport),
                (copy, view) => IO.lift(() => {
                    CameraView local = Camera.In(Viewports.Units(doc, Some(row.Viewport)));
                    bool locked = copy.LockedProjection;
                    copy.LockedProjection = false;
                    return local.Write(copy).Map(_ => ignore(copy.LockedProjection = locked));
                }) >> Stage(view))),
            None: () => NamedViews.Staged(doc, Name, IO.lift(() => Camera.In(doc.ModelUnits).Info()), Stage));
}

public sealed record NamedViewEdit(StateName Name, Func<ViewInfo, IO<Unit>> Stage) : NamedState(NamedViews.Table, Name) {
    protected override IO<NamedWrite> Save(RhinoDoc doc) => NamedViews.Edit(doc, Name, Stage);
}

public sealed record NamedViewRestore(StateName Name, ViewportSet Viewports, RestorePacing Pacing) : NamedRestore(NamedViews.Table, Name) {
    public HostSetting Projection { get; init; }

    public HostSetting ConstructionPlane { get; init; }

    public HostSetting ClippingPlanes { get; init; }

    public HostSetting DisplayMode { get; init; }

    protected override IO<NamedWrite> Restore(RhinoDoc doc)
        => NamedViews.Restore(doc, this);
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class NamedViews : NamedTable {

    // --- [ROWS]

    private NamedViews() : base(StringComparer.OrdinalIgnoreCase) { }

    public static NamedViews Table { get; } = new();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => Rows(doc, static view => IO.pure(Entry(view)));

    public override IO<Seq<NamedEntry>> Entries(File3dm file) => Scopes.Acquired(IO.lift(() => Conversions.Rows(file.AllNamedViews))).Map(static views => views.Map(Entry).Strict()).Bracket();

    protected override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Reversible(doc, entry, name, static (host, from, to) => Calls.Accepted(() => host.NamedViews.Rename(from, to)));

    protected override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => use(Row(file, entry.Name)).Bind(view => IO.lift(() => { view.Name = name; })).Bracket();

    protected override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => Written(doc, entry.Name, _ => Deleted(doc, entry.Name));

    protected override IO<Unit> Delete(File3dm file, NamedEntry entry) => use(Row(file, entry.Name)).Bind(view => Calls.Accepted(() => file.AllNamedViews.Delete(view))).Bracket();

    protected override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Held(doc, new ViewportSet.One(ViewportTarget.Of(viewport)));

    protected override Option<Func<RhinoDoc, NamedEntry, Transform, IO<NamedWrite>>> TransformEntry => Some(Transformed);

    protected override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import => Some(Merged);

    protected override Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => Some(Archived);

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => Some(Shown);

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
               from resolved in IO.lift(ids.Traverse(id => values.Find(id).ToFin(Fault.Of(RhinoReason.Missing, (Table, id)))).As())
               select resolved;
    }

    internal static IO<int> Find(RhinoDoc doc, string name, Option<Guid> identity = default)
        => IO.lift(() => {
            NamedViewTable table = doc.NamedViews;
            Option<int> named = Conversions.Present(table.FindByName(name));
            return identity.Match(
                Some: id => (named.Filter(index => Matches(table, index, id))
                    || toSeq(Range(0, table.Count)).Find(index => Matches(table, index, id)))
                    .ToFin(Fault.Of(RhinoReason.Missing, (Table, id))),
                None: () => named.ToFin(Table.Missing(name)));
        }).OnMainThread;

    private static bool Matches(NamedViewTable table, int index, Guid id) {
        using ViewInfo view = table[index];
        return Identified(view) == Some(id);
    }

    private IO<ViewInfo> Row(File3dm file, string name) => IO.lift(() => Optional(file.AllNamedViews.FindName(name)).ToFin(Missing(name)));

    private static IO<Seq<T>> Rows<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read)
        => IO.lift(() => toSeq(Range(0, doc.NamedViews.Count)))
            .Bind(indices => indices.MapM(index => use(Calls.Of(() => doc.NamedViews[index])).Bind(read).Bracket())).OnMainThread;

    private static Option<Guid> Identified(ViewInfo view) => Conversions.Present(view.NamedViewId) || Conversions.Present(view.Viewport.Id);

    private static NamedEntry Entry(ViewInfo view) => new(Table, view.Name, Identified(view));

    private static IO<Option<NamedEntry>> Shown(RhinoDoc doc, Guid viewport)
        => Viewports.With(doc, new ViewportTarget.Id(viewport), row =>
            from shown in CameraSource.Read(doc, row)
            let space = Viewports.SpaceIn(Some(row.Viewport))
            from tolerances in Tolerances.Read(doc, space)
            from matched in IO.lift(() => Matched(doc, row.Viewport, shown, space, tolerances))
            select matched);

    private static Option<NamedEntry> Matched(RhinoDoc doc, RhinoViewport viewport, CameraView camera, Space space, Tolerances tolerances) {
        using ViewInfo live = new(viewport);
        NamedViewTable table = doc.NamedViews;
        Option<NamedEntry> Match(int index) {
            using ViewInfo? view = table[index];
            return view is not null && (view.ViewType is ViewType.PageView) == (space == Space.Page)
                ? CameraSource.Viewed(view, doc).ToOption().Filter(stored => camera.Matches(stored, tolerances)).Map(_ => Entry(view))
                : None;
        }

        Option<NamedEntry> identity = Conversions.Present(live.NamedViewId).Bind(id => Conversions.Present(table.FindByName(live.Name))
            .Filter(index => Matches(table, index, id)).Bind(Match)
            || Range(0, table.Count).Where(index => Matches(table, index, id)).Select(Match).FirstOrDefault());
        return identity || (Range(0, table.Count).SelectMany(index => Match(index).ToSeq()).Take(2).ToArray() switch {
            [NamedEntry entry] => Some(entry),
            _ => None,
        });
    }

    // --- [WRITES]

    internal static IO<NamedWrite> Staged(RhinoDoc doc, string name, Func<RhinoViewport> copy, Func<RhinoViewport, ViewInfo, IO<Unit>> stage, [CallerMemberName] string action = "")
        => use(copy).Bind(held => Staged(doc, name, IO.lift(() => new ViewInfo(held)), view => stage(held, view), action)).Bracket();

    internal static IO<NamedWrite> Staged(RhinoDoc doc, string name, IO<ViewInfo> copy, Func<ViewInfo, IO<Unit>> stage, [CallerMemberName] string action = "")
        => use(copy).Bind(view => stage(view)
            >> Saved(doc, name, view, action)).Bracket();

    internal static IO<NamedWrite> Edit(RhinoDoc doc, string name, Func<ViewInfo, IO<Unit>> stage, [CallerMemberName] string action = "")
        => Find(doc, name).Bind(index => Staged(doc, name, Snapshot(doc, index), stage, action));

    private static IO<NamedWrite> Saved(RhinoDoc doc, string name, ViewInfo view, string action)
        => Written(doc, name, prior => IO.lift(() => {
            (view.Name, view.NamedViewId) = (name, prior.Bind(Identified).IfNone(Guid.NewGuid));
        }) >> Added(doc, view), action);

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => Rows(doc, view => moves.Find(view.DisplayModeId).Traverse(target => IO.lift(() => { view.DisplayModeId = target; }) >> Added(doc, view)).As()).Map(unit);

    private static IO<NamedWrite> Written(RhinoDoc doc, string name, Func<Option<ViewInfo>, IO<Unit>> write, [CallerMemberName] string action = "")
        => from prior in Stored(doc, name)
           let undo = prior.Match(Some: view => Added(doc, view), None: () => Deleted(doc, name))
           from written in write(prior)
           from registered in doc.UndoRecordingEnabled
               ? new NamedWrite(undo).OrUndo(from next in Stored(doc, name)
                                             let redo = next.Match(Some: view => Added(doc, view), None: () => Deleted(doc, name))
                                             from recorded in UndoRecords.Register(doc, $"{action} {name}", undo, redo)
                                             select NamedWrite.Undoable)
               : IO.pure(new NamedWrite(undo))
           select registered;

    private static IO<Option<ViewInfo>> Stored(RhinoDoc doc, string name)
        => IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name))).Bind(found => found.Traverse(index => Snapshot(doc, index)).As());

    private static IO<ViewInfo> Snapshot(RhinoDoc doc, int index)
        => from row in Calls.Of(() => doc.NamedViews[index])
           let name = row.Name
           from copied in IO.lift(() => { row.Name = name; })
           select row;

    private static IO<Unit> Added(RhinoDoc doc, ViewInfo view) => IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedViews.Add(view)))).Map(unit);

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.NamedViews.Delete(name));

    // --- [VIEWPORTS]

    internal static IO<NamedWrite> Restore(RhinoDoc doc, NamedViewRestore request)
        => (from index in Find(doc, request.Name)
            from stored in use(Calls.Of(() => doc.NamedViews[index]))
            from applied in Held(doc, request.Viewports, Some<Func<ViewportRef, IO<Unit>>>(row => Applied(doc, request, index, stored, row)))
            select applied).Bracket().OnMainThread;

    private static IO<Unit> Applied(RhinoDoc doc, NamedViewRestore request, int index, ViewInfo stored, ViewportRef row)
        => IO.lift(() => {
            (bool Projection, bool Plane, bool Clipping, bool Mode) prior = Settings;
            string title = row.Viewport.Name;
            return from projection in request.Projection.Apply(prior.Projection, identity)
                   from plane in request.ConstructionPlane.Apply(prior.Plane, identity)
                   from clipping in request.ClippingPlanes.Apply(prior.Clipping, identity)
                   from mode in request.DisplayMode.Apply(prior.Mode, identity)
                   from unlocked in Fault.Unless(!projection || !row.ProjectionLocked, RhinoReason.Declined, row.Target)
                   from compatible in Fault.Unless(!projection || (stored.ViewType is ViewType.PageView) == (row.Focus is ViewportFocus.Sheet),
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

    internal static IO<NamedWrite> Held(RhinoDoc doc, ViewportSet set, Option<Func<ViewportRef, IO<Unit>>> apply = default)
        => Viewports.Held(doc, set,
            row => use(() => new RhinoViewport(row.Viewport)).Map(copy => (
                Copy: copy,
                Size: Conversions.Present(row.Detail.IsNone, row.Viewport.Size),
                Clipping: ViewportClipping.Linked(doc, row))),
            (row, state) => Restored(doc, row, state.Copy, state.Size, state.Clipping),
            apply);

    private static IO<Unit> Restored(RhinoDoc doc, ViewportRef row, RhinoViewport copy, Option<Size> size, HashSet<Guid> planes)
        => Calls.Each(Seq(
            size.Traverse(held => unless(row.Viewport.Size == held, IO.lift(() => Viewports.Resize(row.View, held))).As()).As().Map(unit),
            IO.lift(() => Native.Available ? RestoreState(row, copy) : RestoreManaged(row.Viewport, copy)),
            ViewportClipping.Restore(doc, row, planes))).Map(unit);

    private static unsafe Fin<Unit> RestoreState(ViewportRef row, RhinoViewport copy)
        => Native.Value<Unit>(row.Target, _ => HostNative.rhino_viewport_state_restore(
            (void*)Interop.NativeNonConstPointer(row.Viewport), (void*)Interop.NativeNonConstPointer(copy)), row.Viewport, copy);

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

    private static IO<NamedWrite> Transformed(RhinoDoc doc, NamedEntry entry, Transform xform)
        => Edit(doc, entry.Name, view => Moved(view, xform), nameof(NamedChange.Transform));

    private static IO<NamedWrite> Merged(RhinoDoc doc, FilePath path, Option<Seq<StateName>> names)
        => Table.Imported(doc, path, names, static archive => archive.AllNamedViews, static view => view.Name,
            (view, scaling) => Moved(view, scaling) >> Saved(doc, view.Name, view, nameof(NamedChange.Import)));

    private static IO<Unit> Archived(RhinoDoc doc, Seq<NamedEntry> entries, File3dm archive)
        => entries.MapM(entry => Read(doc, entry.Name, view => IO.lift(() => archive.AllNamedViews.Add(view)))).Map(unit);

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
