using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ViewCatalog(PlugInDefinition Definition, Seq<HostView> Rows) {

    // --- [CATALOG]

    private static readonly Atom<Option<ViewCatalog>> s_loaded = Atom(Option<ViewCatalog>.None);

    internal static Fin<ViewCatalog> Current => s_loaded.Value.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(ViewCatalog)));

    internal static IO<Unit> Load(ViewCatalog catalog)
        => from identified in IO.lift(catalog.Rows.Traverse(static view => Conversions.Identified(view.Identity)).As())
           from published in s_loaded.SwapIO(_ => Some(catalog))
           from registered in unless(RhinoApp.IsRunningHeadless, Products.Each(Seq(
               catalog.Listed<HostView.Panel>().MapM(static panel => Registered(panel, plugIn =>
                   (panel.Presentation.Icon || IconResource.PlugIn(plugIn.Assembly)).Traverse(static icon => Icons.DrawingIcon(icon, IconSlot.PanelTab)).As()
                       .Bind(icon => IO.lift(() => Panels.RegisterPanel(plugIn, panel.Identity, panel.Title.Local, icon.ValueUnsafe(), panel.Kind.IfNone(PanelType.PerDoc)))))).Map(static _ => unit),
               when(catalog.Rows.Exists(static view => view is HostView.ContentSection),
                   HostEvent.Of<AddCustomUISectionsEventArgs>(static h => AddCustomUISections.OnAddCustomUISections += h, static h => AddCustomUISections.OnAddCustomUISections -= h)
                       .Within(static args => Loaded<HostView.ContentSection>().Bind(sections => IO.lift(() => sections.Iter(section => args.ExpandableContentUI.AddSection(new DefinedContentSection(section))))))).As(),
               when(catalog.Rows.Exists(static view => view is HostView.Panel),
                   HostEvent.Of<Eto.Forms.NotificationEventArgs>(static h => Eto.Forms.Application.Instance.NotificationActivated += h, static h => Eto.Forms.Application.Instance.NotificationActivated -= h)
                       .Choose(static args => parseGuid(args.UserData))
                       .Within(static id => Loaded<HostView.Panel>().Bind(panels =>
                           panels.Find(panel => panel.Identity.GUID == id).Traverse(static panel => HostPanel.Show(panel, Panels.FloatPanelMode.Show)).As().Map(static _ => unit)))).As()))
               .Map(static _ => unit))
               .As()
               .Scoped()
           select unit;

    public static IO<Unit> ResetMessageBoxes
        => Loaded<HostView.Dialog>().Bind(static dialogs => dialogs.Choose(static dialog => dialog.Suppression).MapM(static shows => shows.Write(value: true))).Map(static _ => unit);

    internal Seq<TCase> Listed<TCase>() where TCase : HostView => toSeq(Rows.OfType<TCase>());

    private static IO<Seq<TCase>> Loaded<TCase>() where TCase : HostView => IO.lift(static () => Current.Map(static catalog => catalog.Listed<TCase>()));

    // --- [REGISTRATION]

    internal static IO<Unit> Pages(PageDialog dialog, Option<RhinoDoc> document, ICollection<OptionsDialogPage> pages)
        => Loaded<HostView.Page>()
            .Bind(listed => listed.Filter(page => page.Kind == dialog).MapM(page => Page(page, new RowScope(page.Identity, document, new CommitMode.Immediate()))))
            .Bind(built => IO.lift(() => built.Somes().Iter(pages.Add)));

    internal static IO<Option<OptionsDialogPage>> Page(HostView.Page page, RowScope scope)
        => RowRule.Applies(page.Visible, scope).Bind(shown => iff(shown,
            from built in IO.lift(() => new DefinedOptionsPage(page, scope.Document))
            from children in page.SubPages.MapM(sub => Page(sub, scope with { Identity = sub.Identity }))
            from added in IO.lift(() => built.Children.AddRange(children.Somes()))
            select Some<OptionsDialogPage>(built),
            IO.pure(Option<OptionsDialogPage>.None)).As());

    internal static IO<Unit> ObjectPages(ObjectPropertiesPageCollection collection)
        => Loaded<HostView.PropertiesPage>().Bind(listed => IO.lift(() => listed.Iter(page => collection.Add(new DefinedPropertiesPage(page)))));

    internal static IO<Unit> Sections(Seq<HostView.Section> sections, ICollection<ICollapsibleSection> into)
        => IO.lift(() => sections.Iter(section => into.Add(new DefinedSection(section, held =>
            SectionModels.Read(held, Provider.RhinoSettings, static settings => IO.lift(() => Conversions.Required(Optional(settings.ActiveView()).Map(static view => view.Document))))
                .Bind(document => HostedView.Opened(section, new RowScope(section.Identity, Some(document), new CommitMode.Immediate())))))));

    internal static IO<Unit> RenderTabs(RenderTabs tabs)
        => Loaded<HostView.Tab>()
            .Bind(listed => listed.MapM(tab => Registered(tab, plugIn =>
                tab.Presentation.Icon.Traverse(static art => Icons.DrawingIcon(art, IconSlot.RenderTab)).As()
                    .Bind(icon => IO.lift(() => tabs.RegisterTab(plugIn, tab.Identity, tab.Scope.TabEngineId(), tab.Title.Local, icon.ValueUnsafe()))))))
            .Map(static _ => unit);

    internal static IO<Unit> RenderPanes(RenderPanels panes)
        => Loaded<HostView.Pane>()
            .Bind(listed => listed.MapM(pane => Registered(pane, plugIn => IO.lift(() => panes.RegisterPanel(
                plugIn, RenderPanelType.RenderWindow, pane.Identity, pane.Scope.TabEngineId(), pane.Title.Local, pane.Scope.AlwaysShow, pane.InitialShow, pane.Position)))))
            .Map(static _ => unit);

    private static IO<Unit> Registered(HostView view, Func<Rhino.PlugIns.PlugIn, IO<Unit>> register)
        => IO.lift(static () => Session.PlugIn)
            .Bind(register)
            .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unsupported, view.Identity, inner: error) : error);
}
