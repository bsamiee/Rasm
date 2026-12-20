using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ConstructionPlaneState(StateName Name, Option<ViewportTarget> Source) : NamedState(ConstructionPlanes.Table, Name) {
    public Func<ConstructionPlane, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    protected override IO<NamedWrite> Save(RhinoDoc doc)
        => from source in Source.Match(
               Some: target => Viewports.With(doc, target, static row => ConstructionPlanes.Read(row.Viewport)),
               None: static () => IO.lift(static () => new ConstructionPlane()))
           from staged in Stage(source)
           from named in IO.lift(() => { source.Name = Name; })
           from written in ConstructionPlanes.Written(doc, Name, source)
           select written;
}

public sealed record ConstructionPlaneRestore(StateName Name, ViewportSet Viewports) : NamedRestore(ConstructionPlanes.Table, Name) {
    protected override IO<NamedWrite> Restore(RhinoDoc doc)
        => ConstructionPlanes.Read(doc, Name).Bind(plane =>
            ConstructionPlanes.Held(doc, Viewports, Some<Func<RhinoViewport, IO<Unit>>>(viewport => ConstructionPlanes.Write(viewport, plane))));
}

public sealed record ConstructionPlaneEdit(StateName Name, Func<ConstructionPlane, IO<Unit>> Stage) : NamedState(ConstructionPlanes.Table, Name) {
    protected override IO<NamedWrite> Save(RhinoDoc doc)
        => from plane in ConstructionPlanes.Read(doc, Name)
           from staged in Stage(plane)
           from named in IO.lift(() => { plane.Name = Name; })
           from written in ConstructionPlanes.Written(doc, Name, plane)
           select written;
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class ConstructionPlanes : NamedTable {

    // --- [ROWS]

    private ConstructionPlanes() : base(StringComparer.OrdinalIgnoreCase) { }

    public static ConstructionPlanes Table { get; } = new();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => IO.lift(() => Conversions.Rows(doc.NamedConstructionPlanes).Map(Entry).Strict());

    public override IO<Seq<NamedEntry>> Entries(File3dm file) => IO.lift(() => Conversions.Rows(file.AllNamedConstructionPlanes).Map(Entry).Strict());

    protected override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Reversible(doc, entry, name, static (document, from, to) => Read(document, from).Bind(plane =>
            IO.lift(() => { plane.Name = to; }) >> Put(document, to, plane) >> unless(Table.Comparer.Equals(from, to), Put(document, from, None)).As()));

    protected override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name)
        => Row(file, entry.Name).Bind(plane =>
            from deleted in Calls.Accepted(() => file.AllNamedConstructionPlanes.Delete(plane))
            from named in IO.lift(() => { plane.Name = name; })
            from added in IO.lift(() => file.AllNamedConstructionPlanes.Add(plane))
            select added);

    protected override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => Written(doc, entry.Name, None);

    protected override IO<Unit> Delete(File3dm file, NamedEntry entry) => Row(file, entry.Name).Bind(plane => Calls.Accepted(() => file.AllNamedConstructionPlanes.Delete(plane)));

    protected override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Held(doc, new ViewportSet.One(ViewportTarget.Of(viewport)));

    protected override Option<Func<RhinoDoc, NamedEntry, Transform, IO<NamedWrite>>> TransformEntry => Some(Transformed);

    protected override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import => Some(Merged);

    protected override Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => Some(Archived);

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => Some(Shown);

    private IO<ConstructionPlane> Row(File3dm file, string name) => IO.lift(() => Optional(file.AllNamedConstructionPlanes.FindName(name)).ToFin(Missing(name)));

    private static NamedEntry Entry(ConstructionPlane plane) => new(Table, plane.Name, None);

    private static IO<Option<NamedEntry>> Shown(RhinoDoc doc, Guid viewport)
        => Viewports.With(doc, new ViewportTarget.Id(viewport), row =>
            from plane in IO.lift(row.Viewport.ConstructionPlane)
            from tolerances in Tolerances.Read(doc, Viewports.SpaceIn(row.Viewport))
            from entry in IO.lift(() => Conversions.Rows(doc.NamedConstructionPlanes).Find(stored => tolerances.Matches(stored.Plane, plane)).Map(Entry))
            select entry);

    // --- [WRITES]

    public static IO<ConstructionPlane> Read(RhinoDoc doc, string name)
        => Stored(doc, name).Bind(found => IO.lift(found.ToFin(Table.Missing(name)))).OnMainThread;

    internal static IO<NamedWrite> Written(RhinoDoc doc, string name, Option<ConstructionPlane> next, [CallerMemberName] string action = "")
        => from prior in Stored(doc, name)
           from valid in next.Traverse(plane => IO.lift(Validated(plane))).As()
           from written in prior.Map(Stated) == next.Map(Stated) ? IO.pure(NamedWrite.Undoable)
               : doc.UndoRecordingEnabled
                   ? UndoRecords.Write(doc, $"{action} {name}", IO.pure(prior), row => Put(doc, name, row), next).Map(_ => NamedWrite.Undoable)
                   : Put(doc, name, next).Map(_ => new NamedWrite(Put(doc, name, prior)))
           select written;

    private static Fin<Unit> Validated(ConstructionPlane plane)
        => Fault.Unless(plane.Plane.IsValid && plane.GridSpacing is > 0d and < double.PositiveInfinity
            && plane.SnapSpacing is > 0d and < double.PositiveInfinity && plane.GridLineCount >= 0 && plane.ThickLineFrequency >= 0,
            RhinoReason.Invalid, plane.Name);

