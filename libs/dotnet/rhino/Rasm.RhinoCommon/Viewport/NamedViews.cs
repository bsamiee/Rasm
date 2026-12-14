using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Document.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RestorePacing {

    // --- [STATE]

    private readonly Func<NamedViewTable, int, RhinoViewport, bool> _host;
    private readonly RhinoReason _refusal;

    private RestorePacing(Func<NamedViewTable, int, RhinoViewport, bool> host, RhinoReason refusal) => (_host, _refusal) = (host, refusal);

    internal Fin<Unit> Restore(NamedViewTable table, int index, RhinoViewport viewport) => Fault.Unless(_host(table, index, viewport), _refusal, index);

    // --- [PACINGS]

    public static RestorePacing Immediate { get; } = new(static (table, index, viewport) => table.Restore(index, viewport), RhinoReason.Declined);

    public static RestorePacing MatchAspect { get; } =
        new(static (table, index, viewport) => !OperatingSystem.IsMacOS() && table.RestoreWithAspectRatio(index, viewport), RhinoReason.Unsupported);

    public static Fin<RestorePacing> ConstantSpeed(double unitsPerFrame, NodaTime.Duration delay)
        => Conversions.Whole(delay, NodaTime.Duration.FromMilliseconds(1)).Map(milliseconds =>
            new RestorePacing((table, index, viewport) => table.RestoreAnimatedConstantSpeed(index, viewport, unitsPerFrame, milliseconds), RhinoReason.Declined));

    public static Fin<RestorePacing> ConstantTime(int frames, NodaTime.Duration delay)
        => Conversions.Whole(delay, NodaTime.Duration.FromMilliseconds(1)).Map(milliseconds =>
            new RestorePacing((table, index, viewport) => table.RestoreAnimatedConstantTime(index, viewport, frames, milliseconds), RhinoReason.Declined));
}

public sealed record NamedViewState(StateName Name, ViewportTarget Source) : NamedState(NamedViews.Table, Name) {
    public Func<RhinoViewport, ViewInfo, IO<Unit>> Stage { get; init; } = static (_, _) => IO.pure(unit);

    internal override IO<NamedWrite> Save(RhinoDoc doc)
        => Viewports.With(doc, Source, row => NamedViews.Staged(doc, Name, () => new RhinoViewport(row.Viewport), Stage));
}

