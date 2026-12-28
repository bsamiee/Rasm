using System.Collections.Generic;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Eto.Drawing;
using ObjCRuntime;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ViewportTarget {
    public sealed record Active : ViewportTarget;

    public sealed record Named(string Name) : ViewportTarget;

    public sealed record Id(Guid ViewportId) : ViewportTarget;

    public sealed record Detail(Guid Object, Option<Guid> Layout = default) : ViewportTarget;

    public sealed record Serial(uint ViewSerial) : ViewportTarget;

    public static ViewportTarget Of(Option<Guid> viewport) => viewport.Map<ViewportTarget>(static id => new Id(id)).IfNone(static () => new Active());
}

public closed record ViewportFocus {
    public sealed record Model(Guid View) : ViewportFocus;

    public sealed record Sheet(Guid View) : ViewportFocus;

    public sealed record Detail(Guid View, Guid Object) : ViewportFocus;

    public abstract Guid View { get; init; }

    internal static ViewportFocus Of(RhinoView view, Option<Guid> detail)
        => view is RhinoPageView page
            ? detail.Match<ViewportFocus>(Some: id => new Detail(page.MainViewport.Id, id), None: () => new Sheet(page.MainViewport.Id))
            : new Model(view.MainViewport.Id);

    public ViewportTarget Target
        => this switch {
            Detail { Object: var detail } => new ViewportTarget.Detail(detail, View),
            Model or Sheet => new ViewportTarget.Id(View),
        };
}

public closed record ViewportSet {
    public sealed record One(ViewportTarget Target) : ViewportSet;

    public sealed record Many(Seq<ViewportTarget> Targets) : ViewportSet;

    public sealed record Every(ViewTypeFilter Filter, bool Details) : ViewportSet;

    public sealed record Group(ComponentRef<PageViewGroup> Address, bool Details) : ViewportSet;

    internal static ViewportSet Of(Option<Seq<Guid>> viewports)
        => viewports.Match<ViewportSet>(
            Some: static ids => new Many(ids.Map<ViewportTarget>(static id => new ViewportTarget.Id(id)).Strict()),
            None: static () => new One(new ViewportTarget.Active()));
}

internal readonly record struct ViewportScreen(Transform Matrix, System.Drawing.Rectangle Port) {
    internal Option<Point2d> Project(Point3d point) {
        System.Drawing.Rectangle port = Port;
        return Viewports.ClientPoint(Matrix, point).Map(at => Viewports.ToLocal(port, at));
    }
}

[SmartEnum]
public sealed partial class ViewportLook {
    public static readonly ViewportLook Grid = new(
        static viewport => IO.lift(() => viewport.ConstructionGridVisible),
        static (viewport, value) => IO.lift(() => { viewport.ConstructionGridVisible = value; }));

    public static readonly ViewportLook Axes = new(
        static viewport => IO.lift(() => viewport.ConstructionAxesVisible),
        static (viewport, value) => IO.lift(() => { viewport.ConstructionAxesVisible = value; }));

    public static readonly ViewportLook ConstructionZAxis = new(
        static viewport => use(() => new ViewInfo(viewport)).Map(static view => view.ShowConstructionZAxis).Bracket(),
        ConstructionPlanes.ShowZAxis);

    public static readonly ViewportLook WorldAxes = new(
        static viewport => IO.lift(() => viewport.WorldAxesVisible),
        static (viewport, value) => IO.lift(() => { viewport.WorldAxesVisible = value; }));

    public static readonly ViewportLook Wallpaper = new(
        static viewport => IO.lift(() => viewport.WallpaperVisible),
        static (viewport, value) => Calls.Accepted(() => viewport.SetWallpaper(viewport.WallpaperFilename, viewport.WallpaperGrayscale, value)));

    [UseDelegateFromConstructor]
    internal partial IO<bool> Read(RhinoViewport viewport);

    [UseDelegateFromConstructor]
    internal partial IO<Unit> Write(RhinoViewport viewport, bool value);

