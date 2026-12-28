using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing;
using Rasm.Storage.Files;
using Rhino.Display;
using Rhino;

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
    internal Option<StyleEdits> Edits { get; init; }
    internal long Revision { get; init; }
    internal bool IsTechnical { get; init; }
    internal bool AllowObjectAssignment { get; init; } = true;

    internal IO<Guid> Registered(Guid owner)
        => Style.Map(style => DisplayModes.Ensure(owner, style.Mode)).IfNone(() => IO.pure(Id));
}

internal sealed record ViewportComparison(Guid Owner, ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Current, Seq<ViewportStyleChoice> Styles) {
    internal Option<Guid> Session { get; private init; }
    private HashMap<Guid, long> Changes { get; init; }
    public int Page { get; init; }
    internal Option<Guid> Editing { get; init; }
    internal Option<(Key Id, long Started)> Filling { get; init; }
    internal Seq<StyleVariation> SavedStyles { get; init; }

    // --- [READINGS]

    internal Option<ViewportComparison> Back => Editing.Map(_ => this with { Editing = None, Filling = None });

    internal bool Stands(Workspace workspace) => workspace.Picture.LiveViewport == Some(ViewportId);

    internal Option<ComparisonPage> Comparison => Session.Map(id => new ComparisonPage(id, Page));

    internal int PageCount(Workspace workspace) => ComparisonPage.Count(List(workspace).Count);

    internal bool IsSaved(Guid id) => SavedStyles.Exists(style => style.Id == id);

    internal Seq<ViewportStyleChoice> Choices(Workspace workspace)
        => Editing.Bind(id => Variations(workspace).Find(draft => draft.Id == id)).Map(draft => {
            ViewportStyleChoice live = Choice(draft);
            return live.Id == Current.Id ? live with { Id = draft.Id } : live;
        })
            .Match(
                Some: draft => Current.Cons(draft.Cons(ComparisonPage.Of(List(workspace), Page).Filter(choice => choice.Id != draft.Id))),
                None: () => Current.Cons(ComparisonPage.Of(List(workspace), Page)));

    internal Seq<ViewportStyleChoice> List(Workspace workspace) {
        Seq<ViewportStyleChoice> variations = Variations(workspace).Map(Choice).Strict();
        HashSet<Guid> ids = toHashSet(variations.Map(static style => style.Id));
        return (variations + Styles.Filter(style => !ids.Contains(style.Id))).Filter(style => style.Id != Current.Id).Strict();
    }

    internal Option<StyleVariation> Active(Workspace workspace)
        => Editing.Bind(id => Variations(workspace).Find(draft => draft.Id == id));

    private Seq<StyleVariation> Variations(Workspace workspace) {
        HashSet<Guid> drafts = toHashSet(workspace.View.StyleVariations.Map(static style => style.Id));
        return workspace.View.StyleVariations + SavedStyles.Filter(style => !drafts.Contains(style.Id));
    }

    private ViewportStyleChoice Choice(StyleVariation draft) {
        VisualStyle style = draft.Named().Style;
        Option<ViewportStyleChoice> basis = Styles.Find(held => held.Id == style.Basis);
        return new ViewportStyleChoice(DisplayModes.Id(Owner, style.Mode), style.Name, Some(style)) {
            Edits = Some(draft.Edits),
            Revision = draft.Revision,
            IsTechnical = basis.Exists(static held => held.IsTechnical),
            AllowObjectAssignment = basis.ForAll(static held => held.AllowObjectAssignment),
        };
    }

    internal StyleRevision Appearance(ViewportStyleChoice choice)
        => new(Changes.Find(choice.Id).IfNone(0L), choice.Revision, choice.Edits);

    // --- [AUTHORING]

