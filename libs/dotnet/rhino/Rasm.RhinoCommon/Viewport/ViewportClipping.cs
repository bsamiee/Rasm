using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

public static class ViewportClipping {
    public static IO<Seq<(ViewportTarget Target, HashSet<Guid> Planes)>> Read(RhinoDoc doc, ViewportSet set)
        => Viewports.Resolve(doc, set)
            .Bind(rows => rows.MapM(row => IO.lift(() => (row.Target, Linked(doc, row))).OnMainThread))
            .Bracket();

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet set, Func<ViewportTarget, HashSet<Guid>, HashSet<Guid>> change, Redraw redraw)
        => Commits.Drawn(doc, redraw, Viewports.Resolve(doc, set).Bind(rows => Planned(doc, rows, change)).Bracket()).OnMainThread;

    public static Preference<ViewSectionBehavior> SectionBehavior(RhinoDoc doc, ViewportTarget target)
        => Viewports.Member(doc, target, static viewport => use(() => new ViewInfo(viewport)).Map(static view => view.SectionBehavior).Bracket(), SetSectionBehavior);

    internal static IO<Unit> SetSectionBehavior(RhinoViewport viewport, ViewSectionBehavior behavior)
        => IO.lift(() => Conversions.Known(behavior)).Bind(valid => IO.lift(() => {
            ignore(Interop.NativeNonConstPointer(viewport));
            using ViewInfo view = new(viewport);
            view.SectionBehavior = valid;
        })).OnMainThread;

    internal static HashSet<Guid> Linked(RhinoDoc doc, ViewportRef row)
        => toHashSet(Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(row.Viewport, includeHidden: true)).Map(static clip => clip.Id));

    internal static IO<Unit> Restore(RhinoDoc doc, ViewportRef row, HashSet<Guid> planes)
        => Planned(doc, Seq(row), (_, _) => planes).Map(unit);

    private static IO<Seq<Guid>> Planned(RhinoDoc doc, Seq<ViewportRef> rows, Func<ViewportTarget, HashSet<Guid>, HashSet<Guid>> change)
        => (from edits in IO.lift(() => rows.Bind(row => {
               HashSet<Guid> current = Linked(doc, row);
               HashSet<Guid> wanted = change(row.Target, current);
               return toSeq(wanted - current).Map(plane => (Plane: plane, Viewport: row.Id, Enable: true))
                   + toSeq(current - wanted).Map(plane => (Plane: plane, Viewport: row.Id, Enable: false));
           }).Strict())
           let byPlane = edits.ToLookup(static edit => edit.Plane)
           let target = new ObjectTarget.Ids(toSeq(byPlane.Select(static edits => edits.Key)))
           from found in target.In(doc)
           from planes in IO.lift(Calls.Each(found, static (obj, _) => Conversions.Cast<ClippingPlaneObject>(obj, obj.Id)))
           let changes = planes.Map(plane => {
               HashSet<Guid> prior = toHashSet(plane.ClippingPlaneGeometry.ViewportIds());
               return (Plane: plane, Prior: prior, Wanted: prior - toHashSet(byPlane[plane.Id].Where(static edit => !edit.Enable).Select(static edit => edit.Viewport))
                   + toHashSet(byPlane[plane.Id].Where(static edit => edit.Enable).Select(static edit => edit.Viewport)));
           }).Strict()
           from changed in changes.IsEmpty ? IO.pure(Seq<Guid>()) : Commits.Commit(doc, nameof(Edit),
               EditTransaction.Run(transaction => changes.MapM(change =>
                   transaction.Apply(Assigned(change.Plane, change.Wanted).Map(_ => change.Plane.Id),
                       id => ObjectTarget.Resolve<ClippingPlaneObject, ClippingPlaneSurface>(doc, id)
                           .Bind(row => Assigned(row.Object, change.Prior))))), new Redraw.Silent()).Map(static written => written.Value)
           select changed).OnMainThread;

    private static IO<Unit> Assigned(ClippingPlaneObject plane, HashSet<Guid> viewports)
        => IO.lift(() => plane.ClippingPlaneGeometry).Bind(surface => unless(toHashSet(surface.ViewportIds()) == viewports,
            EditStage.InPlace<ClippingPlaneSurface>().Apply(surface, [ClippingPlanes.Viewports(toSeq(viewports))])
                .Bind(_ => Calls.Accepted(plane.CommitChanges))).As());
}