    public Preference<bool> Of(RhinoDoc doc, ViewportTarget target) => Viewports.Member(doc, target, Read, Write);
}

public closed record ViewEvent {
    public sealed record DisplayModeWritten(Guid Mode) : ViewEvent;

    public sealed record BeforePostReadViewUpdate(RhinoDoc Document, bool Merge) : ViewEvent;

    public static EventFamily<ViewEvent> Events { get; } = new(
        nameof(ViewEvent),
        static raised => raised switch {
            DisplayModeWritten => None,
            BeforePostReadViewUpdate { Document: var document } => Some(document.RuntimeSerialNumber),
        },
        EventRow.Of<ViewEvent, DisplayModeWritten>(rhino_event_kind.display_mode_written, static raised => Some(new DisplayModeWritten(raised.Id))),
        EventRow.Of<ViewEvent, BeforePostReadViewUpdate>(
            rhino_event_kind.before_post_read_view_update,
            static raised => raised.Document.Map(document => new BeforePostReadViewUpdate(document, raised.Flag))));
}

public sealed record ViewportDrawing {
    public Option<ObjectTarget> Objects { get; init; }

    public Option<uint> LevelOfDetail { get; init; }

    public Option<int> Samples { get; init; }

    public Option<Transform> ModelPose { get; init; }

    public Option<(int Mark, Transform Pose)> MarkedPose { get; init; }

    public Option<double> FrameRate { get; init; }

    public Option<bool> Downgrades { get; init; }

    public IO<T> During<T>(RhinoDoc doc, ViewportTarget target, IO<T> body)
        => Viewports.With(doc, target, row =>
            from found in Objects.Traverse(objects => objects.In(doc)).As()
            let flags = (Objects.IsSome ? rhino_viewport_flags.objects : default)
                | (LevelOfDetail.IsSome ? rhino_viewport_flags.level_of_detail : default)
                | (Samples.IsSome ? rhino_viewport_flags.samples : default)
                | (ModelPose.IsSome ? rhino_viewport_flags.model_pose : default)
                | (MarkedPose.IsSome ? rhino_viewport_flags.marked_pose : default)
                | (FrameRate.IsSome ? rhino_viewport_flags.frame_rate : default)
                | (Downgrades.IsSome ? rhino_viewport_flags.downgrade : default)
            let serial = doc.RuntimeSerialNumber
            let pinned = found.ToSeq().Flatten().Map(held => new rhino_object { document = serial, id = held.Id }).Strict()
            from applied in when(flags is not rhino_viewport_flags.none, Applied(serial, row.Id, pinned, flags).Map(unit)).As()
            from value in body
            select value);

    private unsafe IO<rhino_handle> Applied(uint document, Guid viewport, Seq<rhino_object> objects, rhino_viewport_flags flags)
        => Native.Acquire(viewport, (session, handle) => {
            fixed (rhino_object* pinned = objects.AsSpan()) {
                rhino_viewport_settings settings = new() {
                    document = document,
                    viewport = viewport,
                    objects = pinned,
                    object_count = (nuint)objects.Count,
                    model_pose = Conversions.Unset(ModelPose),
                    marked_pose = Conversions.Unset(MarkedPose.Map(static marked => marked.Pose)),
                    mark = Conversions.Unset(MarkedPose.Map(static marked => marked.Mark)),
                    level_of_detail = Conversions.Unset(LevelOfDetail),
                    frame_rate = Conversions.Unset(FrameRate),
                    samples = Conversions.Unset(Samples),
                    flags = flags,
                    downgrade = Downgrades.IfNone(noneValue: false),
                };
                return HostNative.rhino_viewport_settings_add(session, &settings, handle);
            }
        });
}

internal readonly record struct ViewportIdentity(uint Document, uint View, Guid Id) {
    internal static Option<ViewportIdentity> Of(RhinoView? view, Guid id)
        => view is { Document: { IsClosing: false } owner } && id != Guid.Empty
            ? Some(new ViewportIdentity(owner.RuntimeSerialNumber, view.RuntimeSerialNumber, id)) : None;
}

