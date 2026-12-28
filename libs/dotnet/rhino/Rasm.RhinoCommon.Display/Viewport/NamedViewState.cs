using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A view the document keeps: its camera, construction plane, clipping planes and display mode. Restore shows it at once. For a journey there, run a CameraMove toward its camera first")]
public sealed record NamedViewState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => Rows(doc, static view => IO.pure<NamedState>(Of(view)))) {
        Hold = static (doc, viewports) => Held(doc, ViewportSet.Of(viewports)),
        Importing = Some<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>>(static (doc, path, names) =>
            Imported(doc, path, names, static archive => Conversions.Rows(archive.AllNamedViews), static view => view.Name,
                (view, scaling) => Moved(view, scaling) >> Saved(doc, view.Name, view))),
    };

    [Description("Saves what this viewport shows. With neither a source nor a camera, the stored view is saved again")]
    public Option<ViewportTarget> Source { get; init; }

    public Option<CameraView> Camera { get; init; }

    [Description("Changes the view before it is stored")]
    public Func<ViewInfo, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    public ViewportSet Viewports { get; init; } = ViewportTarget.Active;

    [Description("Gives the view the proportions of the stored one before it is shown")]
    public bool MatchAspect { get; init; }

    public HostSetting Projection { get; init; }

    public HostSetting ConstructionPlane { get; init; }

    public HostSetting ClippingPlanes { get; init; }

    public HostSetting DisplayMode { get; init; }

    // --- [STATE]

    protected override IO<Unit> SaveCore(RhinoDoc doc)
        => Source.Match(
            Some: target => Documents.Views.Viewports.With(doc, target, row =>
                (from copy in use(() => new RhinoViewport(row.Viewport))
                 from placed in Camera.Traverse(camera => IO.lift(() => Placed(copy, camera.In(Documents.Views.Viewports.Units(doc, Some(row.Viewport)))))).As()
                 from saved in Staged(doc, IO.lift(() => new ViewInfo(copy)))
                 select saved).Bracket()),
            None: () => Staged(doc, Camera.Match(
                Some: camera => IO.lift(() => camera.In(doc.ModelUnits).Info()),
                None: () => Find(doc, Name).Bind(index => Snapshot(doc, index)))));

    private static Fin<Unit> Placed(RhinoViewport copy, CameraView camera) {
        bool locked = copy.LockedProjection;
        copy.LockedProjection = false;
        return camera.Write(copy).Map(_ => ignore(copy.LockedProjection = locked));
    }

    private IO<Unit> Staged(RhinoDoc doc, IO<ViewInfo> source) => use(source).Bind(view => Stage(view) >> Saved(doc, Name, view)).Bracket();

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => (from index in Find(doc, Name, Id)
            from stored in use(Calls.Of(() => doc.NamedViews[index]))
            from shown in Documents.Views.Viewports.Edit(doc, Viewports, row => Shown(doc, index, stored, row), new Redraw.Silent())
            select unit).Bracket().OnMainThread;

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to) => Calls.Accepted(() => doc.NamedViews.Rename(from, to));

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => Written(doc, Name, _ => Put(doc, Name, None));

    protected override IO<Unit> ArchiveCore(RhinoDoc doc, File3dm archive) => Read(doc, view => IO.lift(() => archive.AllNamedViews.Add(view)));

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => Held(doc, Viewports);

    [Description("Moves, turns or scales the stored view with the model around it")]
    public IO<Unit> TransformBy(RhinoDoc doc, Transform xform)
        => Edited(doc, Read(doc, view => Moved(view, xform) >> Saved(doc, view.Name, view)), new Redraw.AllViews(Deferred: true));

    // --- [READING]

    [Description("Finds the named view a viewport shows")]
    public static IO<Option<NamedViewState>> Current(RhinoDoc doc, ViewportTarget viewport)
        => Documents.Views.Viewports.With(doc, viewport, row =>
            from shown in CameraView.Read(doc, row)
            let space = Documents.Views.Viewports.SpaceIn(Some(row.Viewport))
            from tolerances in Tolerances.Read(doc, space)
            from matched in IO.lift(() => Matched(doc, row.Viewport, shown, space, tolerances))
            select matched);

    [Description("Reads the stored view, by its id where the state has one")]
    public IO<T> Read<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read)
        => Find(doc, Name, Id).Bind(index => use(Snapshot(doc, index)).Bind(read).Bracket()).OnMainThread;

    [Description("Reads stored views by their ids, in the order asked for")]
    public static IO<Seq<T>> Read<T>(RhinoDoc doc, Seq<Guid> ids, Func<ViewInfo, IO<T>> read) {
        HashSet<Guid> requested = toHashSet(ids);
        return from rows in Rows(doc, view => Identified(view).Filter(requested.Contains).Match(
                   Some: id => read(view).Map(value => Some((id, value))),
                   None: static () => IO.pure(Option<(Guid, T)>.None)))
               let values = toHashMap(rows.Somes())
               from resolved in IO.lift(ids.Traverse(id => values.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As())
               select resolved;
    }

    private static IO<int> Find(RhinoDoc doc, string name, Option<Guid> identity = default)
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

    private static IO<Seq<T>> Rows<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read)
        => IO.lift(() => toSeq(Range(0, doc.NamedViews.Count)))
            .Bind(indices => indices.MapM(index => use(Calls.Of(() => doc.NamedViews[index])).Bind(read).Bracket())).OnMainThread;

    private static Option<Guid> Identified(ViewInfo view) => Conversions.Present(view.NamedViewId) || Conversions.Present(view.Viewport.Id);

    private static NamedViewState Of(ViewInfo view) => new(view.Name) { Id = Identified(view) };

    private static Option<NamedViewState> Matched(RhinoDoc doc, RhinoViewport viewport, CameraView camera, Space space, Tolerances tolerances) {
        using ViewInfo live = new(viewport);
        NamedViewTable table = doc.NamedViews;
        Option<NamedViewState> Match(int index) {
            using ViewInfo? view = table[index];
            return view is not null && (view.ViewType is ViewType.PageView) == (space == Space.Page)
                ? CameraView.Of(view, doc).ToOption().Filter(stored => camera.Matches(stored, tolerances)).Map(_ => Of(view))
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

    // --- [WRITING]

    private static IO<Unit> Saved(RhinoDoc doc, string name, ViewInfo view)
        => Written(doc, name, prior => IO.lift(() => {
            (view.Name, view.NamedViewId) = (name, prior.Bind(Identified).IfNone(Guid.NewGuid));
        }) >> Added(doc, view));

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> modes)
        => Rows(doc, view => modes.Find(view.DisplayModeId).Traverse(target => IO.lift(() => { view.DisplayModeId = target; }) >> Added(doc, view)).As()).Map(unit);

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

    // --- [VIEWPORTS]

    [Description("Shows a stored view on a viewport that belongs to no view, so none on the screen changes")]
    public static IO<Unit> Shown(RhinoDoc doc, string name, RhinoViewport free)
        => (from index in Find(doc, name)
            from stored in use(Calls.Of(() => doc.NamedViews[index]))
            from restored in Calls.Accepted(() => doc.NamedViews.Restore(index, free))
            from drawn in when(ViewSettings.DefinedViewSetDisplayMode, Moded(free, stored.DisplayModeId)).As()
            select drawn).Bracket().OnMainThread;

    private IO<Unit> Shown(RhinoDoc doc, int index, ViewInfo stored, ViewportRef row)
        => IO.lift(() => {
            (bool Projection, bool Plane, bool Clipping, bool Mode) prior = Settings;
            string title = row.Viewport.Name;
            return from projection in Projection.Apply(prior.Projection, identity)
                   from plane in ConstructionPlane.Apply(prior.Plane, identity)
                   from clipping in ClippingPlanes.Apply(prior.Clipping, identity)
                   from mode in DisplayMode.Apply(prior.Mode, identity)
                   from unlocked in Fault.Unless(!projection || !row.ProjectionLocked, RhinoReason.Declined, row.Target)
                   from compatible in Fault.Unless(!projection || (stored.ViewType is ViewType.PageView) == (row.Detail.IsNone && row.View is RhinoPageView),
                       RhinoReason.Mismatched, row.Target)
                   from sized in MatchAspect ? Proportioned(stored, row) : unit
                   from restored in WithSettings((projection, plane, clipping, mode), () => {
                       try {
                           return Fault.Unless(doc.NamedViews.Restore(index, row.Viewport), RhinoReason.Declined, stored.Name);
                       } finally {
                           row.Viewport.Name = title;
                       }
                   })
                   select (Mode: mode, Clipping: clipping);
        }).Bind(settings => when(settings.Mode, Moded(row.Viewport, stored.DisplayModeId)).As()
            >> when(settings.Clipping, Documents.Views.Viewports.SetSectionBehavior(row.Viewport, stored.SectionBehavior)).As());

    private static Fin<Unit> Proportioned(ViewInfo stored, ViewportRef row)
        => from whole in Fault.Unless(row.Detail.IsNone, RhinoReason.Unsupported, row.Target)
           from aspect in Conversions.Present(stored.Viewport.FrustumAspect).Filter(static ratio => ratio is > 0d and < double.PositiveInfinity)
               .ToFin(Fault.Of(RhinoReason.Invalid, stored.Name))
           let port = row.Viewport.Size
           let fitted = new Size(
               (int)double.Round(double.Min(port.Width, port.Height * aspect), MidpointRounding.AwayFromZero),
               (int)double.Round(double.Min(port.Height, port.Width / aspect), MidpointRounding.AwayFromZero))
           from sized in fitted == port ? unit : Documents.Views.Viewports.Resize(row.View, fitted)
           select sized;

    private static IO<DocumentHold> Held(RhinoDoc doc, ViewportSet set)
        => Documents.Views.Viewports.Held(doc, set,
            row => use(() => new RhinoViewport(row.Viewport)).Map(copy => (
                Copy: copy,
                Size: Conversions.Present(row.Detail.IsNone, row.Viewport.Size),
                Clipping: Documents.Views.Viewports.Clipping(doc, row))),
            (row, state) => Returned(doc, row, state.Copy, state.Size, state.Clipping));

    private static unsafe IO<Unit> Returned(RhinoDoc doc, ViewportRef row, RhinoViewport copy, Option<Size> size, HashSet<Guid> planes)
        => Calls.Each(Seq(
            size.Traverse(held => unless(row.Viewport.Size == held, IO.lift(() => Documents.Views.Viewports.Resize(row.View, held))).As()).As().Map(unit),
            IO.lift(() => Native.Available
                ? CameraView.Edited(row, new rhino_viewport_edit { state = (CRhinoViewport*)Interop.NativeNonConstPointer(copy) }, copy) : ReturnedManaged(row.Viewport, copy)),
            Documents.Views.Viewports.Clip(doc, Seq(row), (_, _) => planes).Map(unit))).Map(unit);

    private static Fin<Unit> ReturnedManaged(RhinoViewport viewport, RhinoViewport copy) {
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

    internal static IO<Unit> Imported<T>(
        RhinoDoc doc, FilePath path, Option<Seq<string>> names, Func<File3dm, Seq<T>> rows, Func<T, string> name, Func<T, Transform, IO<Unit>> write)
        => Archives.Use(path, model =>
            from stored in IO.lift(() => rows(model))
            let named = stored.ToLookup(name, StringComparer.OrdinalIgnoreCase)
            from chosen in IO.lift(names.Match(Some: wanted => wanted.Traverse(held => toSeq(named[held]).Head.ToFin(Fault.Of(RhinoReason.Missing, held))).As(), None: () => stored))
            from scaling in Archives.Scaling(model, doc)
            from written in chosen.IterM(row => write(row, scaling))
            select written, Some((Tables: File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.None)));

    internal static Fin<double> Dilation(Transform xform)
        => Fault.Unless(xform.DecomposeSimilarity(out _, out double dilation, out _, RhinoMath.SqrtEpsilon) is not TransformSimilarityType.NotSimilarity, RhinoReason.Invalid, xform)
            .Map(_ => double.Abs(dilation));

    private static IO<Unit> Moved(ViewInfo view, Transform xform)
        => from dilation in IO.lift(Dilation(xform))
           from placed in IO.lift(() => {
               ViewportInfo camera = view.Viewport;
               Point3d target = camera.TargetPoint;
               return Fault.Unless(camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
                   && camera.TransformCamera(xform)
                   && camera.SetFrustum(left * dilation, right * dilation, bottom * dilation, top * dilation, near * dilation, far * dilation), RhinoReason.Declined, xform)
                   .Map(_ => target.IsValid ? ignore(camera.TargetPoint = xform * target) : unit);
           })
           from plane in ConstructionPlaneState.Read(view)
           from moved in ConstructionPlaneState.Moved(plane, xform)
           from written in ConstructionPlaneState.Write(view, plane)
           from blurred in IO.lift(() => { view.FocalBlurDistance *= dilation; })
           select blurred;
}
