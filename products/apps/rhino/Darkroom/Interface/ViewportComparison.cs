using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Styles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ComparisonPage(Guid Session, int Index) {
    internal const int Length = 6;

    internal static int Count(int items) => int.Max(1, (items + Length - 1) / Length);

    internal static int Clamped(int page, int pages) => int.Clamp(page, 0, pages - 1);

    internal static Seq<T> Of<T>(Seq<T> items, int page)
        => items.Skip(Clamped(page, Count(items.Count)) * Length).Take(Length).Strict();
}

internal sealed record ViewportStyleChoice(Guid Id, string Name, Option<DisplayModeDefinition> Style) {
    internal IO<Guid> Registered(Guid owner)
        => Style.Map(style => DisplayModes.Ensure(owner, style)).IfNone(() => IO.pure(Id));
}

internal sealed record ViewportComparison(Guid Owner, ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Current, Seq<ViewportStyleChoice> Styles) {
    private static readonly Lazy<Seq<DisplayModeDefinition>> s_presets = new(static () => ViewportStyles.Architectural.Map(static style => style with { InMenu = false }).Strict());

    internal Option<Guid> Session { get; private init; }
    private HashMap<Guid, long> Changes { get; init; }
    public int Page { get; init; }

    internal bool Stands(DarkroomState room) => room.Picture.LiveViewport == Some(ViewportId);

    internal Option<ComparisonPage> Comparison => Session.Map(id => new ComparisonPage(id, Page));

    internal int PageCount => ComparisonPage.Count(Styles.Count);

    internal Seq<ViewportStyleChoice> Choices => Current.Cons(ComparisonPage.Of(Styles, Page));

    internal long Appearance(ViewportStyleChoice choice) => Changes.Find(choice.Id).IfNone(0L);

    internal static IO<Unit> Open(DarkroomState room)
        => (from closed in DarkroomState.Write(room.Document, view => (room with { View = view }).ShutWall().Tooled(None).View)
            from opened in IO.lift(Guid.CreateVersion7)
            from comparison in Read(room.Document, Some(opened))
            from shown in DarkroomState.Write(room.Document, view => view with { ViewportComparison = Some(comparison) })
            select unit).OnMainThread;

    internal static IO<ViewportComparison> Read(RhinoDoc doc, Option<Guid> session = default)
        => (from owner in IO.lift(static () => Conversions.Identified(typeof(DarkroomPlugIn).Assembly))
            from active in CurrentOf(doc, new ViewportTarget.Active())
            from catalog in Listed(owner, active.Mode.Id, session.IsSome)
            select new ViewportComparison(owner, active.Target, active.ViewportId, active.Mode, catalog) { Session = session }).OnMainThread;

    internal static IO<(ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Mode)> CurrentOf(RhinoDoc doc, ViewportTarget target)
        => Viewports.With(doc, target, row => use(Calls.Of(() => row.Viewport.DisplayMode))
            .Map(mode => (Target: target as ViewportTarget.Id ?? new ViewportTarget.Id(row.View is RhinoPageView { ActiveDetailId: var detail }
                    && detail != Guid.Empty ? detail : row.Viewport.Id), ViewportId: row.Viewport.Id, Mode: new ViewportStyleChoice(mode.Id, mode.LocalName, None)))
            .Bracket()).OnMainThread;

    private static IO<Seq<ViewportStyleChoice>> Listed(Guid owner, Guid active, bool comparison)
        => from catalog in DisplayModes.Catalog
           let presets = s_presets.Value.Map(style => new ViewportStyleChoice(DisplayModes.Id(owner, style), style.Name, Some(style))).Strict()
           let defined = toHashSet(presets.Map(static choice => choice.Id))
           select (presets.Filter(choice => choice.Id != active) + catalog.Filter(mode => mode.Id != active && mode.InMenu
                   && (!comparison || mode.SupportsViewportCapture) && !defined.Contains(mode.Id))
               .Map(static mode => new ViewportStyleChoice(mode.Id, mode.Name, None))).Strict();

    internal static IO<Unit> Watch(RhinoDoc doc, StateSource<DarkroomView> view)
        => (DisplayModes.Changed.Choose(static mode => Some((Viewport: Option<Guid>.None, Mode: mode)))
            + ViewEvent.Events.Of<ViewEvent.DisplayModeWritten>().Choose(static change => Some((Viewport: Option<Guid>.None, change.Mode)))
            + DisplayModes.Switches.In(doc).Choose(static change => Optional(change.Viewport)
                .Map(viewport => (Viewport: Some(viewport.Id), Mode: change.ChangedDisplayModeId))))
            .PerTurn().Within(changes => view.Read.Bind(views => views.Head.Bind(static state => state.ViewportComparison)
                .Map(held => held.Refresh(doc, changes)).IfNone(unitIO)));