    internal IO<Unit> Edit(Workspace workspace, ViewportStyleChoice choice)
        => (from opened in Session.IsSome ? IO.pure(Session) : IO.lift(static () => Some(Guid.CreateVersion7()))
            from draft in Variations(workspace).Find(variation => Choice(variation).Id == choice.Id || variation.Id == choice.Id).Match(
                Some: IO.pure,
                None: () => choice.Style.Match(Some: IO.pure, None: () => VisualStyle.Registered(choice.Id, choice.Name))
                    .Map(style => new StyleVariation(Guid.CreateVersion7(), style, new StyleEdits(choice.Name))))
            from edited in Workspace.Write(workspace.Document, view => view with {
                ViewportComparison = Some(this with { Session = opened, Editing = Some(draft.Id), Filling = None }),
                StyleVariations = view.StyleVariations.Exists(held => held.Id == draft.Id) ? view.StyleVariations : draft.Cons(view.StyleVariations),
                ShowViewport = true,
            })
            select edited).OnMainThread;

    internal IO<Unit> Duplicate(Workspace workspace, StyleVariation active) {
        StyleVariation clean = active.Named();
        StyleVariation copy = new(Guid.CreateVersion7(), clean.Source,
            clean.Edits with { Name = Wording.Write(LocalText.Culture, "Style.Copy", ("name", clean.Edits.Name)) });
        return Workspace.Write(workspace.Document, view => view.ViewportComparison.Filter(Owns)
            .Map(held => view with {
                ViewportComparison = Some(held with { Editing = Some(copy.Id), Filling = None }),
                StyleVariations = copy.Cons(view.StyleVariations),
            }).IfNone(view));
    }

    internal static IO<Unit> Reset(Workspace workspace, StyleVariation active)
        => Workspace.Write(workspace.Document, view => view with {
            StyleVariations = view.StyleVariations.Exists(draft => draft.Id == active.Id)
                ? view.StyleVariations.Map(draft => draft.Id == active.Id ? draft.Reset() : draft).Strict()
                : active.Reset().Cons(view.StyleVariations),
        });

    internal IO<Unit> Discard(Workspace workspace, StyleVariation active)
        => Workspace.Write(workspace.Document, view => view.ViewportComparison.Filter(Owns)
            .Map(held => view with {
                ViewportComparison = Some(held with { Editing = None, Filling = None }),
                StyleVariations = view.StyleVariations.Filter(draft => draft.Id != active.Id).Strict(),
            }).IfNone(view));

    internal IO<Unit> Forget(Workspace workspace, StyleVariation active)
        => DisplayModes.Remove(Owner, Choice(active).Id)
            >> StyleVariation.Forget(Owner, active.Id)
            >> Workspace.Write(workspace.Document, view => view.ViewportComparison.Filter(Owns)
            .Map(held => view with {
                ViewportComparison = Some(held with {
                    SavedStyles = held.SavedStyles.Filter(prior => prior.Id != active.Id).Strict(),
                    Editing = None,
                    Filling = None,
                }),
                StyleVariations = view.StyleVariations.Filter(prior => prior.Id != active.Id).Strict(),
            }).IfNone(view));

    internal IO<Unit> Save(Workspace workspace, StyleVariation draft) {
        StyleVariation clean = draft.Named();
        ViewportStyleChoice choice = Choice(clean);
        return from id in choice.Registered(Owner)
               from saved in clean.Save(Owner)
               from refreshed in Workspace.Write(workspace.Document, view => view.ViewportComparison.Filter(Owns)
                   .Map(held => view with {
                       ViewportComparison = Some(held with {
                           SavedStyles = clean.Cons(held.SavedStyles.Filter(prior => prior.Id != clean.Id)).Strict(),
                       }),
                       StyleVariations = view.StyleVariations.Filter(prior => prior.Id != clean.Id).Strict(),
                   }).IfNone(view))
               from published in Apply(workspace, choice, Some(id))
               select published;
    }

    internal static IO<Unit> Export(Workspace workspace, StyleVariation active) {
        StyleVariation clean = active.Named();
        return StyleFile(workspace.Document, FileChoice.Save, Some(clean.Edits.Name))
            .Bind(file => DisplayModes.Temporary(clean.Style.Mode, id => DisplayModes.Export(id, file)))
            .OnMainThread;
    }

    internal IO<Unit> Import(Workspace workspace)
        => (from file in StyleFile(workspace.Document, FileChoice.Open)
            from id in DisplayModes.Import(file)
            from name in DisplayModes.With(id, static mode => IO.pure(mode.LocalName))
            from style in VisualStyle.Registered(id, name)
            from opened in Edit(workspace, new ViewportStyleChoice(id, name, Some(style)))
            select opened).OnMainThread;

