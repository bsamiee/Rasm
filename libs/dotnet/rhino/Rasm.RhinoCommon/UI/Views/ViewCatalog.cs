using System.Collections.Generic;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewCatalog(Seq<HostView> Rows) {
    public Option<HelpTopic> Help { get; init; }

    private static readonly Atom<Option<ViewCatalog>> s_loaded = Atom(Option<ViewCatalog>.None);

    internal static Fin<ViewCatalog> Current => s_loaded.Value.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(ViewCatalog)));

    internal static IO<Unit> Load(ViewCatalog catalog)
        => (from identified in IO.lift(catalog.Rows.Bind(Tree).Traverse(static view => Conversions.Identified(view.Identity)).As())
            from registered in unless(RhinoApp.IsRunningHeadless, catalog.Registered).As()
            from released in Scopes.Released(() => s_loaded.Swap(held => held.Exists(active => ReferenceEquals(active, catalog)) ? None : held))
            from published in s_loaded.SwapIO(_ => Some(catalog))
            select unit).Scoped().OnMainThread;

    public static IO<Unit> ResetMessageBoxes
        => Loaded<HostView.Dialog>()
            .Bind(static dialogs => dialogs.Choose(static dialog => dialog.Suppression).MapM(static shows => shows.Write(value: true)))
            .Map(static _ => unit);

    private Seq<T> Listed<T>() where T : HostView => toSeq(Rows.OfType<T>()).Filter(static view => view.Presentation.Platforms.IsCurrent).Strict();

    private static IO<Seq<T>> Loaded<T>() where T : HostView => IO.lift(static () => Current.Map(static catalog => catalog.Listed<T>()));

    private static Seq<HostView> Tree(HostView view)
        => view switch {
            HostView.Page page => Seq(view) + page.SubPages.Bind(Tree),
            HostView.Panel or HostView.Window or HostView.Dialog or HostView.Popover or HostView.Section
                or HostView.PropertiesPage or HostView.Tab or HostView.Pane or HostView.ContentSection => [view],
        };

    private IO<Unit> Registered
        => from panels in IO.lift(() => Conversions.Unique(Listed<HostView.Panel>(), static panel => panel.Identity.GUID))
           from sections in IO.lift(Listed<HostView.ContentSection>)
           from fallback in iff(panels.Exists(static panel => panel.Presentation.Icon.IsNone),
               IO.lift(static () => Session.Assembly.Map(IconResource.PlugIn)), IO.pure(Option<IconResource>.None)).As()
           from registered in Register(panels, (panel, plugIn) => RegisterPanel(panel, plugIn, panel.Presentation.Icon | fallback))
           from embedded in when(!sections.IsEmpty,
               HostEvent.Of<AddCustomUISectionsEventArgs>(static h => AddCustomUISections.OnAddCustomUISections += h, static h => AddCustomUISections.OnAddCustomUISections -= h)
                   .Within(args => IO.lift(() => sections.Iter(section => args.ExpandableContentUI.AddSection(new DefinedContentSection(section)))))).As()
           let byId = toHashMap(panels.Map(static panel => (panel.Identity.GUID, panel)))
           from notifications in Optional(Eto.Forms.Application.Instance).Filter(_ => !byId.IsEmpty).Traverse(app =>
               HostEvent.Of<Eto.Forms.NotificationEventArgs>(
                       h => app.NotificationActivated += h,
                       h => app.NotificationActivated -= h)
                   .Choose(args => parseGuid(args.UserData).Bind(byId.Find))
                   .Within(static panel => panel.Show(Panels.FloatPanelMode.Show), Delivery.Posted)).As()
           select unit;

    private static IO<Unit> RegisterPanel(HostView.Panel panel, Rhino.PlugIns.PlugIn plugIn, Option<IconResource> icon)
        => icon.Match(
            Some: art => art switch {
                IconResource.Embedded embedded => Register(panel, () => Panels.RegisterPanel(plugIn, panel.Identity, panel.Title.Local, embedded.Assembly, embedded.Id, panel.PanelKind)),
                IconResource.Host => Icons.DrawingIcon(art, IconSlot.PanelTab)
                    .Bind(drawn => Register(panel, () => Panels.RegisterPanel(plugIn, panel.Identity, panel.Title.Local, drawn, panel.PanelKind))),
            },
            None: () => Register(panel, () => Panels.RegisterPanel(plugIn, panel.Identity, panel.Title.Local, (System.Drawing.Icon?)null, panel.PanelKind)));

    // --- [REGISTRATION]

    internal static IO<Unit> Pages(PageDialog dialog, Option<RhinoDoc> document, ICollection<OptionsDialogPage> pages)
        => Loaded<HostView.Page>()
            .Bind(listed => listed.Filter(page => page.Kind == dialog).MapM(page => Page(page, new RowScope(page.Identity, document, new CommitMode.Immediate()))))
            .Bind(built => IO.lift(() => built.Somes().Iter(pages.Add)));

    internal static IO<Option<OptionsDialogPage>> Page(HostView.Page page, RowScope scope)
        => page.Presentation.Platforms.IsCurrent
            ? Condition.Applies(page.Visible, scope).Bind(shown => shown ? BuiltPage(page, scope) : IO.pure(Option<OptionsDialogPage>.None))
            : IO.pure(Option<OptionsDialogPage>.None);

    private static IO<Option<OptionsDialogPage>> BuiltPage(HostView.Page page, RowScope scope)
        => from children in page.SubPages.MapM(sub => Page(sub, scope with { Identity = sub.Identity }))
           from built in IO.lift(() => new DefinedOptionsPage(page, scope.Document))
           from added in IO.lift(() => built.Children.AddRange(children.Somes()))
           select Some<OptionsDialogPage>(built);

    internal static IO<Unit> ObjectPages(ObjectPropertiesPageCollection collection)
        => Loaded<HostView.PropertiesPage>().Bind(listed => IO.lift(() => listed.Iter(page => collection.Add(new DefinedPropertiesPage(page)))));

    internal static IO<Unit> Sections(Seq<HostView.Section> sections, ICollection<ICollapsibleSection> into)
        => IO.lift(() => sections.Filter(static section => section.Presentation.Platforms.IsCurrent).Iter(section => into.Add(new DefinedSection(section, held =>
            SectionModels.Read(held, Provider.RhinoSettings, static settings =>
                    IO.lift(() => Conversions.Required(Optional(settings.ActiveView()).Map(static view => view.Document))))
                .Bind(document => HostedView.Opened(section, new RowScope(section.Identity, Some(document), new CommitMode.Immediate())))))));

    internal static IO<Unit> RenderTabs(RenderTabs tabs)
        => Loaded<HostView.Tab>().Bind(listed => Register(listed, (tab, plugIn) =>
            from icon in tab.Presentation.Icon.Traverse(static art => Icons.DrawingIcon(art, IconSlot.RenderTab)).As()
            from engine in IO.lift(tab.Scope.TabEngineId)
            from registered in Register(tab, () => tabs.RegisterTab(plugIn, tab.Identity, engine, tab.Title.Local, icon.ValueUnsafe()))
            select registered));

    internal static IO<Unit> RenderPanes(RenderPanels panes)
        => Loaded<HostView.Pane>().Bind(listed => Register(listed, (pane, plugIn) => IO.lift(pane.Scope.TabEngineId).Bind(engine => Register(pane, () => panes.RegisterPanel(
            plugIn, RenderPanelType.RenderWindow, pane.Identity, engine, pane.Title.Local, pane.Scope.AlwaysShow, pane.InitialShow, pane.Position)))));

    private static IO<Unit> Register<T>(Seq<T> views, Func<T, Rhino.PlugIns.PlugIn, IO<Unit>> register) where T : HostView
        => when(!views.IsEmpty, IO.lift(static () => Session.PlugIn)
            .Bind(plugIn => Calls.Each(views.Map(view => register(view, plugIn)))).Map(static _ => unit)).As().OnMainThread;

    private static IO<Unit> Register(HostView view, Action register)
        => IO.lift(register).MapFail(error => error.HasException<ArgumentException>()
            ? Fault.Of(RhinoReason.Unsupported, view.Identity, inner: error)
            : error);
}
