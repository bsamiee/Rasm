using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Display;

namespace Darkroom.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ComparisonPage(Guid Session, int Index) {
    internal const int Length = 6;

    internal static int Count(int items) => items <= 0 ? 1 : (items - 1) / Length + 1;

    internal static int Clamped(int page, int pages) => int.Clamp(page, 0, pages - 1);

    internal static Seq<T> Of<T>(Seq<T> items, int page)
        => items.Skip(Clamped(page, Count(items.Count)) * Length).Take(Length).Strict();
}

internal sealed record StyleRevision(long Mode, long Draft, Option<StyleEdits> Inputs) {
    internal bool Precedes(StyleRevision other) => (Mode, Draft).CompareTo((other.Mode, other.Draft)) < 0;
}

internal sealed record ViewportStyleChoice(Guid Id, string Name, Option<VisualStyle> Style) {
    internal Option<StyleVariation> Draft { get; init; }
    internal bool IsTechnical { get; init; }
}

internal sealed record ViewportComparison(Guid Owner, ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Current, Seq<ViewportStyleChoice> Styles) {
    internal Option<Guid> Session { get; private init; }
    private HashMap<Guid, long> Changes { get; init; }
    public int Page { get; init; }
    internal Option<Guid> Editing { get; init; }
    internal Option<(Key Id, long Started)> Filling { get; init; }
    internal Seq<StyleVariation> SavedStyles { get; init; }
    internal Option<ViewportStyle> CurrentLook { get; private init; }
    internal Seq<DisplayModeInfo> Registered { get; private init; }

    // --- [READINGS]

    internal Option<ViewportComparison> Back => Editing.Map(_ => this with { Editing = None, Filling = None });

    internal bool Stands(Workspace workspace) => workspace.Picture.Viewer.Exists(viewer => viewer.Viewport == ViewportId);

    internal Option<ComparisonPage> Comparison => Session.Map(id => new ComparisonPage(id, Page));

    private (Option<Guid> Session, Guid Viewport, int Page) Place => (Session, ViewportId, Page);

    internal int PageCount(Workspace workspace) => ComparisonPage.Count(List(workspace).Count);

    internal Seq<ViewportStyleChoice> Choices(Workspace workspace) {
        Seq<ViewportStyleChoice> page = ComparisonPage.Of(List(workspace), Page);
        return Current.Cons(Active(workspace).Map(Choice)
            .Map(live => live.Id != Current.Id ? live : live with { Id = live.Draft.Map(static draft => draft.Id).IfNone(live.Id) })
            .Map(live => live.Cons(page.Filter(choice => choice.Id != live.Id))).IfNone(page));
    }

    internal Seq<ViewportStyleChoice> List(Workspace workspace) {
        Seq<ViewportStyleChoice> variations = Variations(workspace).Map(Choice).Strict();
        HashSet<Guid> ids = toHashSet(variations.Map(static style => style.Id));
        return (variations + Styles.Filter(style => !ids.Contains(style.Id))).Filter(style => style.Id != Current.Id).Strict();
    }

    internal Option<StyleVariation> Active(Workspace workspace) => Editing.Bind(id => Variations(workspace).Find(draft => draft.Id == id));

    private Seq<StyleVariation> Variations(Workspace workspace) {
        HashSet<Guid> drafts = toHashSet(workspace.View.StyleVariations.Map(static style => style.Id));
        return workspace.View.StyleVariations + SavedStyles.Filter(style => !drafts.Contains(style.Id));
    }

    internal ViewportStyleChoice Choice(StyleVariation draft) {
        VisualStyle style = draft.Style;
        return new ViewportStyleChoice(DisplayModes.Id(Owner, style.Mode), style.Name, Some(style)) { Draft = Some(draft) };
    }

    internal StyleRevision Appearance(ViewportStyleChoice choice)
        => new(Changes.Find(choice.Id).IfNone(0L), choice.Draft.Map(static draft => draft.Revision).IfNone(0L), choice.Draft.Map(static draft => draft.Edits));

    // --- [AUTHORING]

    [Description("The variation a style is edited as, with every setting Rhino holds for its source. A style nobody varied yet starts one")]
    internal IO<StyleVariation> Variation(Workspace workspace, ViewportStyleChoice choice)
        => Variations(workspace).Find(variation => choice.Draft.Exists(draft => draft.Id == variation.Id) || Choice(variation).Id == choice.Id).Match(
            Some: IO.pure,
            None: () => choice.Style.Match(Some: IO.pure, None: () => VisualStyle.Registered(choice.Id, choice.Name))
                .Map(style => new StyleVariation(Guid.CreateVersion7(), style, new StyleEdits(choice.Name)))).Bind(static found => found.Opened);

