using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Display.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A construction plane the document keeps with its grid, and the plane any viewport works on")]
public sealed record ConstructionPlaneState(string Name) : NamedState(Table, Name) {
    public static NamedTable Table { get; } = new(StringComparer.OrdinalIgnoreCase, static doc => IO.lift(() =>
        Conversions.Rows(doc.NamedConstructionPlanes).Map<NamedState>(static plane => new ConstructionPlaneState(plane.Name)).Strict())) {
        Hold = static (doc, viewports) => Held(doc, ViewportSet.Of(viewports)),
        Importing = Some<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>>(static (doc, path, names) =>
            NamedViewState.Imported(doc, path, names, static archive => Conversions.Rows(archive.AllNamedConstructionPlanes), static plane => plane.Name,
                (plane, scaling) => Moved(plane, scaling) >> Written(doc, plane.Name, plane))),
    };

    [Description("Saves the plane of this viewport. With neither a source nor a plane, the stored plane is saved again")]
    public Option<ViewportTarget> Source { get; init; }

    public Option<Plane> Plane { get; init; }

    [Description("Changes the plane and its grid before they are stored")]
    public Func<ConstructionPlane, IO<Unit>> Stage { get; init; } = static _ => unitIO;

    public ViewportSet Viewports { get; init; } = ViewportTarget.Active;

    // --- [STATE]

    protected override IO<Unit> SaveCore(RhinoDoc doc)
        => from source in Source.Match(
               Some: target => Documents.Views.Viewports.With(doc, target, static row => Read(row.Viewport)),
               None: () => Plane.IsSome ? IO.lift(static () => new ConstructionPlane()) : Read(doc))
           from placed in IO.lift(() => Plane.Iter(plane => source.Plane = plane))
           from staged in Stage(source)
           from named in IO.lift(() => { source.Name = Name; })
           from written in Written(doc, Name, source)
           select written;

    protected override IO<Unit> RestoreCore(RhinoDoc doc) => Read(doc).Bind(plane => Write(doc, Viewports, plane, new Redraw.Silent())).Map(unit);

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to)
        => (this with { Name = from }).Read(doc).Bind(plane => IO.lift(() => { plane.Name = to; }) >> Put(doc, to, plane) >> unless(Table.Names.Equals(from, to), Put(doc, from, None)).As());

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => Written(doc, Name, None);

    protected override IO<Unit> ArchiveCore(RhinoDoc doc, File3dm archive) => Read(doc).Bind(plane => IO.lift(() => archive.AllNamedConstructionPlanes.Add(plane)));

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => Held(doc, Viewports);

    [Description("Moves, turns or scales the stored plane and its grid")]
    public IO<Unit> TransformBy(RhinoDoc doc, Transform xform)
        => Edited(doc, Read(doc).Bind(plane => Moved(plane, xform) >> Written(doc, Name, plane)), new Redraw.AllViews(Deferred: true));

    // --- [READING]

    [Description("Finds the named plane a viewport works on")]
    public static IO<Option<ConstructionPlaneState>> Current(RhinoDoc doc, ViewportTarget viewport)
        => Documents.Views.Viewports.With(doc, viewport, row =>
            from plane in IO.lift(row.Viewport.ConstructionPlane)
            from tolerances in Tolerances.Read(doc, Documents.Views.Viewports.SpaceIn(row.Viewport))
            from found in IO.lift(() => Conversions.Rows(doc.NamedConstructionPlanes).Find(stored => tolerances.Matches(stored.Plane, plane)).Map(static stored => new ConstructionPlaneState(stored.Name)))
            select found);

    public IO<ConstructionPlane> Read(RhinoDoc doc) => Stored(doc, Name).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, Name)))).OnMainThread;

    [Description("The plane of a viewport with its grid, and which parts of the grid it shows")]
    public static IO<ConstructionPlane> Read(RhinoViewport viewport) => use(() => new ViewInfo(viewport)).Bind(static view => Read(view)).Bracket().OnMainThread;

    public static IO<ConstructionPlane> Read(ViewInfo view)
        => IO.lift(() => {
            ConstructionPlane plane = view.GetConstructionPlane();
            (plane.ShowGrid, plane.ShowAxes, plane.ShowZAxis) = (view.ShowConstructionGrid, view.ShowConstructionAxes, view.ShowConstructionZAxis);
            return plane;
        });

    // --- [WRITING]

    public static IO<Seq<Guid>> Write(RhinoDoc doc, ViewportSet viewports, ConstructionPlane plane, Redraw redraw)
        => Documents.Views.Viewports.Edit(doc, viewports, row => Write(row.Viewport, plane), redraw);

    public static IO<Unit> Write(RhinoViewport viewport, ConstructionPlane plane, bool record = false)
        => (IO.lift(Validated(plane)) >> IO.lift(() => Documents.Views.Viewports.WriteInfo(viewport, view => view.ShowConstructionZAxis = plane.ShowZAxis))
            >> (record ? IO.lift(() => viewport.PushConstructionPlane(plane)) : IO.lift(() => viewport.SetConstructionPlane(plane)))
            >> IO.lift(() => { (viewport.ConstructionGridVisible, viewport.ConstructionAxesVisible) = (plane.ShowGrid, plane.ShowAxes); })).OnMainThread;

    public static IO<Unit> Write(ViewInfo view, ConstructionPlane plane)
        => IO.lift(Validated(plane)) >> IO.lift(() => {
            view.SetConstructionPlane(plane);
            (view.ShowConstructionGrid, view.ShowConstructionAxes, view.ShowConstructionZAxis) = (plane.ShowGrid, plane.ShowAxes, plane.ShowZAxis);
        });

    private static IO<DocumentHold> Held(RhinoDoc doc, ViewportSet set)
        => Documents.Views.Viewports.Held(doc, set, static row => Read(row.Viewport), static (row, state) => Write(row.Viewport, state));

    internal static IO<Unit> Moved(ConstructionPlane plane, Transform xform)
        => IO.lift(() => {
            Plane moved = plane.Plane;
            return from dilation in NamedViewState.Dilation(xform)
                   from placed in Fault.Unless(moved.Transform(xform), RhinoReason.Declined, xform)
                   select ignore((plane.Plane, plane.GridSpacing, plane.SnapSpacing) = (moved, plane.GridSpacing * dilation, plane.SnapSpacing * dilation));
        });

    // --- [ROWS]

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
}
