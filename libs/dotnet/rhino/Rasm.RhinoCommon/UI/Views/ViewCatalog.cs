using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Views;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewCatalog(Seq<HostView> Rows) {
    public Option<string> Help { get; init; }

    private static readonly ConditionalWeakTable<HostSession, Ref<Option<Owned<ViewCatalog>>>> s_loaded = [];

    private static Ref<Option<Owned<ViewCatalog>>> Registration(HostSession session)
        => s_loaded.GetValue(session, static _ => Ref(Option<Owned<ViewCatalog>>.None));

    internal static Fin<ViewCatalog> Current
        => Session.Current.Bind(static session => Registration(session).Value.Map(static held => held.Value).ToFin(Fault.Of(RhinoReason.Unavailable, session.Assembly)));

    internal static Option<string> Topic(Option<string> declared)
        => (declared || Current.ToOption().Bind(static catalog => catalog.Help)).Filter(static topic => !string.IsNullOrWhiteSpace(topic));

    internal static IO<Unit> Load(ViewCatalog catalog)
        => IO.lift(static () => Session.Current).Bind(session => Scopes.Replace(Registration(session),
            from registered in unless(RhinoApp.IsRunningHeadless, catalog.Registered).As()
            select catalog)).Map(unit).Scoped().OnMainThread;

    public static IO<Unit> ResetMessageBoxes
        => Loaded<HostView.Dialog>().Bind(static dialogs => dialogs.Choose(static dialog => dialog.Suppression).IterM(static shows => shows.Write(value: true)));

    private Seq<T> Listed<T>() where T : HostView => toSeq(Rows.OfType<T>()).Filter(static view => view.Presentation.Platforms.IsCurrent).Strict();

    private static IO<Seq<T>> Loaded<T>() where T : HostView => IO.lift(static () => Current.Map(static catalog => catalog.Listed<T>()));

    private IO<Unit> Registered
        => from panels in IO.lift(() => Conversions.Unique(Listed<HostView.Panel>(), static panel => panel.Id))
           from fallback in iff(panels.Exists(static panel => panel.Presentation.Icon.IsNone),
               IO.lift(static () => Session.Assembly.Map(IconResource.PlugIn)), IO.pure(Option<IconResource>.None)).As()
           from registered in RegisterAll(panels, (panel, plugIn) => Placed(panel, panel.Presentation.Icon | fallback, plugIn))
           let byId = toHashMap(panels.Map(static panel => (panel.Id, panel)))
           from notifications in Optional(Application.Instance).Filter(_ => !byId.IsEmpty).Traverse(app =>
               HostEvent.Of<NotificationEventArgs>(h => app.NotificationActivated += h, h => app.NotificationActivated -= h)
                   .Choose(args => parseGuid(args.UserData).Bind(byId.Find))
                   .Within(static panel => panel.Host.Present(Panels.FloatPanelMode.Show), Delivery.Posted)).As()
           select unit;

    private static IO<Unit> Placed(HostView.Panel panel, Option<IconResource> icon, Rhino.PlugIns.PlugIn plugIn) {
        Type control = HostTypes.Identified<PanelControl>(panel.Id, panel.Identity.Name, panel);
        return icon.Match(
            Some: art => art switch {
                IconResource.Embedded embedded => Register(panel, () => Panels.RegisterPanel(plugIn, control, panel.Presentation.Text, embedded.Assembly, embedded.Id, panel.Kind)),
                IconResource.Host or IconResource.Inline => Icons.DrawingIcon(art, IconSlot.PanelTab)
                    .Bind(drawn => Register(panel, () => Panels.RegisterPanel(plugIn, control, panel.Presentation.Text, drawn, panel.Kind))),
            },
            None: () => Register(panel, () => Panels.RegisterPanel(plugIn, control, panel.Presentation.Text, icon: null, panelType: panel.Kind)));
    }

    internal static IO<Unit> Pages(OptionsDialogPage.PageType dialog, Option<RhinoDoc> document, ICollection<OptionsDialogPage> pages)
        => Loaded<HostView.Page>()
            .Bind(listed => listed.Filter(page => page.Kind == dialog).ChooseM(page => Page(page, new RowScope(page.Identity, document))))
            .Bind(built => IO.lift(() => built.Iter(pages.Add)));

    public static IO<Option<OptionsDialogPage>> Page(HostView.Page page, RowScope scope)
        => page.Presentation.Platforms.IsCurrent
            ? Condition.Applies(page.Visible, scope).Bind(shown => shown ? BuiltPage(page, scope) : IO.pure(Option<OptionsDialogPage>.None))
            : IO.pure(Option<OptionsDialogPage>.None);

    private static IO<Option<OptionsDialogPage>> BuiltPage(HostView.Page page, RowScope scope)
        => page.SubPages.ChooseM(sub => Page(sub, scope with { Identity = sub.Identity })).Map(children => {
            DefinedOptionsPage built = new(page, scope.Document);
            built.Children.AddRange(children);
            return Some<OptionsDialogPage>(built);
        });

    internal static IO<Unit> ObjectPages(ObjectPropertiesPageCollection collection)
        => Loaded<HostView.PropertiesPage>().Bind(listed => IO.lift(() => listed.Iter(page => collection.Add(new DefinedPropertiesPage(page)))));

    private static IO<Unit> RegisterAll<T>(Seq<T> views, Func<T, Rhino.PlugIns.PlugIn, IO<Unit>> register) where T : HostView
        => when(!views.IsEmpty, IO.lift(static () => Session.PlugIn)
            .Bind(plugIn => Calls.Each(views.Map(view => register(view, plugIn)))).Map(static _ => unit)).As().OnMainThread;

    private static IO<Unit> Register(HostView view, Action register)
        => IO.lift(register).MapFail(error => error.HasException<ArgumentException>()
            ? Fault.Of(RhinoReason.Unsupported, view.Identity, inner: error)
            : error);
}