    private static IO<FilePath> StyleFile(RhinoDoc doc, FileChoice choice, Option<string> suggested = default) {
        const string Suffix = ".ini";
        string prompt = Wording.Write(LocalText.Culture, choice == FileChoice.Open ? "Style.Import" : "Style.Export");
        return Prompt.Of(prompt, new ValueRequest<string>(new Domain<string>.File(new FileRules(choice) {
            Kinds = [(Wording.Write(LocalText.Culture, "Views.ViewportStyle"), [Suffix])],
        })) {
            Default = suggested.Map(static name => name + Suffix),
        }).Ask(doc)
            .Bind(entered => IO.lift(FilePath.From(choice == FileChoice.Save && !Path.HasExtension(entered.Value)
                ? entered.Value + Suffix
                : entered.Value)));
    }

    // --- [LIFECYCLE]

    internal static IO<Unit> Open(Workspace workspace)
        => (from opened in IO.lift(Guid.CreateVersion7)
            from comparison in Read(workspace.Document, Some(opened))
            from shown in Workspace.Write(workspace.Document, view => (workspace with { View = view }).ShutWall().Tooled(None).View with {
                ViewportComparison = Some(comparison),
            })
            select shown).OnMainThread;

    internal static IO<ViewportComparison> Read(RhinoDoc doc, Option<Guid> session = default)
        => (from owner in IO.lift(static () => Conversions.Identified(typeof(DarkroomPlugIn).Assembly))
            from active in CurrentOf(doc, new ViewportTarget.Active())
            from catalog in Listed(owner, session.IsSome)
            from variations in StyleVariation.Read(owner)
            let comparison = new ViewportComparison(owner, active.Target, active.ViewportId, active.Mode, catalog) { Session = session, SavedStyles = variations }
            select comparison with { Current = comparison.Known(active.Mode) }).OnMainThread;

    internal static IO<(ViewportTarget.Id Target, Guid ViewportId, ViewportStyleChoice Mode)> CurrentOf(RhinoDoc doc, ViewportTarget target)
        => Viewports.With(doc, target, row => use(Calls.Of(() => row.Viewport.DisplayMode))
            .Map(mode => (Target: target as ViewportTarget.Id ?? new ViewportTarget.Id(row.View is RhinoPageView { ActiveDetailId: var detail }
                    && detail != Guid.Empty ? detail : row.Viewport.Id),
                ViewportId: row.Viewport.Id,
                Mode: new ViewportStyleChoice(mode.Id, mode.LocalName, None) {
                    IsTechnical = mode.IsTechnical,
                    AllowObjectAssignment = mode.AllowObjectAssignment,
                }))
            .Bracket()).OnMainThread;