public sealed class ViewportRef : IDisposable {
    internal ViewportRef(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> detail = default, bool pending = false) {
        (View, Viewport, Detail) = (view, viewport, detail);
        Pending = detail.Filter(_ => pending);
        Id = Pending.Map(static held => held.DetailGeometry.Viewport.Id).IfNone(() => viewport.Id);
    }

    public RhinoView View { get; }

    public RhinoViewport Viewport { get; }

    public Guid Id { get; }

    public Option<DetailViewObject> Detail { get; }

    internal Option<DetailViewObject> Pending { get; }

    internal Option<ViewportIdentity> Identity => ViewportIdentity.Of(View, Id);

    public ViewportFocus Focus => ViewportFocus.Of(View, Detail.Map(static detail => detail.Id));

    public ViewportTarget Target => Focus.Target;

    internal bool ProjectionLocked => Viewport.LockedProjection || Detail.Exists(static detail => detail.DetailGeometry is { IsProjectionLocked: true });

    internal IO<Unit> Commit => Pending.Traverse(static detail => Calls.Accepted(detail.CommitViewportChanges)).As().Map(static _ => unit).OnMainThread;

    public void Dispose() => Viewport.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Viewports {

    // --- [SIGNALS]

    public static DocumentEvent<DrawEventArgs> ProjectionChanged { get; } =
        HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.ViewportProjectionChanged += h, static h => DisplayPipeline.ViewportProjectionChanged -= h, mainThread: true)
            .Choose(static args => Optional(args.Viewport).Map(viewport => (Args: args, Viewport: viewport.Id, Counter: viewport.ChangeCounter)))
            .Distinct(static row => (Document: Conversions.Serial(row.Args.RhinoDoc), row.Viewport), static row => row.Counter)
            .Choose(static row => Some(row.Args))
            .Documented(static args => Conversions.Serial(args.RhinoDoc));

    internal static DocumentEvent<PageViewSpaceChangeEventArgs> DetailChanged { get; } =
        HostEvent.Of<PageViewSpaceChangeEventArgs>(static h => RhinoPageView.PageViewSpaceChange += h, static h => RhinoPageView.PageViewSpaceChange -= h)
            .Documented(static args => Conversions.Serial(args.PageView?.Document));

    private static DocumentEvent<ViewEventArgs> Activated { get; } =
        HostEvent.Of<ViewEventArgs>(static h => RhinoView.SetActive += h, static h => RhinoView.SetActive -= h)
            .Documented(static args => Conversions.Serial(args.View.Document));

    internal static DocumentEvent<ViewEventArgs> Topology { get; } =
        (HostEvent.Of<ViewEventArgs>(static h => RhinoView.Create += h, static h => RhinoView.Create -= h)
            + HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
            + HostEvent.Of<ViewEventArgs>(static h => RhinoView.Rename += h, static h => RhinoView.Rename -= h))
            .Documented(static args => Conversions.Serial(args.View?.Document));

