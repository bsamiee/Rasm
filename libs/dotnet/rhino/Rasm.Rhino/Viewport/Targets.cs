using System.Collections.Generic;
using System.Runtime.Versioning;
using Eto.Drawing;
using Rasm.Rhino.Display;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Persistence;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime.InteropWrappers;
using Rhino.UI;

namespace Rasm.Rhino.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion]
public abstract partial record ViewportTarget {
    public sealed record Active : ViewportTarget;

    public sealed record Named(string Name) : ViewportTarget;

    public sealed record Id(Guid ViewportId) : ViewportTarget;

    public sealed record Serial(uint ViewSerial) : ViewportTarget;

    public static ViewportTarget Of(Option<Guid> viewport) => viewport.Match<ViewportTarget>(Some: static id => new Id(id), None: static () => new Active());
}

[RegularUnion]
public abstract partial record ViewportSet {
    public sealed record One(ViewportTarget Target) : ViewportSet;

    public sealed record Every(ViewTypeFilter Filter, bool Details) : ViewportSet;

    public sealed record Group(ComponentRef<PageViewGroup> Address, bool Details) : ViewportSet;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ViewportRef : IDisposable {
    internal ViewportRef(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> pending) => (View, Viewport, Pending) = (view, viewport, pending);

    public RhinoView View { get; }

    public RhinoViewport Viewport { get; }

    internal Option<DetailViewObject> Pending { get; }

    internal IO<Unit> Commit =>
        Pending.Match(Some: static detail => Products.Accepted(() => detail.CommitViewportChanges()), None: static () => IO.pure(unit));

    public void Dispose() => Viewport.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Viewports {

    // --- [RESOLUTION]

    public static IO<ViewportRef> Resolve(RhinoDoc doc, ViewportTarget target) =>
        IO.lift(() => Found(doc, target).ToFin(Fault.Of(RhinoReason.Missing, target))).Bind(static row => use(() => row));

    public static IO<Seq<ViewportRef>> Resolve(RhinoDoc doc, ViewportSet set) =>
        set.Switch(
            doc,
            one: static (document, one) => Resolve(document, one.Target).Map(static row => Seq(row)),
            every: static (document, every) => Products.Acquired(IO.lift(() => toSeq(document.Views.GetViewList(every.Filter)) switch {
                var views => (views.Filter(static view => view is not RhinoPageView).Map(static view => new ViewportRef(view, view.MainViewport, None))
                    + Members(Pages(views.Choose(static view => Optional(view as RhinoPageView))), every.Details)).Strict(),
            })),
            group: static (document, grouped) =>
                from found in Rows.Find(document.PageViewGroups, grouped.Address)
                from rows in Products.Acquired(IO.lift(() => Members(Pages(found.GetMembers()), grouped.Details)))
                select rows);

    public static IO<T> With<T>(RhinoDoc doc, ViewportTarget target, Func<ViewportRef, IO<T>> body) =>
        Resolve(doc, target).Bind(body).Bracket();

    internal static Seq<RhinoPageView> Pages(IEnumerable<RhinoPageView> pages) =>
        toSeq(pages.OrderBy(static page => page.PageNumber)).Strict();

    private static Seq<ViewportRef> Members(Seq<RhinoPageView> pages, bool details) =>
        pages.Bind(page => new ViewportRef(page, page.MainViewport, None)
            .Cons(details ? toSeq(page.GetDetailViews()).Map(detail => Detailed(page, detail)) : Seq<ViewportRef>())).Strict();

    private static ViewportRef Detailed(RhinoPageView page, DetailViewObject detail) =>
        detail.IsActive ? new ViewportRef(page, page.ActiveViewport, None) : new ViewportRef(page, detail.Viewport, Some(detail));

    private static Option<ViewportRef> Found(RhinoDoc doc, ViewportTarget target) =>
        target.Switch(
            doc,
            active: static (document, _) => Optional(document.Views.ActiveView).Map(static view => new ViewportRef(view, view.ActiveViewport, None)),
            named: static (document, named) => Optional(document.Views.Find(named.Name, compareCase: false)).Map(static view => new ViewportRef(view, view.MainViewport, None)),
            id: static (document, id) => document.Objects.FindId(id.ViewportId) is DetailViewObject detail
                ? Optional(detail.ParentPageView).Map(page => Detailed(page, detail))
                : Optional(document.Views.Find(id.ViewportId)).Map(static view => new ViewportRef(view, view.MainViewport, None)),
            serial: static (document, serial) => Optional(RhinoView.FromRuntimeSerialNumber(serial.ViewSerial))
                .Filter(view => view.Document?.RuntimeSerialNumber == document.RuntimeSerialNumber)
                .Map(static view => new ViewportRef(view, view.MainViewport, None)));

    internal static IO<Unit> Activate(RhinoPageView page, Option<Guid> detail) =>
        detail.Match(
            Some: id => Products.Accepted(() => page.SetActiveDetail(id)),
            None: () => IO.lift(page.SetPageAsActive));

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet set, Func<RhinoViewport, IO<Unit>> edit, RedrawPolicy redraw) =>
        Commits.WithinRedraw(doc, redraw, Resolve(doc, set).Bind(rows => Products.Each(rows.Map(row =>
            from before in IO.lift(() => (row.Viewport.Id, row.Viewport.ChangeCounter))
            from edited in edit(row.Viewport)
            let moved = row.Viewport.ChangeCounter != before.ChangeCounter
            from committed in when(moved, row.Commit).As()
            select Conversions.Present(moved, before.Id)))).Map(static moved => moved.Somes().Strict()).Bracket());