    internal IO<Unit> Edit(Workspace workspace, ViewportStyleChoice choice) => Opened(workspace, choice).Map(static _ => unit);

    internal IO<(ViewportComparison Comparison, StyleVariation Draft)> Opened(Workspace workspace, ViewportStyleChoice choice)
        => (from session in Session.IsSome ? IO.pure(Session) : IO.lift(static () => Some(Guid.CreateVersion7()))
            from draft in Variation(workspace, choice)
            from look in LookOf(Current.Id)
            let opened = this with { Session = session, Editing = Some(draft.Id), Filling = None, CurrentLook = look }
            from shown in Workspace.Write(workspace.Document, view => view with {
                ViewportComparison = Some(opened),
                StyleVariations = draft.In(view.StyleVariations),
                ShowViewport = true,
            })
            select (opened, draft)).OnMainThread;

    private static IO<Option<ViewportStyle>> LookOf(Guid mode)
        => DisplayModes.Style(mode).Map(Some) | @catch(static error => error.IsExpected && !error.IsCancellation, static _ => IO.pure(Option<ViewportStyle>.None));

    private static IO<Unit> Updated(RhinoDoc doc, Func<ViewportComparison, ViewportComparison> change, Func<Seq<StyleVariation>, Seq<StyleVariation>> drafts)
        => Workspace.Write(doc, view => view with {
            ViewportComparison = view.ViewportComparison.Map(held => change(held) with { Filling = None }),
            StyleVariations = drafts(view.StyleVariations).Strict(),
        });

    internal static IO<Unit> Duplicate(RhinoDoc doc, StyleVariation active) {
        StyleVariation copy = active.Copied(active.CopyName);
        return Updated(doc, held => held with { Editing = held.Editing.Map(id => id == active.Id ? copy.Id : id) }, drafts => copy.Cons(drafts));
    }

    internal static IO<Unit> Discard(RhinoDoc doc, StyleVariation active)
        => Updated(doc, held => held with { Editing = held.Editing.Filter(id => id != active.Id) }, drafts => drafts.Filter(draft => draft.Id != active.Id));

    internal IO<Unit> Forget(RhinoDoc doc, StyleVariation active)
        => DisplayModes.Remove(Owner, Choice(active).Id) >> StyleVariation.Forget(Owner, active.Id)
            >> Updated(doc, held => held with {
                SavedStyles = held.SavedStyles.Filter(prior => prior.Id != active.Id).Strict(),
                Editing = held.Editing.Filter(id => id != active.Id),
            }, drafts => drafts.Filter(prior => prior.Id != active.Id));

    [Description("Registers the style with Rhino and keeps its edits for the next session. Answers the display mode it became")]
    internal IO<Guid> Keep(RhinoDoc doc, StyleVariation draft)
        => from id in DisplayModes.Ensure(Owner, draft.Style.Mode)
           from saved in draft.Save(Owner)
           from shown in Updated(doc, held => held with { SavedStyles = draft.Named().In(held.SavedStyles) }, drafts => drafts.Filter(prior => prior.Id != draft.Id))
           select id;

    internal IO<Unit> Save(Workspace workspace, StyleVariation draft)
        => Keep(workspace.Document, draft).Bind(id => Apply(workspace, Choice(draft), Some(id)));

    internal static IO<Unit> Export(RhinoDoc doc, ViewportStyleChoice choice)
        => StyleFile(doc, FileChoice.Save, Some(choice.Name)).Bind(file => choice.Style.Match(
            Some: style => DisplayModes.Temporary(style.Mode, id => DisplayModes.Export(id, file)),
            None: () => DisplayModes.Export(choice.Id, file))).OnMainThread;

    [Description("Reads a style file into Rhino. Every variation of a mode the file replaces follows its new settings")]
    internal static IO<VisualStyle> Imported(RhinoDoc doc)
        => (from file in StyleFile(doc, FileChoice.Open)
            from id in DisplayModes.Import(file)
            from name in DisplayModes.With(id, static mode => IO.pure(mode.LocalName))
            from style in VisualStyle.Registered(id, name)
            from renewed in Updated(doc, held => held with { SavedStyles = held.SavedStyles.Map(saved => saved.Renewed(style)).Strict() }, drafts => drafts.Map(draft => draft.Renewed(style)))
            select style).OnMainThread;

