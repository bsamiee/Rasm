using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.HostViews;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewCatalog(Seq<HostView> Rows) {
    private static readonly ConditionalWeakTable<HostSession, Ref<Option<Owned<ViewCatalog>>>> s_loaded = [];

    private static readonly ConcurrentDictionary<Guid, (HostSession Owner, HostView.Panel View)> s_panels = [];

    internal Option<string> Help { get; init; }

    internal static (HostSession Owner, HostView.Panel View) Panel(Guid id) => s_panels[id];

    internal static Fin<ViewCatalog> Current
        => Session.Current.Bind(static session => Registration(session).Value.Map(static held => held.Value).ToFin(Fault.Of(RhinoReason.Unavailable, session.Assembly)));

    internal static IO<Unit> ResetMessageBoxes
        => Loaded<HostView.Dialog>().Bind(static dialogs => dialogs.Choose(static dialog => dialog.Suppression).IterM(static shows => shows.Write(value: true)));

    private static Ref<Option<Owned<ViewCatalog>>> Registration(HostSession session)
        => s_loaded.GetValue(session, static _ => Ref(Option<Owned<ViewCatalog>>.None));

    internal static Option<string> Topic(Option<string> declared)
        => (declared || Current.ToOption().Bind(static catalog => catalog.Help)).Filter(static topic => !string.IsNullOrWhiteSpace(topic));

    internal static IO<Unit> Load(ViewCatalog catalog)
        => IO.lift(static () => Session.Current).Bind(session => Scopes.Replace(Registration(session),
            from registered in unless(RhinoApp.IsRunningHeadless, catalog.Registered(session)).As()
            select catalog)).Map(unit).Scoped().OnMainThread;

    private Seq<T> Listed<T>() where T : HostView => toSeq(Rows.OfType<T>()).Filter(static view => view.Presentation.Platforms.IsCurrent).Strict();

    private static IO<Seq<T>> Loaded<T>() where T : HostView => IO.lift(static () => Current.Map(static catalog => catalog.Listed<T>()));

    private IO<Unit> Registered(HostSession session)
        => from panels in IO.lift(() => Conversions.Unique(Listed<HostView.Panel>(), static panel => panel.Id))
           let fallback = panels.Exists(static panel => panel.Presentation.Icon.IsNone) ? IconResource.PlugIn(session.Assembly) : Option<IconResource>.None
           from registered in unless(panels.IsEmpty, IO.lift(session.PlugIn)
               .Bind(plugIn => Calls.Each(panels.Map(panel => Placed(panel, panel.Presentation.Icon | fallback, session, plugIn)))).Map(unit)).As()
           let byId = toHashMap(panels.Map(static panel => (panel.Id, panel)))
           from notifications in Optional(Application.Instance).Filter(_ => !byId.IsEmpty).Traverse(app =>
               HostEvent.Of<NotificationEventArgs>(h => app.NotificationActivated += h, h => app.NotificationActivated -= h)
                   .Choose(args => parseGuid(args.UserData).Bind(byId.Find))
                   .Within(static panel => panel.Host.Present(Rhino.UI.Panels.FloatPanelMode.Show), Delivery.Posted)).As()
           select unit;

    private static IO<Unit> Placed(HostView.Panel panel, Option<IconResource> icon, HostSession session, Rhino.PlugIns.PlugIn plugIn)
        => from id in IO.lift(() => panel.Id)
           from installed in Scopes.Acquired(
               IO.lift(() => Fault.Unless(s_panels.TryAdd(id, (session, panel)), RhinoReason.Taken, id)),
               held => IO.lift(() => ignore(s_panels.TryRemove(id, out _))))
           let control = HostTypes.Identified<PanelControl>(id, panel.Identity.Name, id)
           from registered in icon.Bind(static art => art is IconResource.Embedded embedded ? Some(embedded) : None).Match(
               Some: embedded => IO.lift(() => Rhino.UI.Panels.RegisterPanel(plugIn, control, panel.Presentation.Text, embedded.Assembly, embedded.Id, panel.Kind)),
               None: () => IO.lift(() => Rhino.UI.Panels.RegisterPanel(plugIn, control, panel.Presentation.Text, icon: null, panelType: panel.Kind)))
               .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unsupported, panel.Identity, inner: error) : error)
           from marked in icon.Filter(static art => art is not IconResource.Embedded).Map(art => HostPanel.Marked(control, art)).IfNone(unitIO)
           select unit;

    internal static IO<Unit> Pages(OptionsDialogPage.PageType dialog, Option<RhinoDoc> document, ICollection<OptionsDialogPage> pages)
        => Loaded<HostView.Page>()
            .Bind(listed => listed.Filter(page => page.Kind == dialog).ChooseM(page => page.Built(document)))
            .Bind(built => IO.lift(() => built.Iter(pages.Add)));

    internal static IO<Unit> ObjectPages(ObjectPropertiesPageCollection collection)
        => Loaded<HostView.PropertiesPage>().Bind(listed => IO.lift(() => listed.Iter(page => collection.Add(new DefinedPropertiesPage(page)))));
}