    private static IO<Option<ConstructionPlane>> Stored(RhinoDoc doc, string name)
        => IO.lift(() => Conversions.Present(doc.NamedConstructionPlanes.Find(name)).Map(index => doc.NamedConstructionPlanes[index]));

    private static IO<Unit> Put(RhinoDoc doc, string name, Option<ConstructionPlane> row)
        => row.Match(
            Some: plane => IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedConstructionPlanes.Add(plane)))).Map(unit),
            None: () => Calls.Accepted(() => doc.NamedConstructionPlanes.Delete(name)));

    private static (string Name, Plane Plane, double GridSpacing, double SnapSpacing, int GridLineCount, int ThickLineFrequency,
        bool DepthBuffered, bool ShowGrid, bool ShowAxes, bool ShowZAxis, Color ThinLine, Color ThickLine, Color XAxis, Color YAxis, Color ZAxis)
        Stated(ConstructionPlane plane)
        => (plane.Name, plane.Plane, plane.GridSpacing, plane.SnapSpacing, plane.GridLineCount, plane.ThickLineFrequency,
            plane.DepthBuffered, plane.ShowGrid, plane.ShowAxes, plane.ShowZAxis, plane.ThinLineColor, plane.ThickLineColor,
            plane.GridXColor, plane.GridYColor, plane.GridZColor);

    // --- [VIEWS]

    public static IO<ConstructionPlane> Read(ViewInfo view)
        => IO.lift(() => {
            ConstructionPlane plane = view.GetConstructionPlane();
            (plane.ShowGrid, plane.ShowAxes, plane.ShowZAxis) = (view.ShowConstructionGrid, view.ShowConstructionAxes, view.ShowConstructionZAxis);
            return plane;
        });

    public static IO<Unit> Write(ViewInfo view, ConstructionPlane plane)
        => IO.lift(Validated(plane)) >> IO.lift(() => {
            view.SetConstructionPlane(plane);
            (view.ShowConstructionGrid, view.ShowConstructionAxes, view.ShowConstructionZAxis) = (plane.ShowGrid, plane.ShowAxes, plane.ShowZAxis);
        });

    // --- [VIEWPORTS]

    public static IO<ConstructionPlane> Read(RhinoViewport viewport) => use(() => new ViewInfo(viewport)).Bind(static view => Read(view)).Bracket().OnMainThread;

    public static IO<Unit> Write(RhinoViewport viewport, ConstructionPlane plane, bool record = false)
        => (IO.lift(Validated(plane)) >> ShowZAxis(viewport, plane.ShowZAxis)
            >> (record ? IO.lift(() => viewport.PushConstructionPlane(plane)) : IO.lift(() => viewport.SetConstructionPlane(plane)))
            >> ViewportLook.Grid.Write(viewport, plane.ShowGrid)
            >> ViewportLook.Axes.Write(viewport, plane.ShowAxes)).OnMainThread;

    public static IO<Seq<Guid>> Write(RhinoDoc doc, ViewportSet viewports, ConstructionPlane plane, Redraw redraw)
        => Viewports.Edit(doc, viewports, viewport => Write(viewport, plane), redraw);

    internal static unsafe IO<Unit> ShowZAxis(RhinoViewport viewport, bool visible)
        => (Native.Available
            ? IO.lift(() => Native.Value<Unit>(viewport.Id, _ => HostNative.rhino_construction_z_axis_set((void*)Interop.NativeNonConstPointer(viewport), visible), viewport))
            : IO.lift(() => {
                ignore(Interop.NativeNonConstPointer(viewport));
                using ViewInfo view = new(viewport);
                view.ShowConstructionZAxis = visible;
            })).OnMainThread;

    internal static IO<NamedWrite> Held(RhinoDoc doc, ViewportSet set, Option<Func<RhinoViewport, IO<Unit>>> apply = default)
        => Viewports.Held(doc, set, static row => Read(row.Viewport), static (row, state) => Write(row.Viewport, state),
            apply.Map<Func<ViewportRef, IO<Unit>>>(edit => row => edit(row.Viewport)));

    // --- [EXCHANGE]

    private static IO<NamedWrite> Transformed(RhinoDoc doc, NamedEntry entry, Transform xform)
        => from dilation in IO.lift(Dilation(xform))
           from plane in Read(doc, entry.Name)
           from moved in Move(plane, xform, dilation)
           from written in Written(doc, entry.Name, plane, nameof(NamedChange.Transform))
           select written;

    private static IO<NamedWrite> Merged(RhinoDoc doc, FilePath path, Option<Seq<StateName>> names)
        => Table.Imported(doc, path, names, static archive => archive.AllNamedConstructionPlanes, static plane => plane.Name,
            (plane, scaling) => IO.lift(Dilation(scaling)).Bind(dilation => Move(plane, scaling, dilation) >> Written(doc, plane.Name, plane, nameof(NamedChange.Import))));

    private static IO<Unit> Archived(RhinoDoc doc, Seq<NamedEntry> entries, File3dm archive)
        => entries.MapM(entry => Read(doc, entry.Name).Bind(plane => IO.lift(() => archive.AllNamedConstructionPlanes.Add(plane)))).Map(unit);

    internal static IO<Unit> Move(ConstructionPlane plane, Transform xform, double dilation)
        => IO.lift(() => {
            Plane moved = plane.Plane;
            return Fault.Unless(moved.Transform(xform), RhinoReason.Declined, xform).Map(_ => {
                (plane.Plane, plane.GridSpacing, plane.SnapSpacing) = (moved, plane.GridSpacing * dilation, plane.SnapSpacing * dilation);
                return unit;
            });
        });
}