    internal IO<Unit> Import(Workspace workspace)
        => from style in Imported(workspace.Document)
           from current in Workspace.Read(workspace.Document)
           let renewed = this with { SavedStyles = SavedStyles.Map(held => held.Renewed(style)).Strict() }
           from opened in renewed.Edit(current, renewed.Variations(current).Find(held => held.Source == style).Map(renewed.Choice)
               .IfNone(() => new ViewportStyleChoice(style.Basis, style.Name, Some(style))))
           select opened;

    private static IO<FilePath> StyleFile(RhinoDoc doc, FileChoice choice, Option<string> suggested = default)
        => Prompt.Of(Wording.Write(LocalText.Culture, choice == FileChoice.Open ? "Style.Import" : "Style.Export"), new FileRequest(new FileRules(choice) {
            Kinds = [(Wording.Write(LocalText.Culture, "Views.ViewportStyle"), [".ini"])],
        }) { Default = suggested.Map(static name => $"{name}.ini") }).Ask(doc);

    // --- [LIFECYCLE]

    internal static IO<Unit> Open(Workspace workspace)
        => (from opened in IO.lift(Guid.CreateVersion7)
            from comparison in Read(workspace.Document, Some(opened))
            from shown in Workspace.Write(workspace.Document, view => (workspace with { View = view }).CloseSheet().Tooled(None).View with {
                ViewportComparison = Some(comparison),
            })
            select shown).OnMainThread;

    internal static IO<ViewportComparison> Read(RhinoDoc doc, Option<Guid> session = default)
        => (from owner in IO.lift(static () => Conversions.Identified(typeof(DarkroomPlugIn).Assembly))
            from active in CurrentOf(doc, new ViewportTarget.Active())
            from catalog in Listed(owner, session.IsSome)
            from variations in StyleVariation.Read(owner)
            from registered in DisplayModes.Ensured(owner)
            let comparison = new ViewportComparison(owner, active.Target, active.ViewportId, active.Mode, catalog) {
                Session = session, SavedStyles = variations, Registered = registered,
            }
            select comparison with { Current = comparison.Known(active.Mode) }).OnMainThread;

    internal static IO<(ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Mode)> CurrentOf(RhinoDoc doc, ViewportTarget target)
        => Viewports.With(doc, target, row => use(Calls.Of(() => row.Viewport.DisplayMode))
            .Map(mode => (Target: target as ViewportTarget.Id ?? new ViewportTarget.Id(row.View is RhinoPageView { ActiveDetailId: var detail }
                    && detail != Guid.Empty ? detail : row.Viewport.Id),
                ViewportId: row.Viewport.Id,
                Mode: new ViewportStyleChoice(mode.Id, mode.LocalName, None)))
            .Bracket()).OnMainThread;

    private static IO<Seq<ViewportStyleChoice>> Listed(Guid owner, bool comparison)
        => from styles in StandardStyles.Read
           from catalog in DisplayModes.Catalog
           let presets = styles.Map(style => new ViewportStyleChoice(DisplayModes.Id(owner, style.Mode), style.Name, Some(style))).Strict()
           let defined = toHashSet(presets.Map(static choice => choice.Id))
           select (presets + catalog.Filter(mode => mode.InMenu && (!comparison || !mode.HostsRenderer) && !defined.Contains(mode.Id))
               .Map(static mode => new ViewportStyleChoice(mode.Id, mode.Name, None) { IsTechnical = mode.IsTechnical })).Strict();

    private ViewportStyleChoice Known(ViewportStyleChoice current)
        => (SavedStyles.Map(Choice).Find(held => held.Id == current.Id)
            || Styles.Find(held => held.Id == current.Id)).IfNone(current);

    internal static IO<Unit> Watch(RhinoDoc doc, StateSource<WorkspaceView> view)
        => (DisplayModes.Changed.Choose(static mode => Some((Viewport: Option<Guid>.None, Mode: mode)))
            + ViewEvent.Events.Of<ViewEvent.DisplayModeWritten>().Choose(static change => Some((Viewport: Option<Guid>.None, change.Mode)))
            + Viewports.ModeSwitched.In(doc).Choose(static change => Optional(change.Viewport)
                .Map(viewport => (Viewport: Some(viewport.Id), Mode: change.ChangedDisplayModeId))))
            .PerTurn().Within(changes => view.Read.Bind(views => views.Head.Bind(static state => state.ViewportComparison)
                .Map(held => held.Refresh(doc, changes)).IfNone(unitIO)));