    private IO<Unit> Refresh(RhinoDoc doc, Seq<(Option<Guid> Viewport, Guid Mode)> events)
        => when(events.Exists(change => change.Viewport.IsNone || change.Viewport == Some(ViewportId)),
            from current in CurrentOf(doc, Target)
            let ids = events.Filter(static change => change.Viewport.IsNone).Map(static change => change.Mode).Distinct().Strict()
            from catalog in ids.IsEmpty && current.Mode.Id == Current.Id ? IO.pure(Styles) : Listed(Owner, current.Mode.Id, Session.IsSome)
            from updated in DarkroomState.Write(doc, view => view.ViewportComparison.Filter(held => held.Session == Session)
                .Map(held => held.Refreshed(current.Mode, catalog, ids)).Filter(next => view.ViewportComparison != Some(next))
                .Map(next => view with { ViewportComparison = Some(next) }).IfNone(view))
            select unit).As().OnMainThread | @catch(static error => error.Only(RhinoReason.Missing), _ => Cancel(doc));

    private ViewportComparison Refreshed(ViewportStyleChoice current, Seq<ViewportStyleChoice> catalog, Seq<Guid> modes) {
        HashSet<Guid> changed = toHashSet(modes);
        HashMap<Guid, long> changes = current.Cons(catalog).Filter(choice => changed.Contains(choice.Id)
                || choice.Style.Exists(style => style.Basis != Some(DisplayModeBasis.Factory) && changed.Contains(style.Base)))
            .Fold(Changes, static (held, choice) => held.AddOrUpdate(choice.Id, held.Find(choice.Id).IfNone(0L) + 1L));
        ViewportComparison refreshed = this with { Current = current, Styles = catalog, Changes = changes };
        return refreshed with { Page = ComparisonPage.Clamped(Page, refreshed.PageCount) };
    }

    internal IO<Unit> Cancel(RhinoDoc doc)
        => DarkroomState.Write(doc, view => view.ViewportComparison.Exists(held => held.Session == Session)
            ? view with { ViewportComparison = None } : view);

    internal IO<Unit> Apply(DarkroomState room, ViewportStyleChoice choice) {
        RhinoDoc doc = room.Document;
        Option<ViewportComparison> expected = Session.IsSome ? Some(this) : room.View.ViewportComparison;
        return (from before in Ready(exact: true)
                from restored in when(Session.IsNone, DarkroomState.Write(doc, view => view.ViewportComparison == expected
                    ? view with { Tool = None, Preview = None } : view)).As()
                from mode in choice.Registered(Owner)
                from selected in Viewports.Edit(doc, new ViewportSet.One(Target), viewport =>
                    from stillReady in Ready(exact: false)
                    from current in use(Calls.Of(() => viewport.DisplayMode)).Map(static display => display.Id).Bracket()
                    from known in IO.lift(guard<Error>(Session.IsNone || current == Current.Id, () => Errors.Cancelled).ToFin())
                    from displayed in DisplayModes.Select(viewport, mode)
                    select unit, new Redraw.AllViews())
                from shown in DarkroomState.Write(doc, view => view.ViewportComparison.Map(static held => held.Session) == expected.Map(static held => held.Session)
                    ? view with { ViewportComparison = None, ShowViewport = true } : view)
                from page in ViewRows.Page(room, DarkroomInterface.Views)
                select unit).OnMainThread | @catch(static error => error.Is(Errors.Cancelled), static _ => unitIO);

        IO<Unit> Ready(bool exact)
            => from view in DarkroomState.ViewOf(doc).Read
               let current = view.Head.Bind(static held => held.ViewportComparison)
               let same = exact || Session.IsNone ? current == expected : current.Exists(held => held.Session == Session
                   && held.Page == Page && held.Current.Id == Current.Id && held.Choices.Exists(candidate => candidate.Id == choice.Id))
               from active in IO.lift(() => guard<Error>(same && doc.Views.ActiveView?.ActiveViewportID == ViewportId, () => Errors.Cancelled).ToFin())
               select unit;
    }
}
