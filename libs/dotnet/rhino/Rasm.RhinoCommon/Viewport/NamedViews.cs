using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RestorePacing {
    public sealed record Immediate(bool MatchAspect = false) : RestorePacing;

    public sealed record ConstantSpeed(double UnitsPerFrame, NodaTime.Duration Delay) : RestorePacing;

    public sealed record ConstantTime(int Frames, NodaTime.Duration Delay) : RestorePacing;

    internal Fin<Unit> Restore(NamedViewTable table, int index, ViewInfo stored, RhinoViewport viewport)
        => this switch {
            Immediate { MatchAspect: true } => Fit(table, index, viewport, stored.Viewport.FrustumAspect),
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

    private static Fin<Unit> Fit(NamedViewTable table, int index, RhinoViewport viewport, double aspect)
        => from view in Optional(viewport.ParentView).Filter(view => view.MainViewport.Id == viewport.Id).ToFin(Fault.Of(RhinoReason.Unsupported, viewport.Id))
           let port = viewport.Size
           from measured in Fault.Unless(port is { Width: > 0, Height: > 0 } && aspect is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (port, aspect))
           let fitted = port.Width > port.Height * aspect
               ? new Size(int.CreateChecked(double.Round(port.Height * aspect)), port.Height)
               : new Size(port.Width, int.CreateChecked(double.Round(port.Width / aspect)))
           from usable in Fault.Unless(fitted is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, fitted)
           from restored in !OperatingSystem.IsMacOS()
               ? Fault.Unless(table.RestoreWithAspectRatio(index, viewport), RhinoReason.Declined, index)
               : Fault.Unless(table.Restore(index, viewport), RhinoReason.Declined, index)
                   .Bind(_ => Try.lift(fun(() => { view.Size -= port - fitted; })).Run())
           select restored;
}

public sealed record NamedViewState(StateName Name, ViewportTarget Source) : NamedState(NamedViews.Table, Name) {
    public Func<RhinoViewport, ViewInfo, IO<Unit>> Stage { get; init; } = static (_, _) => unitIO;

    protected override IO<NamedWrite> Save(RhinoDoc doc) => Viewports.With(doc, Source, row => NamedViews.Staged(doc, Name, () => new RhinoViewport(row.Viewport), Stage));
}

public sealed record NamedViewRestore(StateName Name, ViewportSet Viewports, RestorePacing Pacing) : NamedRestore(NamedViews.Table, Name) {
    protected override IO<NamedWrite> Restore(RhinoDoc doc)
        => NamedViews.Find(doc, Name).Bind(index => use(Products.Of(() => doc.NamedViews[index])).Bind(stored =>
            NamedViews.Held(doc, Viewports, Some<Func<RhinoViewport, IO<Unit>>>(viewport =>
                IO.lift(() => viewport.Name).Bind(name => NamedViews.Applied(doc, index, stored, viewport, Pacing)
                    .Ensuring(IO.lift(() => { viewport.Name = name; })))))));
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class NamedViews : NamedTable {

    // --- [ROWS]

    private NamedViews() : base(StringComparer.OrdinalIgnoreCase) { }

    public static NamedViews Table { get; } = new();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => Rows(doc, static view => IO.pure(Entry(view)));

    public override IO<Seq<NamedEntry>> Entries(File3dm file)
        => Products.Acquired(IO.lift(() => Conversions.Rows(file.AllNamedViews))).Map(static views => views.Map(Entry).Strict()).Bracket();

    protected override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Reversible(doc, entry, name, static (host, from, to) => Products.Accepted(() => host.NamedViews.Rename(from, to)));

    protected override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name) => use(Row(file, entry.Name)).Bind(view => IO.lift(() => { view.Name = name; })).Bracket();

    protected override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => Written(doc, entry.Name, Deleted(doc, entry.Name));

    protected override IO<Unit> Delete(File3dm file, NamedEntry entry)
        => use(Row(file, entry.Name)).Bind(view => Products.Accepted(() => file.AllNamedViews.Delete(view))).Bracket();

    protected override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Held(doc, new ViewportSet.One(ViewportTarget.Of(viewport)));

    protected override Option<Func<RhinoDoc, NamedEntry, Transform, IO<NamedWrite>>> TransformEntry => Some(Transformed);

    protected override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import => Some(Merged);

    protected override Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => Some(Archived);

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => Some(Shown);

    public static IO<TValue> Read<TValue>(RhinoDoc doc, string name, Func<ViewInfo, IO<TValue>> read)
        => Find(doc, name).Bind(index => use(Products.Of(() => doc.NamedViews[index])).Bind(read).Bracket());

    internal static IO<int> Find(RhinoDoc doc, string name) => IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name)).ToFin(Table.Missing(name)));

    private IO<ViewInfo> Row(File3dm file, string name) => IO.lift(() => Optional(file.AllNamedViews.FindName(name)).ToFin(Missing(name)));

    private static IO<Seq<T>> Rows<T>(RhinoDoc doc, Func<ViewInfo, IO<T>> read)
        => IO.lift(() => toSeq(Range(0, doc.NamedViews.Count))).Bind(indices => indices.MapM(index => use(Products.Of(() => doc.NamedViews[index])).Bind(read).Bracket()));

    private static NamedEntry Entry(ViewInfo view) => new(Table, view.Name, Conversions.Present(view.NamedViewId));

    private static IO<Option<NamedEntry>> Shown(RhinoDoc doc, Guid viewport)
        => from pose in new CameraSource.Port(new ViewportTarget.Id(viewport)).Read(doc).Map(static view => view.Pose)
           from tolerances in Tolerances.Read(doc, Space.Model)
           from matched in Rows(doc, view => IO.lift(() => CameraPose.Of(view.Viewport).Map(stored => Conversions.Present(stored.Matches(pose, tolerances), Entry(view)))))
           select matched.Somes().Head;

    // --- [WRITES]

    internal static IO<NamedWrite> Staged(RhinoDoc doc, string name, Func<RhinoViewport> copy, Func<RhinoViewport, ViewInfo, IO<Unit>> stage, [CallerMemberName] string action = "")
        => Products.Transfer(copy, held =>
            from staged in use(() => new ViewInfo(held)).Bind(view => stage(held, view) >> IO.lift(() => { view.Name = name; })).Bracket()
            from written in Written(doc, name, use(() => new ViewInfo(held)).Bind(view => Added(doc, view)).Bracket(), action)
            select written);

    internal static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => Rows(doc, view => moves.Find(view.DisplayModeId).Traverse(target => IO.lift(() => { view.DisplayModeId = target; }) >> Added(doc, view)).As()).Map(unit);

    private static IO<NamedWrite> Written(RhinoDoc doc, string name, IO<Unit> write, [CallerMemberName] string action = "")
        => from prior in IO.lift(() => Conversions.Present(doc.NamedViews.FindByName(name))).Bind(found => found.Traverse(index => Snapshot(doc, index)).As())
           from registered in UndoRecords.Register(doc, $"{action} {name}", prior.Match(Some: view => Added(doc, view), None: () => Deleted(doc, name)), write)
           from written in write
           select NamedWrite.Undoable;

    private static IO<ViewInfo> Snapshot(RhinoDoc doc, int index)
        => from row in Products.Of(() => doc.NamedViews[index])
           let name = row.Name
           from copied in IO.lift(() => { row.Name = name; })
           select row;

    private static IO<Unit> Added(RhinoDoc doc, ViewInfo view) => IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedViews.Add(view)))).Map(unit);

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Products.Accepted(() => doc.NamedViews.Delete(name));

    // --- [VIEWPORTS]

    internal static IO<Unit> Applied(RhinoDoc doc, int index, ViewInfo stored, RhinoViewport viewport, RestorePacing pacing)
        => IO.lift(() => pacing.Restore(doc.NamedViews, index, stored, viewport))
            .Bind(_ => when(ViewSettings.DefinedViewSetDisplayMode, Moded(viewport, stored.DisplayModeId)).As());

    internal static IO<NamedWrite> Held(RhinoDoc doc, ViewportSet set, Option<Func<RhinoViewport, IO<Unit>>> apply = default)
        => Viewports.Held(doc, set,
            static viewport => use(() => new RhinoViewport(viewport)).Map(copy => (
                Copy: copy,
                Size: Optional(viewport.ParentView).Filter(view => view.MainViewport.Id == viewport.Id).Map(static view => view.Size))),
            static (viewport, state) => Restored(viewport, state.Copy, state.Size),
            apply);

    private static IO<Unit> Restored(RhinoViewport viewport, RhinoViewport copy, Option<Size> size)
        => (from view in use(() => new ViewInfo(copy))
            from pushed in Pushed(viewport, view)
            from moded in Moded(viewport, view.DisplayModeId)
            from sized in size.Traverse((Size held) => Products.Of(() => viewport.ParentView)
                .Bind((RhinoView parent) => unless(parent.Size == held, IO.lift(() => { parent.Size = held; })).As())).As()
            select unit).Bracket();

    private static IO<RhinoViewport> Loaded(ViewInfo view)
        => Products.Transfer(static () => new RhinoViewport(), held =>
            from pushed in Pushed(held, view)
            from moded in use(() => new ViewInfo(held)).Bind(copy => IO.lift(() => { copy.DisplayModeId = view.DisplayModeId; })).Bracket()
            select held);

    private static readonly Preference<bool> s_setsPlane =
        Preference.Of(IO.lift(static () => ViewSettings.DefinedViewSetCPlane), static value => IO.lift(() => { ViewSettings.DefinedViewSetCPlane = value; }));

    private static readonly Preference<bool> s_setsProjection =
        Preference.Of(IO.lift(static () => ViewSettings.DefinedViewSetProjection), static value => IO.lift(() => { ViewSettings.DefinedViewSetProjection = value; }));

    private static IO<Unit> Pushed(RhinoViewport viewport, ViewInfo view)
        => (from plane in s_setsPlane.Held(value: true)
            from projection in s_setsProjection.Held(value: true)
            from pushed in Products.Accepted(() => viewport.PushViewInfo(view, includeTraceImage: true))
            from named in IO.lift(() => { viewport.Name = view.Name; })
            select named).Bracket();

    private static IO<Unit> Moded(RhinoViewport viewport, Guid id)
        => Conversions.Present(id).Traverse(found => DisplayModes.With(found, mode => IO.lift(() => { viewport.DisplayMode = mode; }))).As().Map(unit);

    // --- [EXCHANGE]

    private static IO<NamedWrite> Transformed(RhinoDoc doc, NamedEntry entry, Transform xform)
        => Read(doc, entry.Name, Loaded).Bind(copy => Staged(doc, entry.Name, () => copy, Moved(xform), nameof(NamedChange.Transform)));

    private static IO<NamedWrite> Merged(RhinoDoc doc, FilePath path, Option<Seq<StateName>> names)
        => Table.Imported(doc, path, names, static archive => archive.AllNamedViews, static view => view.Name,
            (view, scaling) => Loaded(view).Bind(copy => Staged(doc, view.Name, () => copy, Moved(scaling), nameof(NamedChange.Import))));

    private static IO<Unit> Archived(RhinoDoc doc, Seq<NamedEntry> entries, File3dm archive)
        => entries.MapM(entry => Read(doc, entry.Name, view => IO.lift(() => archive.AllNamedViews.Add(view)))).Map(unit);

    private static Func<RhinoViewport, ViewInfo, IO<Unit>> Moved(Transform xform)
        => (copy, view) =>
            from dilation in IO.lift(Dilation(xform))
            from posed in IO.lift(CameraPose.Edit(copy, camera => Fault.Unless(
                camera.TransformCamera(xform)
                && camera.GetFrustum(out double left, out double right, out double bottom, out double top, out double near, out double far)
                && camera.SetFrustum(left * dilation, right * dilation, bottom * dilation, top * dilation, near * dilation, far * dilation), RhinoReason.Declined, xform)))
            from plane in ConstructionPlanes.Read(view)
            from moved in ConstructionPlanes.Move(plane, xform, dilation)
            from written in ConstructionPlanes.Write(view, plane)
            from blurred in IO.lift(() => { view.FocalBlurDistance *= dilation; })
            select blurred;
}