    private IO<Unit> Refresh(RhinoDoc doc, Seq<(Option<Guid> Viewport, Guid Mode)> events)
        => when(events.Exists(change => change.Viewport.IsNone || change.Viewport == Some(ViewportId)),
            from current in CurrentOf(doc, Target)
            let ids = events.Filter(static change => change.Viewport.IsNone).Map(static change => change.Mode).Distinct().Strict()
            from catalog in ids.IsEmpty && current.Mode.Id == Current.Id ? IO.pure(Styles) : Listed(Owner, Session.IsSome)
            from saved in ids.IsEmpty ? IO.pure(SavedStyles) : StyleVariation.Read(Owner)
            from registered in ids.IsEmpty ? IO.pure(Registered) : DisplayModes.Ensured(Owner)
            from look in Editing.IsSome ? LookOf(current.Mode.Id) : IO.pure(CurrentLook)
            from updated in Workspace.Write(doc, view => view.ViewportComparison.Filter(Owns)
                .Map(held => (held with { SavedStyles = saved, Registered = registered, CurrentLook = look }).Refreshed(current.Mode, catalog, ids))
                .Filter(next => view.ViewportComparison != Some(next))
                .Map(next => view with { ViewportComparison = Some(next) }).IfNone(view))
            select unit).As().OnMainThread | @catch(static error => error.Only(RhinoReason.Missing), _ => Cancel(doc));

    private ViewportComparison Refreshed(ViewportStyleChoice current, Seq<ViewportStyleChoice> catalog, Seq<Guid> modes) {
        HashSet<Guid> changed = toHashSet(modes);
        HashMap<Guid, long> changes = Changes.AddOrUpdateRange(current.Cons(catalog).Filter(choice => changed.Contains(choice.Id)
                || choice.Style.Exists(style => style.Inheritance != Some(DisplayModeBasis.Factory) && changed.Contains(style.Basis)))
            .Map(choice => (choice.Id, Changes.Find(choice.Id).IfNone(0L) + 1L)));
        ViewportComparison refreshed = this with { Styles = catalog, Changes = changes };
        return refreshed with { Current = refreshed.Known(current), Page = ComparisonPage.Clamped(Page, ComparisonPage.Count(catalog.Count + SavedStyles.Count)) };
    }

    internal IO<Unit> Cancel(RhinoDoc doc)
        => Workspace.Write(doc, view => view.ViewportComparison.Exists(Owns)
            ? view with { ViewportComparison = Back } : view);

    private bool Owns(ViewportComparison held) => held.Session == Session && held.ViewportId == ViewportId;

    internal IO<Unit> Apply(Workspace workspace, ViewportStyleChoice choice, Option<Guid> registered = default) {
        RhinoDoc doc = workspace.Document;
        Option<(Option<Guid> Session, Guid Viewport, int Page)> place = Session.IsSome ? Some(Place) : workspace.View.ViewportComparison.Map(static held => held.Place);
        bool Stays(Option<ViewportComparison> open) => open.Map(static held => held.Place) == place;
        IO<Unit> ready = (
            from view in Workspace.ViewOf(doc).Read
            from mode in Viewports.With(doc, Target, static row => IO.lift(() => Viewports.Mode(row.Viewport)))
            let open = view.Head.Bind(static held => held.ViewportComparison)
            let latest = view.Head.Map(held => workspace with { View = held }).IfNone(workspace)
            from same in IO.lift(() => guard<Error>(mode == Some(Current.Id) && doc.Views.ActiveView?.ActiveViewportID == ViewportId && Stays(open)
                && (Session.IsNone || open.Exists(held => held.Current.Id == Current.Id && (registered.IsSome
                    || held.Choices(latest).Exists(item => item.Id == choice.Id && Equals(held.Appearance(item), Appearance(choice)))))), () => Errors.Cancelled).ToFin())
            select unit).OnMainThread;

        return (from before in ready
                from mode in registered.Match(Some: IO.pure, None: () => choice.Style.Map(style => DisplayModes.Ensure(Owner, style.Mode)).IfNone(() => IO.pure(choice.Id)))
                from still in ready
                from displayed in DisplayModes.Show(doc, Target, mode)
                from closed in Workspace.Write(doc, view => Stays(view.ViewportComparison) ? view with {
                    ViewportComparison = None,
                    ShowViewport = true,
                    Tool = None,
                    Preview = None,
                } : view)
                select closed).OnMainThread | @catch(static error => error.Is(Errors.Cancelled), static _ => unitIO);
    }
}