    // --- [HOLDS]

    internal static IO<NamedWrite> Held<T>(RhinoDoc doc, ViewportSet set, Func<RhinoViewport, T> read, Func<RhinoViewport, T, IO<Unit>> write, Action<T> release) =>
        from held in (from rows in Resolve(doc, set)
                      from states in IO.lift(() => rows.Map(row => (row.Viewport.Id, State: read(row.Viewport))).Strict())
                      select states).Bracket()
        select new NamedWrite(
            Products.Each(held.Map(row => Edit(doc, new ViewportSet.One(new ViewportTarget.Id(row.Id)), viewport => write(viewport, row.State), new RedrawPolicy.AllViews(Deferred: true)))).Map(unit),
            IO.lift(() => held.Iter(row => release(row.State))));

    internal static IO<NamedWrite> Restored(RhinoDoc doc, ViewportSet set, IO<NamedWrite> hold, Func<RhinoViewport, IO<Unit>> edit) =>
        from held in hold
        from restored in Edit(doc, set, edit, new RedrawPolicy.Silent()).Catch(error => NamedWrite.Undone([held]) >> IO.fail<Seq<Guid>>(error)).As()
        select held;

    // --- [SIGNALS]

    public static readonly DocumentEvent<DrawEventArgs> ProjectionChanged =
        Subscriptions.Inline<DrawEventArgs>(static h => DisplayPipeline.ViewportProjectionChanged += h, static h => DisplayPipeline.ViewportProjectionChanged -= h)
            .DistinctUntilChanged(static args => (Document: Conversions.Serial(args.RhinoDoc), Viewport: args.Viewport.Id), static args => args.Viewport.ChangeCounter)
            .Documents(static args => args.RhinoDoc);

    internal static readonly DocumentEvent<PageViewSpaceChangeEventArgs> s_activeDetailChanged =
        Subscriptions.On<PageViewSpaceChangeEventArgs>(static h => RhinoPageView.PageViewSpaceChange += h, static h => RhinoPageView.PageViewSpaceChange -= h)
            .Documents(static args => args.PageView?.Document);