    private static IO<Seq<ViewportStyleChoice>> Listed(Guid owner, bool comparison)
        => StandardStyles.Read.Bind(styles => DisplayModes.Catalog.Map(catalog => {
            HashMap<Guid, DisplayModeInfo> info = toHashMap(catalog.Map(static mode => (mode.Id, mode)));
            Seq<ViewportStyleChoice> presets = styles.Map(style => {
                Option<DisplayModeInfo> basis = info.Find(style.Basis);
                return new ViewportStyleChoice(DisplayModes.Id(owner, style.Mode), style.Name, Some(style)) {
                    IsTechnical = basis.Exists(static held => held.IsTechnical),
                    AllowObjectAssignment = basis.ForAll(static held => held.AllowObjectAssignment),
                };
            }).Strict();
            HashSet<Guid> defined = toHashSet(presets.Map(static choice => choice.Id));
            return (presets + catalog.Filter(mode => mode.InMenu
                    && (!comparison || mode.SupportsViewportCapture) && !defined.Contains(mode.Id))
                .Map(static mode => new ViewportStyleChoice(mode.Id, mode.Name, None) {
                    IsTechnical = mode.IsTechnical,
                    AllowObjectAssignment = mode.AllowObjectAssignment,
                })).Strict();
        }));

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
            from updated in Workspace.Write(doc, view => view.ViewportComparison.Filter(Owns)
                .Map(held => held.Refreshed(current.Mode, catalog, ids)).Filter(next => view.ViewportComparison != Some(next))
                .Map(next => view with { ViewportComparison = Some(next) }).IfNone(view))
            select unit).As().OnMainThread | @catch(static error => error.Only(RhinoReason.Missing), _ => Cancel(doc));

    private ViewportComparison Refreshed(ViewportStyleChoice current, Seq<ViewportStyleChoice> catalog, Seq<Guid> modes) {
        HashSet<Guid> changed = toHashSet(modes);
        HashMap<Guid, long> changes = Changes.AddOrUpdateRange(current.Cons(catalog).Filter(choice => changed.Contains(choice.Id)
                || choice.Style.Exists(style => style.Inheritance != Some(DisplayModeBasis.Factory) && changed.Contains(style.Basis)))
            .Map(choice => (choice.Id, Changes.Find(choice.Id).IfNone(0L) + 1L)));
        ViewportComparison refreshed = this with { Current = current, Styles = catalog, Changes = changes };
        refreshed = refreshed with { Current = refreshed.Known(current) };
        return refreshed with { Page = ComparisonPage.Clamped(Page, ComparisonPage.Count(catalog.Count + SavedStyles.Count)) };
    }

    internal IO<Unit> Cancel(RhinoDoc doc)
        => Workspace.Write(doc, view => view.ViewportComparison.Exists(Owns)
            ? view with { ViewportComparison = Back } : view);

    private bool Owns(ViewportComparison held) => held.Session == Session && held.ViewportId == ViewportId;

    internal IO<Unit> Apply(Workspace workspace, ViewportStyleChoice choice, Option<Guid> registered = default) {
        RhinoDoc doc = workspace.Document;
        bool OwnsPage(Option<ViewportComparison> current) => Session.IsSome
            ? current.Exists(held => Owns(held) && held.Page == Page)
            : current == workspace.View.ViewportComparison;
        IO<Unit> Ready()
            => from view in Workspace.ViewOf(doc).Read
               let current = view.Head.Bind(static held => held.ViewportComparison)
               let latest = view.Head.Map(held => workspace with { View = held }).IfNone(workspace)
               let same = OwnsPage(current) && (registered.IsSome
                   ? current.Exists(held => held.Current.Id == Current.Id)
                   : Session.IsNone || current.Exists(held => held.Current.Id == Current.Id
                       && held.Choices(latest).Exists(item => item.Id == choice.Id && Equals(held.Appearance(item), Appearance(choice)))))
               from active in IO.lift(() => guard<Error>(same && doc.Views.ActiveView?.ActiveViewportID == ViewportId, () => Errors.Cancelled).ToFin())
               select unit;

        return (from before in Ready()
                from mode in registered.Match(Some: IO.pure, None: () => choice.Registered(Owner))
                from selected in Viewports.Edit(doc, new ViewportSet.One(Target), row =>
                    from stillReady in Ready()
                    from current in use(Calls.Of(() => row.Viewport.DisplayMode)).Map(static display => display.Id).Bracket()
                    from known in IO.lift(guard<Error>(current == Current.Id, () => Errors.Cancelled).ToFin())
                    from displayed in DisplayModes.Select(row.Viewport, mode)
                    select unit, new Redraw.AllViews())
                from refreshed in DisplayModes.With(mode, selected => selected.IsTechnical || Current.IsTechnical
                    ? DisplayModes.RefreshPipelines(doc)
                    : DisplayModes.Concept.Map(concept => concept == mode || concept == Current.Id || choice.Style.Exists(style => style.Basis == concept))
                        .Bind(refresh => when(refresh, DisplayModes.RefreshPipelines(doc)).As().Map(unit))
                        | @catch(static error => error.Only(RhinoReason.Missing) || error.Only(RhinoReason.Unsupported), static _ => unitIO))
                from shown in Workspace.Write(doc, view => OwnsPage(view.ViewportComparison) ? view with {
                    ViewportComparison = None,
                    ShowViewport = true,
                    Tool = None,
                    Preview = None,
                } : view)
                select shown).OnMainThread | @catch(static error => error.Is(Errors.Cancelled), static _ => unitIO);
    }
}