    internal static DocumentEvent<PageViewPropertiesChangeEventArgs> PageChanged { get; } =
        HostEvent.Of<PageViewPropertiesChangeEventArgs>(static h => RhinoPageView.PageViewPropertiesChange += h, static h => RhinoPageView.PageViewPropertiesChange -= h)
            .Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    private static DocumentEvent<ViewEventArgs> Modified { get; } =
        HostEvent.Of<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h)
            .Documented(static args => Conversions.Serial(args.View?.Document));

    public static HostEvent<Guid> Changed(RhinoDoc doc)
        => (Topology.In(doc) + Activated.In(doc)).Choose(static args => Optional(args.View).Map(static view => view.ActiveViewportID))
            + DetailChanged.In(doc).Choose(static args => Optional(args.PageView).Map(static page => page.ActiveViewportID))
            + Edited(doc);

    private static HostEvent<Guid> Edited(RhinoDoc doc)
        => Modified.In(doc).Choose(static args => Optional(args.View).Map(static view => view.ActiveViewportID))
            + ProjectionChanged.In(doc).Choose(static args => Optional(args.Viewport).Map(static viewport => viewport.Id))
            + DisplayModes.Switches.In(doc).Choose(static args => Optional(args.Viewport).Map(static viewport => viewport.Id))
            + PageChanged.In(doc).Choose(static args => Optional(args.PageView).Map(static page => page.MainViewport.Id));

    public static HostEvent<RhinoView> Framed(RhinoDoc doc)
        => Modified.In(doc).Choose(static args => Optional(args.View)).PerTurn().Choose(static views => views)
            .Distinct(static view => view.RuntimeSerialNumber, static view => view.ScreenRectangle);

    // --- [RESOLUTION]

    public static IO<ViewportRef> Resolve(RhinoDoc doc, ViewportTarget target)
        => Scopes.Acquired(IO.lift(() => Found(doc, target).ToFin(Fault.Of(RhinoReason.Missing, target))),
            static row => IO.lift(row.Dispose).OnMainThread).OnMainThread;

    public static IO<Seq<ViewportRef>> Resolve(RhinoDoc doc, ViewportSet set)
        => (set switch {
            ViewportSet.One { Target: var target } => Resolve(doc, target).Map(static row => Seq(row)),
            ViewportSet.Many { Targets: var targets } => targets.MapM(target => Resolve(doc, target))
                .Map(static rows => toSeq(rows.DistinctBy(static row => row.Id)).Strict()),
            ViewportSet.Every { Filter: var filter, Details: var details } => Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.Views.GetViewList(filter)))
                .Map(views => (views.Filter(static view => view is not RhinoPageView).Map(Main) + Members(Pages(views.OfType<RhinoPageView>()), details)).Strict()),
                ReleaseRows),
            ViewportSet.Group { Address: var address, Details: var details } =>
                PageViewGroups.Members(doc, address).Bind(pages => Scopes.Acquired(IO.lift(() => Members(Pages(pages), details)), ReleaseRows)),
        }).OnMainThread;

    private static IO<Unit> ReleaseRows(Seq<ViewportRef> rows) => IO.lift(() => rows.Iter(static row => row.Dispose())).OnMainThread;

    public static IO<T> With<T>(RhinoDoc doc, ViewportTarget target, Func<ViewportRef, IO<T>> body)
        => Resolve(doc, target).Bind(row => IO.lift(() => body(row)).Flatten().OnMainThread).Bracket();

    internal static Option<T> With<T>(Option<RhinoDoc> document, Guid id, Func<ViewportRef, Option<T>> read) {
        Option<RhinoDoc> Owner() {
            using RhinoViewport? viewport = RhinoViewport.FromId(id);
            return Optional(viewport?.ParentView?.Document);
        }

        return id == Guid.Empty ? None : (document || Owner()).Filter(static doc => !doc.IsClosing)
            .Bind(doc => ByViewport(doc, id)).Bind(row => {
                using (row)
                    return read(row);
            });
    }

    internal static Seq<RhinoPageView> Pages(IEnumerable<RhinoPageView> pages) => toSeq(pages.OrderBy(static page => page.PageNumber)).Strict();

    internal static Seq<RhinoView> Views(Seq<ViewportRef> rows) => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Strict();

    internal static Option<RhinoView> Served(RhinoDoc doc, uint serial)
        => Optional(RhinoView.FromRuntimeSerialNumber(serial)).Filter(view => Conversions.Serial(view.Document) == Some(doc.RuntimeSerialNumber));

    private static ViewportRef Main(RhinoView view) => new(view, view.MainViewport);

    internal static Seq<ViewportRef> Members(Seq<RhinoPageView> pages, bool details)
        => pages.Bind(page => Main(page).Cons(details ? Conversions.Rows(page.GetDetailViews()).Map(detail => Detailed(page, detail)) : [])).Strict();

    private static ViewportRef Detailed(RhinoPageView page, DetailViewObject detail)
        => detail.IsActive ? new(page, page.ActiveViewport, Some(detail)) : new(page, detail.Viewport, Some(detail), pending: true);

    private static Option<ViewportRef> Found(RhinoDoc doc, ViewportTarget target)
        => target switch {
            ViewportTarget.Active => Optional(doc.Views.ActiveView).Map(static view =>
                view is RhinoPageView { ActiveDetail: { } detail } page ? Detailed(page, detail) : Main(view)),
            ViewportTarget.Named { Name: var name } => Optional(doc.Views.Find(name, compareCase: false)).Map(Main),
            ViewportTarget.Id { ViewportId: var id } when id == Guid.Empty => None,
            ViewportTarget.Id { ViewportId: var id } => ByViewport(doc, id) || DetailByObject(doc, id, default),
            ViewportTarget.Detail { Object: var id, Layout: var layout } => DetailByObject(doc, id, layout),
            ViewportTarget.Serial { ViewSerial: var serial } => Served(doc, serial).Map(Main),
        };

    private static Option<ViewportRef> DetailByObject(RhinoDoc doc, Guid id, Option<Guid> layout)
        => from detail in Optional(doc.Objects.FindId(id) as DetailViewObject)
           from page in Optional(detail.ParentPageView).Filter(page => layout.ForAll(expected => page.MainViewport.Id == expected))
           select Detailed(page, detail);

    private static Option<ViewportRef> ByViewport(RhinoDoc doc, Guid id)
        => Optional(doc.Views.Find(id)).Map(Main)
            || Conversions.Rows(doc.Views.GetPageViews())
                .Choose(page => Conversions.Rows(page.GetDetailViews()).Find(detail => detail is { DetailGeometry.Viewport.Id: var port } && port == id)
                    .Map(detail => (Page: page, Detail: detail))).Head.Map(static row => Detailed(row.Page, row.Detail));

    // --- [FOCUS]

    public static Preference<ViewportFocus> Focus(RhinoDoc doc)
        => Preference.Shared(doc, typeof(ViewportFocus), Preference.Of(
            IO.lift(() => Conversions.Required(doc.Views.ActiveView, subject: doc.RuntimeSerialNumber)
                .Map(static view => ViewportFocus.Of(view, view is RhinoPageView page ? Conversions.Present(page.ActiveDetailId) : None))).OnMainThread,
            focus => Refocus(doc, focus).OnMainThread,
            Some(Activated.In(doc).Signal() + DetailChanged.In(doc).Signal())));

    internal static IO<Unit> Activate(RhinoPageView page, Option<Guid> detail)
        => detail.Match(Some: id => Calls.Accepted(() => page.ActiveDetailId == id || (page.SetActiveDetail(id) && page.ActiveDetailId == id)),
            None: () => IO.lift(page.SetPageAsActive) >> IO.lift(() => Fault.Unless(page.PageIsActive, RhinoReason.Declined, page.RuntimeSerialNumber))).OnMainThread;

    private static IO<Unit> Refocus(RhinoDoc doc, ViewportFocus focus)
        => With(doc, focus.Target, row => IO.lift(Fault.Unless(row.Focus == focus, RhinoReason.Mismatched, focus))
            >> (from prior in IO.lift(() => Optional(doc.Views.ActiveView))
                let page = Optional(row.View as RhinoPageView)
                let opening = page.Map(static layout => Conversions.Present(layout.ActiveDetailId)).Bind(identity)
                let restore = page.Traverse(layout => Activate(layout, opening)).As().Map(unit)
                    >> prior.Traverse(view => Shown(doc, view)).As().Map(unit)
                from shown in new DocumentHold(restore).OrRevert(Shown(doc, row.View)
                    >> page.Traverse(layout => Activate(layout, row.Detail.Map(static detail => detail.Id))).As().Map(unit))
                select shown));

    private static IO<Unit> Shown(RhinoDoc doc, RhinoView view)
        => IO.lift(() => doc.Views.ActiveView?.RuntimeSerialNumber == view.RuntimeSerialNumber)
            .Bind(current => unless(current, IO.lift(() => { doc.Views.ActiveView = view; })
                >> IO.lift(() => Fault.Unless(doc.Views.ActiveView?.RuntimeSerialNumber == view.RuntimeSerialNumber, RhinoReason.Declined, view.RuntimeSerialNumber))).As());

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet set, Func<RhinoViewport, IO<Unit>> edit, Redraw redraw)
        => EditResolved(doc, set, row => edit(row.Viewport), redraw);

    internal static IO<Seq<Guid>> EditResolved(RhinoDoc doc, ViewportSet set, Func<ViewportRef, IO<Unit>> edit, Redraw redraw)
        => Commits.Drawn(doc, redraw, Resolve(doc, set).Bind(rows => Edited(rows, edit)).Bracket()).OnMainThread;

    private static IO<Seq<Guid>> Edited(Seq<ViewportRef> rows, Func<ViewportRef, IO<Unit>> edit)
        => Calls.Each(rows.Map(row =>
            from before in IO.lift(() => Stamp(row.Viewport)).OnMainThread
            from edited in IO.lift(() => edit(row)).Flatten().OnMainThread
            from moved in IO.lift(() => Stamp(row.Viewport) != before).OnMainThread
            from committed in when(moved, row.Commit).As()
            select Conversions.Present(moved, row.Id))).Map(static moved => moved.Somes().Strict());

    private static (uint Camera, Option<Guid> Mode, string Name, bool Grid, bool Axes, bool Z, bool World,
        string Wallpaper, bool Gray, bool Hidden, bool Locked, ViewSectionBehavior Section) Stamp(RhinoViewport viewport) {
        using ViewInfo view = new(viewport);
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return (viewport.ChangeCounter, Optional(mode).Map(static held => held.Id), view.Name, view.ShowConstructionGrid, view.ShowConstructionAxes,
            view.ShowConstructionZAxis, view.ShowWorldAxes, view.WallpaperFilename, view.ShowWallpaperInGrayScale, view.WallpaperHidden, view.LockedProjection, view.SectionBehavior);
    }

    internal static IO<DocumentHold> Held<T>(
        RhinoDoc doc,
        ViewportSet set,
        Func<ViewportRef, IO<T>> read,
        Func<ViewportRef, T, IO<Unit>> write,
        Option<Func<ViewportRef, IO<Unit>>> apply)
        => from held in Scopes.Owned(
               from rows in Resolve(doc, set)
               from states in rows.MapM(row => read(row).OnMainThread.Map(state => (row.Target, State: state)))
               select (Rows: rows, States: states))
           let restore = held.Value.States.Map(item => With(doc, item.Target, row => write(row, item.State) >> row.Commit))
           let saved = new DocumentHold(Commits.Drawn(doc, new Redraw.AllViews(Deferred: true), Calls.Each(restore).Map(unit)), held.Release)
           from applied in apply.Traverse(edit => saved.OrRevert(Edited(held.Value.Rows, edit))).As()
           select saved;

    // --- [STORES]

    public static Preference<T> Member<T>(RhinoDoc doc, ViewportTarget target, Func<RhinoViewport, IO<T>> read, Func<RhinoViewport, T, IO<Unit>> write) where T : notnull {
        Atom<uint> writes = Atom(0u);
        Atom<Option<Guid>> observed = Atom(Option<Guid>.None);
        HostEvent<Unit> changed = Edited(doc).Choose(id => Conversions.Present(observed.Value.ForAll(held => held == id), unit))
            + Topology.In(doc).Signal() + Activated.In(doc).Signal() + DetailChanged.In(doc).Signal();
        return Preference.Of(
            With(doc, target, row => observed.SwapIO(_ => Some(row.Id)).Bind(_ => read(row.Viewport))),
            value => Commits.Drawn(doc, new Redraw.AllViews(Deferred: true), With(doc, target, row => write(row.Viewport, value) >> row.Commit))
                >> writes.SwapIO(static count => unchecked(count + 1)).Map(unit),
            Some(changed + HostEvent.Of(writes).Signal()));
    }

    public static Preference<Guid> DisplayMode(RhinoDoc doc, ViewportTarget target)
        => Member(doc, target, static viewport => use(Calls.Of(() => viewport.DisplayMode)).Map(static mode => mode.Id).Bracket(), DisplayModes.Select);

    // --- [SCREENS]

    public static IO<RectangleF> Frame(RhinoView view)
        => (from window in IO.lift(() => Conversions.Required(RhinoEtoApp.MainWindowForDocument(view.Document)))
            let frame = view.ScreenRectangle
            select new RectangleF(frame.X, frame.Y, frame.Width, frame.Height) / window.LogicalPixelSize).OnMainThread;

    public static Fin<Unit> Resize(RhinoView view, System.Drawing.Size port)
        => from current in Fin.Succ(view.MainViewport.Size)
           from measured in Fault.Unless(current is { Width: > 0, Height: > 0 } && port is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, (current, port))
           from framed in OperatingSystem.IsMacOS()
               ? Framed(view, current, port)
               : Try.lift(() => { view.Size += port - current; }).Run()
           from sized in Fault.Unless(view.MainViewport.Size == port, RhinoReason.Declined, (view.RuntimeSerialNumber, port))
           select sized;

    [SupportedOSPlatform("macos")]
    private static Fin<Unit> Framed(RhinoView view, System.Drawing.Size current, System.Drawing.Size port)
        => from shown in Content(view).Bind(Viewed).Filter(_ => view.Floating).ToFin(Fault.Of(RhinoReason.Unsupported, view.RuntimeSerialNumber))
           from window in Optional(shown.Window).ToFin(Fault.Of(RhinoReason.Unsupported, view.RuntimeSerialNumber))
           let scale = shown.Bounds.Width / current.Width
           let grown = new CGSize((port.Width - current.Width) * scale, (port.Height - current.Height) * scale)
           let frame = window.Frame
           let target = new CGRect(frame.X, frame.Y - grown.Height, frame.Width + grown.Width, frame.Height + grown.Height)
           from framed in Try.lift(() => window.SetFrame(target, display: true)).Run()
           select framed;

    internal static unsafe Option<nint> Content(RhinoView view) => Native.Value<nint>(view, content => HostNative.rhino_view_content_read(view.RuntimeSerialNumber, (void**)content)).ToOption();

    [SupportedOSPlatform("macos")]
    internal static Option<NSView> Viewed(nint content) => Optional(Runtime.GetNSObject<NSView>(content, owns: false));

    internal static bool ContainsPixels(System.Drawing.Rectangle area)
        => area is { Width: > 0, Height: > 0 } && (long)area.X + area.Width <= int.MaxValue && (long)area.Y + area.Height <= int.MaxValue;

    public static unsafe IO<uint> FrameRate(RhinoDoc doc, ViewportTarget target)
        => With(doc, target, row => IO.lift(() => Native.Value<uint>(target, rate => HostNative.rhino_viewport_frame_rate_read(doc.RuntimeSerialNumber, row.Id, rate))));

    // --- [VISIBILITY]

    public static IO<Seq<RhinoObject>> InFrustum(RhinoDoc doc, ViewportTarget target, ObjectType types = ObjectType.AnyObject)
        => With(doc, target, row => IO.lift(() => {
            RhinoViewport viewport = row.Viewport;
            ObjectEnumeratorSettings settings = new() {
                SpaceFilter = SpaceIn(Some(viewport)) == Space.Page ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace,
                ViewportFilter = viewport, LockedObjects = true, ReferenceObjects = true, ObjectTypeFilter = types,
            };
            return Conversions.Rows(doc.Objects.GetObjectList(settings))
                .Filter(found => found.Geometry.GetBoundingBox(accurate: false) is { IsValid: true } box && viewport.IsVisible(box)).Strict();
        }).OnMainThread);

    public static unsafe IO<Seq<Guid>> Visible(RhinoView view, Option<System.Drawing.Rectangle> region = default)
        => IO.lift(() => Native.Rows<Guid, Guid>(view.RuntimeSerialNumber, static id => id, ids =>
            Native.Sent(region, area => HostNative.rhino_visible_objects_read(view.RuntimeSerialNumber, area, *ids)))).OnMainThread;

    public static unsafe IO<Seq<Option<(Guid Object, Option<ComponentIndex> Component)>>> Under(RhinoView view, Seq<System.Drawing.Point> points)
        => IO.lift(() => new rhino_object_component[points.Count])
            .Bind(hits => IO.lift(() => Native.Value<Unit>(view.RuntimeSerialNumber, _ => {
                fixed (System.Drawing.Point* at = points.AsSpan())
                fixed (rhino_object_component* output = hits)
                    return HostNative.rhino_screen_hits_read(view.RuntimeSerialNumber, at, output, (nuint)hits.Length);
            }))
                .Map(_ => toSeq(hits).Map(static hit => Conversions.Present(hit.@object.id).Map(id => (Object: id, Component: Conversions.Present(hit.component)))).Strict()))
            .OnMainThread;

    // --- [PROJECTION]

    internal static Option<Transform> ScreenTransform(RhinoViewport viewport)
        => viewport.IsValidCamera && viewport.IsValidFrustum
            && viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Screen) is { IsValid: true, IsIdentity: false } screen ? Some(screen) : None;

    internal static Option<ViewportScreen> Screen(RhinoViewport viewport)
        => from matrix in ScreenTransform(viewport)
           let port = viewport.Bounds
           where port is { Width: > 0, Height: > 0 }
           select new ViewportScreen(matrix, port);

    public static Point2d ToLocal(System.Drawing.Rectangle port, Point2d parent) => new(parent.X - port.X, parent.Y - port.Y);

    public static Point2d ToParent(System.Drawing.Rectangle port, Point2d local) => new(local.X + port.X, local.Y + port.Y);

    public static Option<Point2d> ProjectLocal(RhinoViewport viewport, Point3d point) => Screen(viewport).Bind(screen => screen.Project(point));

    private static Point4d Homogeneous(Transform screen, Point3d point) {
        Point4d projected = new(point);
        projected.Transform(screen);
        return projected;
    }

    internal static Option<Point2d> ClientPoint(Transform screen, Point3d point)
        => point.IsValid && screen.IsValid && Homogeneous(screen, point) is { W: > 0d and < double.PositiveInfinity } projected
            ? Conversions.Present(new Point3d(projected)).Map(static at => new Point2d(at)) : None;

    internal static Option<Line> Sight(RhinoViewport viewport, Point2d client)
        => client.IsValid && viewport.GetFrustumLine(client.X, client.Y, out Line line) ? Sight(line, viewport.CameraZ) : None;

    internal static Option<Line> Sight(Line line, Vector3d cameraZ)
        => Conversions.Present(line).Map(ray => ray.Direction * cameraZ > 0d ? new Line(ray.To, ray.From) : ray);

    public static Option<(Point2d Client, double PixelsPerUnit)> Project(RhinoViewport viewport, Point3d point)
        => from screen in ScreenTransform(viewport)
           from client in ClientPoint(screen, point)
           from scale in viewport.GetWorldToScreenScale(point, out double pixels) && pixels is > 0d and < double.PositiveInfinity ? Some(pixels) : None
           select (client, scale);

    // --- [SPACES]

    public static Space SpaceIn(Option<RhinoViewport> viewport)
        => viewport.Exists(static found => found.ViewportType is ViewportType.PageViewMainViewport) ? Space.Page : Space.Model;

    public static LengthUnit Units(RhinoDoc doc, Option<RhinoViewport> viewport)
        => SpaceIn(viewport) == Space.Page ? doc.PageUnits : doc.ModelUnits;
}
