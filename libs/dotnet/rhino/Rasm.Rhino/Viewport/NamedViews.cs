using System.Runtime.CompilerServices;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Document.Units;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.Rhino.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RestorePacing {

    // --- [STATE]

    private readonly Func<NamedViewTable, int, RhinoViewport, bool> _host;
    private readonly RhinoReason _refusal;

    private RestorePacing(Func<NamedViewTable, int, RhinoViewport, bool> host, RhinoReason refusal) => (this._host, this._refusal) = (host, refusal);

    internal Fin<Unit> Restore(NamedViewTable table, int index, RhinoViewport viewport) => Fault.Unless(_host(table, index, viewport), _refusal, index);

    // --- [PACINGS]

    public static RestorePacing Immediate { get; } = new(static (table, index, viewport) => table.Restore(index, viewport), RhinoReason.Declined);

    public static RestorePacing MatchAspect { get; } =
        new(static (table, index, viewport) => !OperatingSystem.IsMacOS() && table.RestoreWithAspectRatio(index, viewport), RhinoReason.Unsupported);

    public static Fin<RestorePacing> ConstantSpeed(double unitsPerFrame, Duration delay) =>
        Conversions.Whole(delay, Duration.FromMilliseconds(1)).Map(milliseconds =>
            new RestorePacing((table, index, viewport) => table.RestoreAnimatedConstantSpeed(index, viewport, unitsPerFrame, milliseconds), RhinoReason.Declined));

    public static Fin<RestorePacing> ConstantTime(int frames, Duration delay) =>
        Conversions.Whole(delay, Duration.FromMilliseconds(1)).Map(milliseconds =>
            new RestorePacing((table, index, viewport) => table.RestoreAnimatedConstantTime(index, viewport, frames, milliseconds), RhinoReason.Declined));
}

public sealed record NamedViewState(StateName Name, ViewportTarget Source) : NamedState(NamedViews.Table, Name) {
    public Func<RhinoViewport, ViewInfo, IO<Unit>> Stage { get; init; } = static (_, _) => IO.pure(unit);

    internal override IO<NamedWrite> Save(RhinoDoc doc) =>
        Viewports.With(doc, Source, row => NamedViews.Staged(doc, Name, () => new RhinoViewport(row.Viewport), Stage));
}

public sealed record NamedViewRestore(StateName Name, ViewportSet Viewports, RestorePacing Pacing) : NamedRestore(NamedViews.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc) =>
        NamedViews.Find(doc, Name).Bind(index => Viewport.Viewports.Restored(doc, Viewports, NamedViews.Held(doc, Viewports),
            viewport => IO.lift(() => viewport.Name).Bind(name => NamedViews.Applied(doc, index, viewport, Pacing).Finally(IO.lift(() => { viewport.Name = name; })))));
}

// --- [TABLES] --------------------------------------------------------------------------

public static class NamedViews {

    // --- [ROWS]

    public static NamedTable Table { get; } = new(nameof(NamedViews), StringComparer.OrdinalIgnoreCase) {
        Entries = static doc => Rows(doc, static view => IO.pure(Entry(view))),
        Rename = Rename,
        Delete = static (doc, entry) => Written(doc, entry.Name, Deleted(doc, entry.Name), nameof(NamedTable.Delete)),
        Hold = static (doc, viewport) => Held(doc, new ViewportSet.One(ViewportTarget.Of(viewport))),
        TransformEntry = Some(Transform),
        Import = Some(Import),
        Archive = Some(Archive),
        Current = Some(Current),
    };

    public static IO<TValue> Read<TValue>(RhinoDoc doc, string name, Func<ViewInfo, IO<TValue>> read) =>
        Find(doc, name).Bind(index => use(Products.Of(() => doc.NamedViews[index])).Bind(read).Bracket());

