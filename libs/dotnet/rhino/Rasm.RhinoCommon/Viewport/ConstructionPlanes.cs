using System.ComponentModel;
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

public sealed record ConstructionPlaneState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() =>
        Conversions.Rows(doc.NamedConstructionPlanes).Map<NamedState>(static plane => new ConstructionPlaneState(plane.Name)).Strict())) {
        Hold = static (doc, viewports) => ConstructionPlanes.Held(doc, ViewportSet.Of(viewports)),
        Importing = Some<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>>(ConstructionPlanes.Merged),
    };

    [Description("Saves the plane of this viewport. With neither a source nor a plane, the stored plane is saved again")]
    public Option<ViewportTarget> Source { get; init; }

    public Option<Plane> Plane { get; init; }

    [Description("Changes the plane and its grid before they are stored")]
    public Func<ConstructionPlane, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    public ViewportSet Viewports { get; init; } = new ViewportTarget.Active();

    protected override IO<Unit> SaveCore(RhinoDoc doc) => ConstructionPlanes.Saved(doc, this);

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => ConstructionPlanes.Read(doc, Name).Bind(plane => ConstructionPlanes.Write(doc, Viewports, plane, new Redraw.Silent())).Map(unit);

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to)
        => ConstructionPlanes.Read(doc, from).Bind(plane => IO.lift(() => { plane.Name = to; }) >> ConstructionPlanes.Put(doc, to, plane)
            >> unless(Table.Names.Equals(from, to), ConstructionPlanes.Put(doc, from, None)).As());

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => ConstructionPlanes.Written(doc, Name, None);

    protected override IO<Unit> ArchiveCore(RhinoDoc doc, File3dm archive)
        => ConstructionPlanes.Read(doc, Name).Bind(plane => IO.lift(() => archive.AllNamedConstructionPlanes.Add(plane)));

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => ConstructionPlanes.Held(doc, Viewports);

    [Description("Moves, turns or scales the stored plane and its grid")]
    public IO<Unit> TransformBy(RhinoDoc doc, Transform xform)
        => Edited(doc,
            from dilation in IO.lift(NamedViews.Dilation(xform))
            from plane in ConstructionPlanes.Read(doc, Name)
            from moved in ConstructionPlanes.Move(plane, xform, dilation)
            from written in ConstructionPlanes.Written(doc, Name, plane)
            select written, new Redraw.AllViews(Deferred: true));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ConstructionPlanes {

    // --- [ROWS]

    public static IO<ConstructionPlane> Read(RhinoDoc doc, string name)
        => Stored(doc, name).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, name)))).OnMainThread;

    [Description("Finds the named plane a viewport works on")]
    public static IO<Option<ConstructionPlaneState>> Current(RhinoDoc doc, Guid viewport)
        => Viewports.With(doc, new ViewportTarget.Id(viewport), row =>
            from plane in IO.lift(row.Viewport.ConstructionPlane)
            from tolerances in Tolerances.Read(doc, Viewports.SpaceIn(row.Viewport))
            from found in IO.lift(() => Conversions.Rows(doc.NamedConstructionPlanes).Find(stored => tolerances.Matches(stored.Plane, plane)).Map(static stored => new ConstructionPlaneState(stored.Name)))
            select found);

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

    internal static IO<Unit> Written(RhinoDoc doc, string name, Option<ConstructionPlane> next)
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

    internal static IO<Unit> Put(RhinoDoc doc, string name, Option<ConstructionPlane> row)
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

    internal static IO<Unit> Merged(RhinoDoc doc, FilePath path, Option<Seq<string>> names)
        => NamedViews.Imported(doc, path, names, static archive => archive.AllNamedConstructionPlanes, static plane => plane.Name,
            (plane, scaling) => IO.lift(NamedViews.Dilation(scaling)).Bind(dilation => Move(plane, scaling, dilation) >> Written(doc, plane.Name, plane)));

    internal static IO<Unit> Move(ConstructionPlane plane, Transform xform, double dilation)
        => IO.lift(() => {
            Plane moved = plane.Plane;
            return Fault.Unless(moved.Transform(xform), RhinoReason.Declined, xform).Map(_ => {
                (plane.Plane, plane.GridSpacing, plane.SnapSpacing) = (moved, plane.GridSpacing * dilation, plane.SnapSpacing * dilation);
                return unit;
            });
        });
}