public sealed record NamedViewRestore(StateName Name, ViewportSet Viewports, RestorePacing Pacing) : NamedRestore(NamedViews.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => NamedViews.Find(doc, Name).Bind(index => Viewport.Viewports.Restored(doc, Viewports, NamedViews.Held(doc, Viewports),
            viewport => IO.lift(() => viewport.Name).Bind(name => NamedViews.Applied(doc, index, viewport, Pacing).Finally(IO.lift(() => { viewport.Name = name; })))));
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class NamedViews : NamedTable {

    // --- [ROWS]

    private NamedViews() : base(StringComparer.OrdinalIgnoreCase) { }

    public static NamedViews Table { get; } = new();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => Rows(doc, static view => IO.pure(Entry(view)));

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Reversible(doc, entry, name, static (host, from, to) => Products.Accepted(() => host.NamedViews.Rename(from, to)));

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => Written(doc, entry.Name, Deleted(doc, entry.Name));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Held(doc, new ViewportSet.One(ViewportTarget.Of(viewport)));

    protected internal override Option<Func<RhinoDoc, NamedEntry, Transform, IO<NamedWrite>>> TransformEntry => Some(Transformed);

    protected internal override Option<Func<RhinoDoc, InputPath, Option<Seq<StateName>>, IO<NamedWrite>>> Import => Some(Merged);

    protected internal override Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => Some(Archived);

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => Some(Shown);

    public static IO<TValue> Read<TValue>(RhinoDoc doc, string name, Func<ViewInfo, IO<TValue>> read)
        => Find(doc, name).Bind(index => use(Products.Of(() => doc.NamedViews[index])).Bind(read).Bracket());

    internal static IO<int> Find(RhinoDoc doc, string name)
        => IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name)).ToFin(Table.Missing(name)));

    private static IO<Seq<T>> Rows<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read)
        => IO.lift(() => toSeq(Range(0, doc.NamedViews.Count))).Bind(indices => indices.MapM(index =>
            use(Products.Of(() => doc.NamedViews[index])).Bind(read).Bracket()));

    private static NamedEntry Entry(ViewInfo view)
        => new(Table, view.Name, Conversions.Present(view.NamedViewId));

    private static IO<Option<NamedEntry>> Shown(RhinoDoc doc, Guid viewport)
        => from pose in Viewports.With(doc, new ViewportTarget.Id(viewport), static row => Cameras.Read(row.Viewport))
           from tolerances in Tolerances.Read(doc, Space.Model)
           from matched in Rows(doc, view => IO.lift(() => Cameras.Read(view.Viewport).Map(stored => Conversions.Present(stored.Matches(pose, tolerances), Entry(view)))))
           select matched.Somes().Head;

    // --- [WRITES]

    internal static IO<NamedWrite> Staged(RhinoDoc doc, string name, Func<RhinoViewport> copy, Func<RhinoViewport, ViewInfo, IO<Unit>> stage, [CallerMemberName] string action = "")
        => use(copy).Bind(held =>
            use(() => new ViewInfo(held)).Bind(view => stage(held, view)).Bracket().Bind(_ => Written(doc, name, use(() => new ViewInfo(held) { Name = name }).Bind(view => Added(doc, view)).Bracket(), action))).Bracket();

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => Rows(doc, view => moves.Find(view.DisplayModeId).Traverse(target => IO.lift(() => { view.DisplayModeId = target; }) >> Added(doc, view)).As()).Map(unit);

    private static IO<NamedWrite> Written(RhinoDoc doc, string name, IO<Unit> write, [CallerMemberName] string action = "")
        => from prior in IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name))).Bind(found => found.Traverse(index => Snapshot(doc, index)).As())
           from registered in Commits.Register(doc, $"{action} {name}", prior.Match(Some: view => Added(doc, view), None: () => Deleted(doc, name)), write)
           from written in write
           select NamedWrite.Undoable;

    private static IO<ViewInfo> Snapshot(RhinoDoc doc, int index)
        => from row in Products.Of(() => doc.NamedViews[index])
           let name = row.Name
           from copied in IO.lift(() => { row.Name = name; })
           select row;

    private static IO<Unit> Added(RhinoDoc doc, ViewInfo view)
        => IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedViews.Add(view)))).Map(unit);

    private static IO<Unit> Deleted(RhinoDoc doc, string name)
        => Products.Accepted(() => doc.NamedViews.Delete(name));

    // --- [VIEWPORTS]

    internal static IO<Unit> Applied(RhinoDoc doc, int index, RhinoViewport viewport, RestorePacing pacing)
        => from restored in IO.lift(() => pacing.Restore(doc.NamedViews, index, viewport))
           from stored in use(Products.Of(() => doc.NamedViews[index])).Map(static view => view.DisplayModeId).Bracket()
           from moded in when(ViewSettings.DefinedViewSetDisplayMode, Moded(viewport, stored)).As()
           select moded;

    internal static IO<NamedWrite> Held(RhinoDoc doc, ViewportSet set)
        => Viewports.Held(doc, set, static viewport => new RhinoViewport(viewport),
            static (viewport, copy) => use(() => new ViewInfo(copy)).Bind(view => Pushed(viewport, view) >> Moded(viewport, view.DisplayModeId)).Bracket(),
            static copy => copy.Dispose());

    private static IO<RhinoViewport> Loaded(ViewInfo view)
        => Products.Transfer(static () => new RhinoViewport(), held =>
            from pushed in Pushed(held, view)
            from moded in use(() => new ViewInfo(held)).Bind(copy => IO.lift(() => { copy.DisplayModeId = view.DisplayModeId; })).Bracket()
            select held);

    private static readonly SharedSetting<bool> s_setsPlane = new();
    private static readonly SharedSetting<bool> s_setsProjection = new();

    private static IO<Unit> Pushed(RhinoViewport viewport, ViewInfo view)
        => (from plane in s_setsPlane.Hold(static () => ViewSettings.DefinedViewSetCPlane, static value => IO.lift(() => { ViewSettings.DefinedViewSetCPlane = value; }), value: true)
            from projection in s_setsProjection.Hold(static () => ViewSettings.DefinedViewSetProjection, static value => IO.lift(() => { ViewSettings.DefinedViewSetProjection = value; }), value: true)
            from pushed in Products.Accepted(() => viewport.PushViewInfo(view, includeTraceImage: true))
            from named in IO.lift(() => { viewport.Name = view.Name; })
            select named).Bracket();

    private static IO<Unit> Moded(RhinoViewport viewport, Guid id)
        => Conversions.Present(id).Traverse(found => DisplayModes.With(found, mode => IO.lift(() => { viewport.DisplayMode = mode; }))).As().Map(unit);

    // --- [EXCHANGE]

    private static IO<NamedWrite> Transformed(RhinoDoc doc, NamedEntry entry, Transform xform)
        => Read(doc, entry.Name, Loaded).Bind(copy => Staged(doc, entry.Name, () => copy, Moved(xform), nameof(NamedChange.Transform)));

    private static IO<NamedWrite> Merged(RhinoDoc doc, InputPath path, Option<Seq<StateName>> names)
        => Table.Imported(doc, path, names, static archive => archive.AllNamedViews, static view => view.Name,
            (view, scaling) => Loaded(view).Bind(copy => Staged(doc, view.Name, () => copy, Moved(scaling), nameof(NamedChange.Import))));

    private static IO<Unit> Archived(RhinoDoc doc, Seq<NamedEntry> entries, File3dm archive)
        => entries.MapM(entry => Read(doc, entry.Name, view => IO.lift(() => archive.AllNamedViews.Add(view)))).Map(unit);

    private static Func<RhinoViewport, ViewInfo, IO<Unit>> Moved(Transform xform)
        => (copy, view) =>
            from dilation in IO.lift(() => Dilation(xform))
            from posed in IO.lift(Cameras.Edit(copy, camera => Fault.Unless(
                camera.TransformCamera(xform)
                && camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
                && camera.SetFrustum(left * dilation, right * dilation, bottom * dilation, top * dilation, near * dilation, far * dilation), RhinoReason.Declined, xform)))
            from plane in ConstructionPlanes.Read(view)
            from moved in ConstructionPlanes.Move(plane, xform)
            from written in ConstructionPlanes.Write(view, plane)
            from blurred in IO.lift(() => { view.FocalBlurDistance *= dilation; })
            select blurred;
}
