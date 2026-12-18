using System.Collections.Generic;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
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

// --- [MODELS] --------------------------------------------------------------------------

public closed record ViewportTarget {
    public sealed record Active : ViewportTarget;

    public sealed record Named(string Name) : ViewportTarget;

    public sealed record Id(Guid ViewportId) : ViewportTarget;

    public sealed record Serial(uint ViewSerial) : ViewportTarget;

    public static ViewportTarget Of(Option<Guid> viewport) => viewport.Map<ViewportTarget>(static id => new Id(id)).IfNone(static () => new Active());
}

public closed record ViewportSet {
    public sealed record One(ViewportTarget Target) : ViewportSet;

    public sealed record Every(ViewTypeFilter Filter, bool Details) : ViewportSet;

    public sealed record Group(ComponentRef<PageViewGroup> Address, bool Details) : ViewportSet;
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
            from applied in when(flags is not rhino_viewport_flags.none, Applied(row.Viewport.Id, pinned, flags).Map(unit)).As()
            from value in body
            select value);

    private unsafe IO<rhino_handle> Applied(Guid viewport, Seq<rhino_object> objects, rhino_viewport_flags flags)
        => Native.Acquire(viewport, (session, handle) => {
            fixed (rhino_object* pinned = objects.AsSpan()) {
                rhino_viewport_settings settings = new() {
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

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class ViewportRef : IDisposable {
    internal ViewportRef(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> pending) => (View, Viewport, Pending) = (view, viewport, pending);

    public RhinoView View { get; }

    public RhinoViewport Viewport { get; }

    internal Option<DetailViewObject> Pending { get; }

    internal bool ProjectionLocked => Pending.Match(
        Some: static detail => detail.DetailGeometry?.IsProjectionLocked == true,
        None: () => Viewport.LockedProjection
            || (View is RhinoPageView page && Viewport.ViewportType is ViewportType.DetailViewport
                && page.Document.Objects.FindId(page.ActiveDetailId) is DetailViewObject { DetailGeometry.IsProjectionLocked: true }));

    internal IO<Unit> Commit => Pending.Traverse(static detail => Calls.Accepted(detail.CommitViewportChanges)).As().Map(static _ => unit);

    public void Dispose() => Viewport.Dispose();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Viewports {

    // --- [SIGNALS]

    public static DocumentEvent<DrawEventArgs> ProjectionChanged { get; } =
        HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.ViewportProjectionChanged += h, static h => DisplayPipeline.ViewportProjectionChanged -= h)
            .Distinct(static args => (Document: Conversions.Serial(args.RhinoDoc), Viewport: args.Viewport.Id), static args => args.Viewport.ChangeCounter)
            .Documented(static args => Conversions.Serial(args.RhinoDoc));

    internal static DocumentEvent<PageViewSpaceChangeEventArgs> DetailChanged { get; } =
        HostEvent.Of<PageViewSpaceChangeEventArgs>(static h => RhinoPageView.PageViewSpaceChange += h, static h => RhinoPageView.PageViewSpaceChange -= h)
            .Documented(static args => Conversions.Serial(args.PageView?.Document));

    public static HostEvent<Guid> Changed(RhinoDoc doc)
        => (HostEvent.Of<ViewEventArgs>(static h => RhinoView.Rename += h, static h => RhinoView.Rename -= h)
                + HostEvent.Of<ViewEventArgs>(static h => RhinoView.SetActive += h, static h => RhinoView.SetActive -= h)
                + HostEvent.Of<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h))
            .Documented(static args => Conversions.Serial(args.View.Document)).In(doc).Choose(static args => Some(args.View.ActiveViewportID))
            + ProjectionChanged.In(doc).Choose(static args => Some(args.Viewport.Id))
            + DisplayModes.Switches.In(doc).Choose(static args => Optional(args.Viewport).Map(static viewport => viewport.Id))
            + DetailChanged.In(doc).Choose(static args => Optional(args.PageView).Map(static page => page.ActiveViewportID))
            + HostEvent.Of<PageViewPropertiesChangeEventArgs>(static h => RhinoPageView.PageViewPropertiesChange += h, static h => RhinoPageView.PageViewPropertiesChange -= h)
                .Documented(static args => Conversions.Present(args.DocumentSerialNumber)).In(doc)
                    .Choose(static args => Optional(args.PageView).Map(static page => page.MainViewport.Id));

    public static HostEvent<RhinoView> Framed(RhinoDoc doc)
        => HostEvent.Of<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h)
            .Documented(static args => Conversions.Serial(args.View.Document)).In(doc)
            .Choose(static args => Some(args.View))
            .Distinct(static view => view.RuntimeSerialNumber, static view => view.ScreenRectangle);

    // --- [RESOLUTION]

    public static IO<ViewportRef> Resolve(RhinoDoc doc, ViewportTarget target)
        => Scopes.Acquired(IO.lift(() => Found(doc, target).ToFin(Fault.Of(RhinoReason.Missing, target))).OnMainThread);

    public static IO<Seq<ViewportRef>> Resolve(RhinoDoc doc, ViewportSet set)
        => (set switch {
            ViewportSet.One { Target: var target } => Resolve(doc, target).Map(static row => Seq(row)),
            ViewportSet.Every { Filter: var filter, Details: var details } => Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.Views.GetViewList(filter)))
                .Map(views => (views.Filter(static view => view is not RhinoPageView).Map(Main) + Members(Pages(views.OfType<RhinoPageView>()), details)).Strict())),
            ViewportSet.Group { Address: var address, Details: var details } =>
                PageViewGroups.Members(doc, address).Bind(pages => Scopes.Acquired(IO.lift(() => Members(pages, details)))),
        }).OnMainThread;

    public static IO<T> With<T>(RhinoDoc doc, ViewportTarget target, Func<ViewportRef, IO<T>> body) => Resolve(doc, target).Bind(body).Bracket();

    internal static Seq<RhinoPageView> Pages(IEnumerable<RhinoPageView> pages) => toSeq(pages.OrderBy(static page => page.PageNumber)).Strict();

    internal static IO<Unit> Activate(RhinoPageView page, Option<Guid> detail)
        => IO.lift(() => Conversions.Present(page.ActiveDetailId)).Bind(current => current == detail
            ? unitIO
            : detail.Match(Some: id => Calls.Accepted(() => page.SetActiveDetail(id)), None: () => IO.lift(page.SetPageAsActive)));

    internal static Seq<RhinoView> Views(Seq<ViewportRef> rows) => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Strict();

    private static ViewportRef Main(RhinoView view) => new(view, view.MainViewport, None);

    private static Seq<ViewportRef> Members(Seq<RhinoPageView> pages, bool details)
        => pages.Bind(page => Main(page).Cons(details ? Conversions.Rows(page.GetDetailViews()).Map(detail => Detailed(page, detail)) : [])).Strict();

    private static ViewportRef Detailed(RhinoPageView page, DetailViewObject detail)
        => detail.IsActive ? new ViewportRef(page, page.ActiveViewport, None) : new ViewportRef(page, detail.Viewport, Some(detail));

    private static Option<ViewportRef> Found(RhinoDoc doc, ViewportTarget target)
        => target switch {
            ViewportTarget.Active => Optional(doc.Views.ActiveView).Map(static view => new ViewportRef(view, view.ActiveViewport, None)),
            ViewportTarget.Named { Name: var name } => Optional(doc.Views.Find(name, compareCase: false)).Map(Main),
            ViewportTarget.Id { ViewportId: var id } => Found(doc, id),
            ViewportTarget.Serial { ViewSerial: var serial } => Optional(RhinoView.FromRuntimeSerialNumber(serial))
                .Filter(view => Conversions.Serial(view.Document) == Some(doc.RuntimeSerialNumber))
                .Map(Main),
        };

    private static Option<ViewportRef> Found(RhinoDoc doc, Guid id) {
        return id == Guid.Empty ? None : Optional(doc.Views.Find(id)).Map(Main)
            || (doc.Objects.FindId(id) is DetailViewObject detail ? Optional(detail.ParentPageView).Map(page => Detailed(page, detail)) : None)
            || (doc.Views.GetPageViews().Select(page => (Page: page, Detail: page.GetDetailViews()?.FirstOrDefault(candidate => candidate.DetailGeometry?.Viewport.Id == id)))
                .FirstOrDefault(static row => row.Detail is not null) switch {
                { Detail: { } candidate, Page: { } page } => Some(Detailed(page, candidate)),
                    _ => Option<ViewportRef>.None,
                });
    }

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet set, Func<RhinoViewport, IO<Unit>> edit, Redraw redraw)
        => EditResolved(doc, set, row => edit(row.Viewport), redraw);

    internal static IO<Seq<Guid>> EditResolved(RhinoDoc doc, ViewportSet set, Func<ViewportRef, IO<Unit>> edit, Redraw redraw)
        => Commits.Drawn(doc, redraw, Resolve(doc, set).Bind(rows => Edited(rows, edit)).Bracket()).OnMainThread;

    private static IO<Seq<Guid>> Edited(Seq<ViewportRef> rows, Func<ViewportRef, IO<Unit>> edit)
        => Calls.Each(rows.Map(row =>
            from before in IO.lift(() => (row.Viewport.Id, row.Viewport.ChangeCounter))
            from edited in edit(row)
            let moved = row.Viewport.ChangeCounter != before.ChangeCounter
            from committed in when(moved, row.Commit).As()
            select Conversions.Present(moved, before.Id))).Map(static moved => moved.Somes().Strict());

    // --- [HOLDS]

    internal static IO<NamedWrite> Held<T>(
        RhinoDoc doc,
        ViewportSet set,
        Func<RhinoViewport, IO<T>> read,
        Func<RhinoViewport, T, IO<Unit>> write,
        Option<Func<RhinoViewport, IO<Unit>>> apply)
        => from held in Scopes.Owned(
               from rows in Resolve(doc, set)
               from states in rows.MapM(row => read(row.Viewport).Map(state => (row.Viewport.Id, State: state)))
               select (Rows: rows, States: states))
           let restore = held.Value.States.Map(item => With(doc, new ViewportTarget.Id(item.Id), row => write(row.Viewport, item.State) >> row.Commit))
           let saved = new NamedWrite(Commits.Drawn(doc, new Redraw.AllViews(Deferred: true), Calls.Each(restore).Map(unit)), held.Release)
           from applied in apply.Traverse(edit => saved.OrUndo(Edited(held.Value.Rows, row => edit(row.Viewport)))).As()
           select saved;

    // --- [STORES]

    public static Preference<T> Member<T>(RhinoDoc doc, ViewportTarget target, Func<RhinoViewport, IO<T>> read, Func<RhinoViewport, T, IO<Unit>> write) where T : notnull
        => Preference.Of(
            With(doc, target, row => read(row.Viewport)),
            value => Commits.Drawn(doc, new Redraw.AllViews(Deferred: true), With(doc, target, row => write(row.Viewport, value) >> row.Commit)),
            Some(Changed(doc).Choose(id => target switch {
                ViewportTarget.Id { ViewportId: var wanted } => Conversions.Present(wanted == id
                    || doc.Objects.FindId(wanted) is DetailViewObject { DetailGeometry.Viewport.Id: var detail } && detail == id, unit),
                ViewportTarget.Active or ViewportTarget.Named or ViewportTarget.Serial => Found(doc, target).Bind(row => {
                    using (row)
                        return Conversions.Present(row.Viewport.Id == id, unit);
                }),
            })));

    // --- [SCREENS]

    public static IO<Eto.Drawing.RectangleF> Frame(RhinoView view)
        => from window in IO.lift(() => Conversions.Required(RhinoEtoApp.MainWindowForDocument(view.Document)))
           let frame = view.ScreenRectangle
           select new Eto.Drawing.RectangleF(frame.X, frame.Y, frame.Width, frame.Height) / window.LogicalPixelSize;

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

    public static unsafe IO<uint> FrameRate(RhinoDoc doc, ViewportTarget target)
        => With(doc, target, row => IO.lift(() => Native.Value<uint>(target, rate => HostNative.rhino_viewport_frame_rate_read(row.Viewport.Id, rate)))).OnMainThread;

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

    internal static bool ContainsPixels(System.Drawing.Rectangle area)
        => area is { Width: > 0, Height: > 0 } && (long)area.X + area.Width <= int.MaxValue && (long)area.Y + area.Height <= int.MaxValue;

    public static unsafe IO<Seq<Option<(Guid Object, Option<ComponentIndex> Component)>>> Under(RhinoView view, Seq<System.Drawing.Point> points)
        => IO.lift(() => new rhino_object_component[points.Count])
            .Bind(hits => IO.lift(() => Native.Value<Unit>(view.RuntimeSerialNumber, _ => {
                fixed (System.Drawing.Point* at = points.AsSpan())
                fixed (rhino_object_component* output = hits)
                    return HostNative.rhino_screen_hits_read(view.RuntimeSerialNumber, at, output, (nuint)hits.Length);
            }))
                .Map(_ => toSeq(hits).Map(static hit => Conversions.Present(hit.@object.id).Map(id => (Object: id, Component: Conversions.Present(hit.component)))).Strict()))
            .OnMainThread;

    // --- [SPACES]

    public static Space SpaceIn(Option<RhinoViewport> viewport)
        => viewport.Exists(static found => found.ViewportType is ViewportType.PageViewMainViewport) ? Space.Page : Space.Model;

    public static LengthUnit Units(RhinoDoc doc, Option<RhinoViewport> viewport)
        => SpaceIn(viewport) == Space.Page ? doc.PageUnits : doc.ModelUnits;
}
