using System.Drawing;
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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ConstructionPlaneState(StateName Name) : NamedState(ConstructionPlanes.Table, Name) {
    public Option<ViewportTarget> Source { get; init; }

    public Option<Plane> Plane { get; init; }

    public Func<ConstructionPlane, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    public ViewportSet Viewports { get; init; } = new ViewportTarget.Active();

    protected override IO<Unit> Save(RhinoDoc doc) => ConstructionPlanes.Saved(doc, this);

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => ConstructionPlanes.Held(doc, Viewports);

    protected override IO<Unit> Restore(RhinoDoc doc)
        => ConstructionPlanes.Read(doc, Name).Bind(plane => ConstructionPlanes.Write(doc, Viewports, plane, new Redraw.Silent())).Map(unit);
}

public sealed class ConstructionPlanes : NamedTable {
    private ConstructionPlanes() : base(StringComparer.OrdinalIgnoreCase) { }

    public static ConstructionPlanes Table { get; } = new();

    // --- [ROWS]

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc) => IO.lift(() => Conversions.Rows(doc.NamedConstructionPlanes).Map(Entry).Strict());

    public override IO<Seq<NamedEntry>> Entries(File3dm file) => IO.lift(() => Conversions.Rows(file.AllNamedConstructionPlanes).Map(Entry).Strict());

    protected override IO<Unit> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Reversible(doc, entry, name, static (document, from, to) => Read(document, from).Bind(plane =>
            IO.lift(() => { plane.Name = to; }) >> Put(document, to, plane) >> unless(Table.Comparer.Equals(from, to), Put(document, from, None)).As()));

    protected override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name)
        => Row(file, entry.Name).Bind(plane =>
            from deleted in Calls.Accepted(() => file.AllNamedConstructionPlanes.Delete(plane))
            from named in IO.lift(() => { plane.Name = name; })
            from added in IO.lift(() => file.AllNamedConstructionPlanes.Add(plane))
            select added);

    protected override IO<Unit> Delete(RhinoDoc doc, NamedEntry entry) => Written(doc, entry.Name, None);

    protected override IO<Unit> Delete(File3dm file, NamedEntry entry) => Row(file, entry.Name).Bind(plane => Calls.Accepted(() => file.AllNamedConstructionPlanes.Delete(plane)));

    protected override IO<DocumentHold> Hold(RhinoDoc doc, Option<Seq<Guid>> viewports) => Held(doc, ViewportSet.Of(viewports));

    protected override Option<Func<RhinoDoc, NamedEntry, Transform, IO<Unit>>> TransformEntry => Some(Transformed);

    protected override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<Unit>>> Import => Some(Merged);

    protected override Option<Func<RhinoDoc, Seq<NamedEntry>, File3dm, IO<Unit>>> Archive => Some(Archived);

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current => Some(Shown);

    public static IO<ConstructionPlane> Read(RhinoDoc doc, string name)
        => Stored(doc, name).Bind(found => IO.lift(found.ToFin(Table.Missing(name)))).OnMainThread;

    private IO<ConstructionPlane> Row(File3dm file, string name) => IO.lift(() => Optional(file.AllNamedConstructionPlanes.FindName(name)).ToFin(Missing(name)));

    private static NamedEntry Entry(ConstructionPlane plane) => new(Table, plane.Name, None);

    private static IO<Option<NamedEntry>> Shown(RhinoDoc doc, Guid viewport)
        => Viewports.With(doc, new ViewportTarget.Id(viewport), row =>
            from plane in IO.lift(row.Viewport.ConstructionPlane)
            from tolerances in Tolerances.Read(doc, Viewports.SpaceIn(row.Viewport))
            from entry in IO.lift(() => Conversions.Rows(doc.NamedConstructionPlanes).Find(stored => tolerances.Matches(stored.Plane, plane)).Map(Entry))
            select entry);

    // --- [WRITES]

    internal static IO<Unit> Saved(RhinoDoc doc, ConstructionPlaneState state)
        => from source in state.Source.Match(
               Some: target => Viewports.With(doc, target, static row => Read(row.Viewport)),
               None: () => state.Plane.IsSome ? IO.lift(static () => new ConstructionPlane()) : Read(doc, state.Name))
           from placed in IO.lift(() => state.Plane.Iter(plane => source.Plane = plane))
           from staged in state.Stage(source)
           from named in IO.lift(() => { source.Name = state.Name; })
           from written in Written(doc, state.Name, source)
           select written;

    private static IO<Unit> Written(RhinoDoc doc, string name, Option<ConstructionPlane> next)
        => from prior in Stored(doc, name)
           from valid in next.Traverse(plane => IO.lift(Validated(plane))).As()
           from written in unless(prior.Map(Stated) == next.Map(Stated), UndoRecords.Write(doc, name, IO.pure(prior), row => Put(doc, name, row), next)).As()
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
        => Viewports.Edit(doc, viewports, row => Write(row.Viewport, plane), redraw);

    internal static unsafe IO<Unit> ShowZAxis(RhinoViewport viewport, bool visible)
        => (Native.Available
            ? IO.lift(() => Native.Value<Unit>(viewport.Id, _ => HostNative.rhino_construction_z_axis_set((CRhinoViewport*)Interop.NativeNonConstPointer(viewport), visible), viewport))
            : IO.lift(() => {
                ignore(Interop.NativeNonConstPointer(viewport));
                using ViewInfo view = new(viewport);
                view.ShowConstructionZAxis = visible;
            })).OnMainThread;

    internal static IO<DocumentHold> Held(RhinoDoc doc, ViewportSet set)
        => Viewports.Held(doc, set, static row => Read(row.Viewport), static (row, state) => Write(row.Viewport, state));

    // --- [EXCHANGE]

    private static IO<Unit> Transformed(RhinoDoc doc, NamedEntry entry, Transform xform)
        => from dilation in IO.lift(Dilation(xform))
           from plane in Read(doc, entry.Name)
           from moved in Move(plane, xform, dilation)
           from written in Written(doc, entry.Name, plane)
           select written;

    private static IO<Unit> Merged(RhinoDoc doc, FilePath path, Option<Seq<StateName>> names)
        => Table.Imported(doc, path, names, static archive => archive.AllNamedConstructionPlanes, static plane => plane.Name,
            (plane, scaling) => IO.lift(Dilation(scaling)).Bind(dilation => Move(plane, scaling, dilation) >> Written(doc, plane.Name, plane)));

    private static IO<Unit> Archived(RhinoDoc doc, Seq<NamedEntry> entries, File3dm archive)
        => entries.IterM(entry => Read(doc, entry.Name).Bind(plane => IO.lift(() => archive.AllNamedConstructionPlanes.Add(plane))));

    internal static IO<Unit> Move(ConstructionPlane plane, Transform xform, double dilation)
        => IO.lift(() => {
            Plane moved = plane.Plane;
            return Fault.Unless(moved.Transform(xform), RhinoReason.Declined, xform).Map(_ => {
                (plane.Plane, plane.GridSpacing, plane.SnapSpacing) = (moved, plane.GridSpacing * dilation, plane.SnapSpacing * dilation);
                return unit;
            });
        });
}