    public static HostEvent<Guid> Changed(RhinoDoc doc) =>
        doc.RuntimeSerialNumber switch {
            var serial => Subscriptions.Merged(
                Subscriptions.Merged(
                        Subscriptions.On<ViewEventArgs>(static h => RhinoView.Rename += h, static h => RhinoView.Rename -= h),
                        Subscriptions.On<ViewEventArgs>(static h => RhinoView.SetActive += h, static h => RhinoView.SetActive -= h),
                        Subscriptions.On<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h))
                    .Documents(static args => args.View.Document).In(serial).Choose(static args => Some(args.View.ActiveViewportID)),
                ProjectionChanged.In(serial).Choose(static args => Some(args.Viewport.Id)),
                DisplayModes.Switches.In(serial).Choose(static args => Optional(args.Viewport).Map(static viewport => viewport.Id)),
                s_activeDetailChanged.In(serial)
                    .Choose(static args => Conversions.Present(args.NewActiveDetailId) || Optional(args.PageView).Map(static page => page.MainViewport.Id)),
                Subscriptions.On<PageViewPropertiesChangeEventArgs>(static h => RhinoPageView.PageViewPropertiesChange += h, static h => RhinoPageView.PageViewPropertiesChange -= h)
                    .Documents(static args => args.DocumentSerialNumber).In(serial).Choose(static args => Optional(args.PageView).Map(static page => page.MainViewport.Id))),
        };

    public static HostEvent<RhinoView> Framed(RhinoDoc doc) =>
        Subscriptions.On<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h)
            .Documents(static args => args.View.Document).In(doc.RuntimeSerialNumber)
            .Choose(static args => Some(args.View))
            .DistinctUntilChanged(static view => view.RuntimeSerialNumber, static view => view.ScreenRectangle);

    // --- [STORES]

    public static Preference<T> Member<T>(RhinoDoc doc, ViewportTarget target, Func<RhinoViewport, IO<T>> read, Func<RhinoViewport, T, IO<Unit>> write) where T : notnull =>
        Preference.Of(
            With(doc, target, row => read(row.Viewport)),
            value => Edit(doc, new ViewportSet.One(target), port => write(port, value), new RedrawPolicy.AllViews(Deferred: true)).Map(unit),
            Some(Changed(doc).Choose(id => Conversions.Present(Found(doc, target).Exists(row => {
                using (row)
                    return row.Viewport.Id == id;
            }), unit))));

    // --- [SCREENS]

    public static IO<RectangleF> Frame(RhinoView view) =>
        from window in IO.lift(() => Conversions.Required(RhinoEtoApp.MainWindowForDocument(view.Document)))
        let frame = view.ScreenRectangle
        select new RectangleF(frame.X, frame.Y, frame.Width, frame.Height) / window.LogicalPixelSize;

    // --- [VISIBILITY]

    /// <summary>Finds visible document objects in a live view or a rectangle in its client pixels.</summary>
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<Guid>> Visible(RhinoView view, Option<System.Drawing.Rectangle> region = default) =>
        (from ids in use(static () => new SimpleArrayGuid())
         from found in Native.Call<Unit>((view.RuntimeSerialNumber, region), (_, _) => {
             System.Drawing.Rectangle area = region.IfNone(default(System.Drawing.Rectangle));
             return NativeMethods.rasm_rhino_view_visible_read(view.RuntimeSerialNumber, region.IsSome ? &area : null, (void*)ids.NonConstPointer());
         })
         select toSeq(ids.ToArray()).Strict()).Bracket();

    /// <summary>Reads the object and optional component at each client-pixel location in a live model view.</summary>
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Seq<Option<(Guid Object, Option<ComponentIndex> Component)>>> Under(RhinoView view, Seq<System.Drawing.Point> points) =>
        from coordinates in IO.lift(points.ToArray)
        let hits = new rasm_rhino_screen_hit[coordinates.Length]
        from found in Native.Call<Unit>(view.RuntimeSerialNumber, (_, _) => {
            fixed (System.Drawing.Point* at = coordinates)
            fixed (rasm_rhino_screen_hit* output = hits)
                return NativeMethods.rasm_rhino_view_hits_read(view.RuntimeSerialNumber, at, output, (nuint)coordinates.Length);
        })
        select toSeq(hits).Map(static hit => Conversions.Present(hit.object_id).Map(id => (
            Object: id,
            Component: Conversions.Present(new ComponentIndex((ComponentIndexType)hit.component_type, hit.component_index))))).Strict();

    // --- [SPACES]

    public static LengthUnit Units(RhinoDoc doc, Option<RhinoViewport> viewport) =>
        viewport.Exists(static found => found.ViewportType is ViewportType.PageViewMainViewport) ? doc.PageUnits : doc.ModelUnits;
}