    internal static IO<int> Find(RhinoDoc doc, string name) =>
        IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name)).ToFin(Table.Missing(name)));

    private static IO<Seq<T>> Rows<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read) =>
        IO.lift(() => toSeq(Range(0, doc.NamedViews.Count))).Bind(indices => indices.TraverseM(index =>
            use(Products.Of(() => doc.NamedViews[index])).Bind(read).Bracket()).As());

    private static NamedEntry Entry(ViewInfo view) =>
        new(Table, view.Name, Conversions.Present(view.NamedViewId));

    private static IO<Option<NamedEntry>> Current(RhinoDoc doc, Guid viewport) =>
        from pose in Viewports.With(doc, new ViewportTarget.Id(viewport), static row => Cameras.Read(row.Viewport))
        from tolerances in Tolerances.Read(doc, Space.Model)
        from matched in Rows(doc, view => IO.lift(() => Cameras.Read(view.Viewport).Map(stored => Conversions.Present(stored.Matches(pose, tolerances), Entry(view)))))
        select matched.Somes().Head;

    // --- [WRITES]

    internal static IO<NamedWrite> Staged(RhinoDoc doc, string name, Func<RhinoViewport> copy, Func<RhinoViewport, ViewInfo, IO<Unit>> stage, [CallerMemberName] string action = "") =>
        Products.Transfer(copy, held =>
            from staged in use(() => new ViewInfo(held)).Bind(view => stage(held, view)).Bracket()
            from written in Written(doc, name, use(() => new ViewInfo(held) { Name = name }).Bind(view => Added(doc, view)).Bracket(), action)
            select written);

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) =>
        Rows(doc, view => moves.Find(view.DisplayModeId).Traverse(target => IO.lift(() => { view.DisplayModeId = target; }) >> Added(doc, view)).As()).Map(unit);

    private static IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name) =>
        Commits.Undoable(doc, $"{nameof(Rename)} {entry.Name}", IO.pure((From: (string)name, To: entry.Name)),
            names => Products.Accepted(() => doc.NamedViews.Rename(names.From, names.To)), (From: entry.Name, To: (string)name)).Map(static _ => NamedWrite.Undoable);

    private static IO<NamedWrite> Written(RhinoDoc doc, string name, IO<Unit> write, [CallerMemberName] string action = "") =>
        from prior in IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name))).Bind(found => found.Traverse(index => Snapshot(doc, index)).As())
        from registered in Commits.Register(doc, $"{action} {name}", prior.Match(Some: view => Added(doc, view), None: () => Deleted(doc, name)), write)
        from written in write
        select NamedWrite.Undoable;

    private static IO<ViewInfo> Snapshot(RhinoDoc doc, int index) =>
        from row in Products.Of(() => doc.NamedViews[index])
        let name = row.Name
        from copied in IO.lift(() => { row.Name = name; })
        select row;

    private static IO<Unit> Added(RhinoDoc doc, ViewInfo view) =>
        IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedViews.Add(view)))).Map(unit);

    private static IO<Unit> Deleted(RhinoDoc doc, string name) =>
        Products.Accepted(() => doc.NamedViews.Delete(name));

    // --- [VIEWPORTS]

    internal static IO<Unit> Applied(RhinoDoc doc, int index, RhinoViewport viewport, RestorePacing pacing) =>
        from restored in IO.lift(() => pacing.Restore(doc.NamedViews, index, viewport))
        from stored in use(Products.Of(() => doc.NamedViews[index])).Map(static view => view.DisplayModeId).Bracket()
        from moded in when(ViewSettings.DefinedViewSetDisplayMode, Moded(viewport, stored)).As()
        select moded;

    internal static IO<NamedWrite> Held(RhinoDoc doc, ViewportSet set) =>
        Viewports.Held(doc, set, static viewport => new RhinoViewport(viewport),
            static (viewport, copy) => use(() => new ViewInfo(copy)).Bind(view => Pushed(viewport, view) >> Moded(viewport, view.DisplayModeId)).Bracket(),
            static copy => copy.Dispose());

    private static IO<RhinoViewport> Loaded(ViewInfo view) =>
        Products.Transfer(static () => new RhinoViewport(), held =>
            from pushed in Pushed(held, view)
            from moded in use(() => new ViewInfo(held)).Bind(copy => IO.lift(() => { copy.DisplayModeId = view.DisplayModeId; })).Bracket()
            select held);

    private static IO<Unit> Pushed(RhinoViewport viewport, ViewInfo view) =>
        (from plane in Products.Changed(static () => ViewSettings.DefinedViewSetCPlane, static value => ViewSettings.DefinedViewSetCPlane = value, value: true)
         from projection in Products.Changed(static () => ViewSettings.DefinedViewSetProjection, static value => ViewSettings.DefinedViewSetProjection = value, value: true)
         from pushed in Products.Accepted(() => viewport.PushViewInfo(view, includeTraceImage: true))
         from named in IO.lift(() => { viewport.Name = view.Name; })
         select named).Bracket();

    private static IO<Unit> Moded(RhinoViewport viewport, Guid id) =>
        Conversions.Present(id).Traverse(found => DisplayModes.With(found, mode => IO.lift(() => { viewport.DisplayMode = mode; }))).As().Map(unit);

    // --- [EXCHANGE]

    private static IO<NamedWrite> Transform(RhinoDoc doc, NamedEntry entry, Transform xform) =>
        Read(doc, entry.Name, Loaded).Bind(copy => Staged(doc, entry.Name, () => copy, Moved(xform)));

    private static IO<NamedWrite> Import(RhinoDoc doc, InputPath path, Option<Seq<StateName>> names) =>
        Table.Imported(doc, path, names, static archive => archive.AllNamedViews, static view => view.Name,
            (view, scaling) => Loaded(view).Bind(copy => Staged(doc, view.Name, () => copy, Moved(scaling))));

    private static IO<Unit> Archive(RhinoDoc doc, Seq<NamedEntry> entries, File3dm archive) =>
        entries.TraverseM(entry => Read(doc, entry.Name, view => IO.lift(() => archive.AllNamedViews.Add(view)))).As().Map(unit);

    private static Func<RhinoViewport, ViewInfo, IO<Unit>> Moved(Transform xform) =>
        (copy, view) =>
            from dilation in IO.lift(() => NamedTable.Dilation(xform))
            from posed in IO.lift(Cameras.Edit(copy, camera => Fault.Unless(
                camera.TransformCamera(xform)
                && camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
                && camera.SetFrustum(left * dilation, right * dilation, bottom * dilation, top * dilation, near * dilation, far * dilation), RhinoReason.Declined, xform)))
            from plane in ConstructionPlanes.Read(view)
            from moved in ConstructionPlanes.Moved(plane, xform)
            from written in ConstructionPlanes.Write(view, moved)
            from blurred in IO.lift(() => { view.FocalBlurDistance *= dilation; })
            select blurred;
}
