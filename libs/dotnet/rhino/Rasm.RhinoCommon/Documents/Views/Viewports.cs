using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Eto.Drawing;
using ObjCRuntime;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct ViewportScreen(Transform Matrix, System.Drawing.Rectangle Port) {
    public Option<Point2d> Project(Point3d point) {
        System.Drawing.Rectangle port = Port;
        return Viewports.ClientPoint(Matrix, point).Map(at => Viewports.ToLocal(port, at));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Viewports {
    private static HostEvent<Guid> Edited(RhinoDoc doc)
        => Modified.In(doc).Choose(static args => Optional(args.View).Map(static view => view.ActiveViewportID))
            + ProjectionChanged.In(doc).Choose(static args => Optional(args.Viewport).Map(static viewport => viewport.Id))
            + ModeSwitched.In(doc).Choose(static args => Optional(args.Viewport).Map(static viewport => viewport.Id))
            + PageChanged.In(doc).Choose(static args => Optional(args.PageView).Map(static page => page.MainViewport.Id));

    // --- [SIGNALS]

    public static DocumentEvent<DrawEventArgs> ProjectionChanged { get; } =
        HostEvent.Of<DrawEventArgs>(static h => DisplayPipeline.ViewportProjectionChanged += h, static h => DisplayPipeline.ViewportProjectionChanged -= h)
            .Choose(static args => Optional(args.Viewport).Map(viewport => (Args: args, Viewport: viewport.Id, Counter: viewport.ChangeCounter)))
            .Distinct(static row => (Document: Conversions.Serial(row.Args.RhinoDoc), row.Viewport), static row => row.Counter)
            .Choose(static row => Some(row.Args))
            .Documented(static args => Conversions.Serial(args.RhinoDoc));

    public static DocumentEvent<PageViewSpaceChangeEventArgs> DetailChanged { get; } =
        HostEvent.Of<PageViewSpaceChangeEventArgs>(static h => RhinoPageView.PageViewSpaceChange += h, static h => RhinoPageView.PageViewSpaceChange -= h)
            .Documented(static args => Conversions.Serial(args.PageView?.Document));

    public static DocumentEvent<ViewEventArgs> Activated { get; } =
        HostEvent.Of<ViewEventArgs>(static h => RhinoView.SetActive += h, static h => RhinoView.SetActive -= h)
            .Documented(static args => Conversions.Serial(args.View.Document));

    public static DocumentEvent<ViewEventArgs> Topology { get; } =
        (HostEvent.Of<ViewEventArgs>(static h => RhinoView.Create += h, static h => RhinoView.Create -= h)
            + HostEvent.Of<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h)
            + HostEvent.Of<ViewEventArgs>(static h => RhinoView.Rename += h, static h => RhinoView.Rename -= h))
            .Documented(static args => Conversions.Serial(args.View?.Document));

    public static DocumentEvent<PageViewPropertiesChangeEventArgs> PageChanged { get; } =
        HostEvent.Of<PageViewPropertiesChangeEventArgs>(static h => RhinoPageView.PageViewPropertiesChange += h, static h => RhinoPageView.PageViewPropertiesChange -= h)
            .Documented(static args => Conversions.Present(args.DocumentSerialNumber));

    internal static DocumentEvent<ViewEventArgs> Modified { get; } =
        HostEvent.Of<ViewEventArgs>(static h => RhinoView.Modified += h, static h => RhinoView.Modified -= h)
            .Documented(static args => Conversions.Serial(args.View?.Document));

    public static DocumentEvent<DisplayModeChangedEventArgs> ModeSwitched { get; } =
        HostEvent.Of<DisplayModeChangedEventArgs>(static h => DisplayPipeline.DisplayModeChanged += h, static h => DisplayPipeline.DisplayModeChanged -= h)
            .Choose(static args => Conversions.Present(Switched(args), args)).Documented(static args => Conversions.Serial(args.RhinoDoc));

    public static bool Switched(DisplayModeChangedEventArgs args)
        => Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Mode(viewport) == Some(args.ChangedDisplayModeId));

    public static HostEvent<Guid> Changed(RhinoDoc doc)
        => (Topology.In(doc) + Activated.In(doc)).Choose(static args => Optional(args.View).Map(static view => view.ActiveViewportID))
            + DetailChanged.In(doc).Choose(static args => Optional(args.PageView).Map(static page => page.ActiveViewportID))
            + Edited(doc);

    public static HostEvent<RhinoView> Framed(RhinoDoc doc)
        => Modified.In(doc).Choose(static args => Optional(args.View)).PerTurn().Choose(static views => views)
            .Distinct(static view => view.RuntimeSerialNumber, static view => view.ScreenRectangle);

    // --- [RESOLUTION]

    public static IO<ViewportRef> Resolve(RhinoDoc doc, ViewportTarget target)
        => Scopes.Acquired(IO.lift(() => Found(doc, target).ToFin(Fault.Of(RhinoReason.Missing, target))),
            static row => IO.lift(row.Dispose).OnMainThread).OnMainThread;

    public static IO<Seq<ViewportRef>> Resolve(RhinoDoc doc, ViewportSet set)
        => (set switch {
            ViewportTarget target => Resolve(doc, target).Map(static row => Seq(row)),
            Seq<ViewportTarget> targets => targets.MapM(target => Resolve(doc, target))
                .Map(static rows => toSeq(rows.DistinctBy(static row => row.Id)).Strict()),
            ViewportSet.Every { Filter: var filter, Details: var details, Group: var group } => Scopes.Acquired(group.Match(
                    Some: address => PageViewGroups.Members(doc, address).Map(static pages => pages.Map<RhinoView>(static page => page)),
                    None: () => IO.lift(() => Conversions.Rows(doc.Views.GetViewList(filter))))
                .Map(views => (views.Filter(static view => view is not RhinoPageView).Map(Main) + Members(Pages(views.OfType<RhinoPageView>()), details)).Strict()),
                static rows => IO.lift(() => rows.Iter(static row => row.Dispose())).OnMainThread),
            null => Resolve(doc, ViewportTarget.Active).Map(static row => Seq(row)),
        }).OnMainThread;

    public static IO<T> With<T>(RhinoDoc doc, ViewportTarget target, Func<ViewportRef, IO<T>> body)
        => Resolve(doc, target).Bind(row => IO.lift(() => body(row)).Flatten().OnMainThread).Bracket();

    public static Option<T> Read<T>(Option<RhinoDoc> document, Guid id, Func<ViewportRef, Option<T>> read) {
        Option<RhinoDoc> Owner() {
            using RhinoViewport? viewport = RhinoViewport.FromId(id);
            return Optional(viewport?.ParentView?.Document);
        }

        return id == Guid.Empty ? None : (document || Owner()).Filter(static doc => !doc.IsClosing)
            .Bind(doc => Found(doc, id)).Bind(row => {
                using (row)
                    return read(row);
            });
    }

    public static Seq<RhinoPageView> Pages(System.Collections.Generic.IEnumerable<RhinoPageView> pages) => toSeq(pages.OrderBy(static page => page.PageNumber)).Strict();
    public static Seq<RhinoView> Views(Seq<ViewportRef> rows) => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Strict();

    public static Option<RhinoView> Served(RhinoDoc doc, uint serial)
        => Optional(RhinoView.FromRuntimeSerialNumber(serial)).Filter(view => Conversions.Serial(view.Document) == Some(doc.RuntimeSerialNumber));

    private static ViewportRef Main(RhinoView view) => new(view, view.MainViewport);

    public static Seq<ViewportRef> Members(Seq<RhinoPageView> pages, bool details)
        => pages.Bind(page => Main(page).Cons(details ? Conversions.Rows(page.GetDetailViews()).Map(detail => Detailed(page, detail)) : [])).Strict();

    private static ViewportRef Detailed(RhinoPageView page, DetailViewObject detail)
        => detail.IsActive ? new(page, page.ActiveViewport, Some(detail)) : new(page, detail.Viewport, Some(detail), pending: true);

    internal static Guid Id(DetailViewObject detail) {
        using ViewportInfo view = new(detail.Viewport);
        return view.Id;
    }

    internal static Option<DetailViewObject> Detail(RhinoPageView page, Guid id)
        => Conversions.Rows(page.GetDetailViews()).Find(detail => Id(detail) == id);

    private static Option<ViewportRef> Found(RhinoDoc doc, ViewportTarget target)
        => target switch {
            Guid id => Conversions.Present(id).Bind(held => Found(doc, held)),
            string title => Optional(doc.Views.Find(title, compareCase: false)).Map(Main),
            null => Optional(doc.Views.ActiveView).Map(static view => view is RhinoPageView { ActiveDetail: { } detail } page ? Detailed(page, detail) : Main(view)),
        };

    private static Option<ViewportRef> Found(RhinoDoc doc, Guid id)
        => Optional(doc.Views.Find(id)).Map(Main)
            || (from detail in Optional(doc.Objects.FindId(id) as DetailViewObject) || Conversions.Rows(doc.Views.GetPageViews()).Choose(layout => Detail(layout, id)).Head
                from page in Optional(detail.ParentPageView)
                select Detailed(page, detail));

    // --- [FOCUS]

    public static Preference<ViewportTarget> Focus(RhinoDoc doc)
        => Preference.Shared(doc, nameof(Focus), Preference.Of(
            With(doc, ViewportTarget.Active, static row => IO.pure(row.Target)),
            target => Refocus(doc, target).OnMainThread,
            Some(Activated.In(doc).Signal() + DetailChanged.In(doc).Signal())));

    public static IO<Unit> Activate(RhinoPageView page, Option<Guid> detail)
        => detail.Match(Some: id => Calls.Accepted(() => page.ActiveDetailId == id || (page.SetActiveDetail(id) && page.ActiveDetailId == id)),
            None: () => IO.lift(page.SetPageAsActive) >> IO.lift(() => Fault.Unless(page.PageIsActive, RhinoReason.Declined, page.RuntimeSerialNumber))).OnMainThread;

    internal static IO<T> InViewport<T>(RhinoView view, RhinoViewport viewport, Option<DetailViewObject> detail, IO<T> body)
        => view switch {
            RhinoPageView page when page.ActiveViewportID != viewport.Id
                => IO.lift(() => Conversions.Present(page.ActiveDetailId))
                    .Using(_ => Activate(page, detail.Map(static held => held.Id)) >> body, prior => Activate(page, prior)),
            _ => body,
        };

    private static IO<Unit> Refocus(RhinoDoc doc, ViewportTarget target)
        => With(doc, target, row =>
            from prior in IO.lift(() => Optional(doc.Views.ActiveView))
            let page = Optional(row.View as RhinoPageView)
            let opening = page.Bind(static layout => Conversions.Present(layout.ActiveDetailId))
            let restore = page.Traverse(layout => Activate(layout, opening)).As().Map(unit)
                >> prior.Traverse(view => Shown(doc, view)).As().Map(unit)
            from shown in new DocumentHold(restore).OrRevert(Shown(doc, row.View)
                >> page.Traverse(layout => Activate(layout, row.Detail.Map(static detail => detail.Id))).As().Map(unit))
            select shown);

    private static IO<Unit> Shown(RhinoDoc doc, RhinoView view)
        => IO.lift(() => doc.Views.ActiveView?.RuntimeSerialNumber == view.RuntimeSerialNumber)
            .Bind(current => unless(current, IO.lift(() => { doc.Views.ActiveView = view; })
                >> IO.lift(() => Fault.Unless(doc.Views.ActiveView?.RuntimeSerialNumber == view.RuntimeSerialNumber, RhinoReason.Declined, view.RuntimeSerialNumber))).As());

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit(RhinoDoc doc, ViewportSet set, Func<ViewportRef, IO<Unit>> edit, Redraw redraw)
        => Commits.Drawn(doc, redraw, Resolve(doc, set).Bind(rows => Edited(rows, edit)).Bracket()).OnMainThread;

    private static IO<Seq<Guid>> Edited(Seq<ViewportRef> rows, Func<ViewportRef, IO<Unit>> edit)
        => Calls.Each(rows.Map(row =>
            from before in IO.lift(() => Stamp(row.Viewport)).OnMainThread
            from edited in IO.lift(() => edit(row)).Flatten().OnMainThread
            from moved in IO.lift(() => Stamp(row.Viewport) != before).OnMainThread
            from committed in when(moved, row.Commit).As()
            select Conversions.Present(moved, row.Id))).Map(static moved => moved.Somes().Strict());

    private static (uint Camera, Option<Guid> Mode, string Name, bool Grid, bool Axes, bool Z, bool World,
        string Wallpaper, bool Gray, bool Hidden, bool Locked, ViewSectionBehavior Section, FocalBlur Blur, System.Drawing.Size Rendering,
        HashSet<Guid> Clips, Guid NamedView, Guid DisplayMode, ViewType Type, bool Maximized, double Left, double Right, double Top, double Bottom) Stamp(RhinoViewport viewport) {
        using ViewInfo view = new(viewport);
        using DisplayModeDescription? mode = viewport.DisplayMode;
        view.GetWindowPosition(out double left, out double right, out double top, out double bottom);
        return (viewport.ChangeCounter, Optional(mode).Map(static held => held.Id), view.Name, view.ShowConstructionGrid, view.ShowConstructionAxes,
            view.ShowConstructionZAxis, view.ShowWorldAxes, view.WallpaperFilename, view.ShowWallpaperInGrayScale, view.WallpaperHidden, view.LockedProjection, view.SectionBehavior,
            FocalBlur.Of(view), view.RenderingSize, toHashSet(view.ClippingPlanesIds), view.NamedViewId, view.DisplayModeId, view.ViewType, view.Maximized, left, right, top, bottom);
    }

    public static IO<DocumentHold> Held<T>(
        RhinoDoc doc,
        ViewportSet set,
        Func<ViewportRef, IO<T>> read,
        Func<ViewportRef, T, IO<Unit>> write)
        => Scopes.Owned(Resolve(doc, set).Bind(rows => rows.MapM(row => read(row).OnMainThread.Map(state => (row.Target, State: state)))))
            .Map(held => new DocumentHold(
                Commits.Drawn(doc, new Redraw.AllViews(Deferred: true),
                    held.Value.Map(item => With(doc, item.Target, row => write(row, item.State) >> row.Commit)).RunEvery()),
                held.Release));

    // --- [VIEW_INFO]

    public static Option<Guid> Mode(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return mode is not null ? Some(mode.Id) : ReadInfo(viewport, static view => Conversions.Present(view.DisplayModeId));
    }

    public static Preference<ViewSectionBehavior> SectionBehavior(RhinoDoc doc, ViewportTarget target)
        => Member(doc, target, static viewport => IO.lift(() => ReadInfo(viewport, static view => view.SectionBehavior)), SetSectionBehavior);

    public static IO<Unit> SetSectionBehavior(RhinoViewport viewport, ViewSectionBehavior behavior)
        => IO.lift(() => Conversions.Known(behavior).Map(known => WriteInfo(viewport, view => view.SectionBehavior = known)));

    public static T ReadInfo<T>(RhinoViewport viewport, Func<ViewInfo, T> read) {
        using ViewInfo view = new(viewport);
        return read(view);
    }

    public static Unit WriteInfo(RhinoViewport viewport, Action<ViewInfo> write) {
        _ = Interop.NativeNonConstPointer(viewport);
        using ViewInfo view = new(viewport);
        write(view);
        return unit;
    }

    // --- [CLIPPING]

    public static IO<Seq<(ViewportTarget Target, HashSet<Guid> Planes)>> Clipping(RhinoDoc doc, ViewportSet set)
        => Resolve(doc, set).Map(rows => rows.Map(row => (row.Target, Clipping(doc, row))).Strict()).Bracket().OnMainThread;

    public static HashSet<Guid> Clipping(RhinoDoc doc, ViewportRef row)
        => toHashSet(Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(row.Viewport, includeHidden: true)).Map(static clip => clip.Id));

    public static IO<Seq<Guid>> Clip(RhinoDoc doc, ViewportSet set, Func<ViewportTarget, HashSet<Guid>, HashSet<Guid>> change, Redraw redraw)
        => Commits.Drawn(doc, redraw, Resolve(doc, set).Bind(rows => Clip(doc, rows, change)).Bracket()).OnMainThread;

    public static IO<Seq<Guid>> Clip(RhinoDoc doc, Seq<ViewportRef> rows, Func<ViewportTarget, HashSet<Guid>, HashSet<Guid>> change)
        => (from edits in IO.lift(() => rows.Bind(row => {
            HashSet<Guid> current = Clipping(doc, row);
            HashSet<Guid> wanted = change(row.Target, current);
            return toSeq(wanted - current).Map(plane => (Plane: plane, Viewport: row.Id, Cuts: true)) + toSeq(current - wanted).Map(plane => (Plane: plane, Viewport: row.Id, Cuts: false));
        }).Strict())
            let byPlane = edits.ToLookup(static edit => edit.Plane)
            from changed in edits.IsEmpty ? IO.pure(Seq<Guid>()) : ObjectEdits.Edit(doc, new ObjectTarget.Ids(toSeq(byPlane.Select(static held => held.Key))),
                plane => toSeq(byPlane[plane.Id]).Map(static edit => Step.Of<ClippingPlaneSurface>(surface =>
                    edit.Cuts ? surface.AddClipViewportId(edit.Viewport) : surface.RemoveClipViewportId(edit.Viewport))), Some(ObjectModes.Ignored))
            select changed).OnMainThread;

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

    public static unsafe Option<nint> Content(RhinoView view) => Native.Value<nint>(view, content => NativeMethods.rhino_view_content_read(view.RuntimeSerialNumber, (void**)content)).ToOption();

    [SupportedOSPlatform("macos")]
    public static Option<NSView> Viewed(nint content) => Optional(Runtime.GetNSObject<NSView>(content, owns: false));

    public static bool ContainsPixels(System.Drawing.Rectangle area)
        => area is { Width: > 0, Height: > 0 } && (long)area.X + area.Width <= int.MaxValue && (long)area.Y + area.Height <= int.MaxValue;

    public static bool Fits(System.Drawing.Rectangle area, System.Drawing.Size extent)
        => area is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 }
            && (long)area.X + area.Width <= extent.Width && (long)area.Y + area.Height <= extent.Height;

    // --- [VISIBILITY]

    public static IO<Seq<RhinoObject>> InFrustum(RhinoDoc doc, ViewportTarget target, ObjectType types = ObjectType.AnyObject, bool accurate = false)
        => With(doc, target, row => IO.lift(() => {
            RhinoViewport viewport = row.Viewport;
            ObjectEnumeratorSettings settings = new() {
                SpaceFilter = SpaceIn(Some(viewport)).Key,
                ViewportFilter = viewport, LockedObjects = true, ReferenceObjects = true, ObjectTypeFilter = types,
            };
            return Conversions.Rows(doc.Objects.GetObjectList(settings))
                .Filter(found => found.Geometry.GetBoundingBox(accurate) is { IsValid: true } box && viewport.IsVisible(box)).Strict();
        }).OnMainThread);

    public static unsafe IO<Seq<Guid>> Visible(RhinoView view, Option<System.Drawing.Rectangle> region = default)
        => IO.lift(() => Native.Rows<Guid, Guid>(view.RuntimeSerialNumber, static id => id, ids =>
            Native.Sent(region, area => NativeMethods.rhino_visible_objects_read(view.RuntimeSerialNumber, area, *ids)))).OnMainThread;

    public static unsafe IO<Seq<Option<(Guid Object, Option<ComponentIndex> Component)>>> Under(RhinoView view, Seq<System.Drawing.Point> points)
        => IO.lift(() => new rhino_object_component[points.Count])
            .Bind(hits => IO.lift(() => Native.Value<Unit>(view.RuntimeSerialNumber, _ => {
                fixed (System.Drawing.Point* at = points.AsSpan())
                fixed (rhino_object_component* output = hits)
                    return NativeMethods.rhino_screen_hits_read(view.RuntimeSerialNumber, at, output, (nuint)hits.Length);
            }))
                .Map(_ => toSeq(hits).Map(static hit => Conversions.Present(hit.@object.id).Map(id => (Object: id, Component: Conversions.Present(hit.component)))).Strict()))
            .OnMainThread;

    // --- [PROJECTION]

    public static Option<Transform> ScreenTransform(RhinoViewport viewport)
        => viewport.IsValidCamera && viewport.IsValidFrustum
            && viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Screen) is { IsValid: true, IsIdentity: false } screen ? Some(screen) : None;

    public static Option<ViewportScreen> Screen(RhinoViewport viewport)
        => from matrix in ScreenTransform(viewport)
           let port = viewport.Bounds
           where port is { Width: > 0, Height: > 0 }
           select new ViewportScreen(matrix, port);

    public static Point2d ToLocal(System.Drawing.Rectangle port, Point2d parent) => new(parent.X - port.X, parent.Y - port.Y);
    public static Point2d ToParent(System.Drawing.Rectangle port, Point2d local) => new(local.X + port.X, local.Y + port.Y);

    private static Point4d Homogeneous(Transform screen, Point3d point) {
        Point4d projected = new(point);
        projected.Transform(screen);
        return projected;
    }

    public static Option<Point2d> ClientPoint(Transform screen, Point3d point)
        => point.IsValid && screen.IsValid && Homogeneous(screen, point) is { W: > 0d and < double.PositiveInfinity } projected
            ? Conversions.Present(new Point3d(projected)).Map(static at => new Point2d(at)) : None;

    public static Option<Line> Sight(RhinoViewport viewport, Point2d client)
        => client.IsValid && viewport.GetFrustumLine(client.X, client.Y, out Line line) ? Sight(line, viewport.CameraZ) : None;

    public static Option<Line> Sight(Line line, Vector3d cameraZ)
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
