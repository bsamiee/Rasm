using System.Globalization;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.UI;
using static Rhino.Runtime.Notifications.Notification;
using static Rhino.Runtime.Notifications.NotificationCenter;

namespace Rasm.RhinoCommon.UI.Notices;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Notice {
    private static readonly Preference<IO<Unit>> s_messages = Display(IO.lift(StatusBar.ClearMessagePane));
    private static readonly Preference<Option<string>> s_badges = Preference.Of(IO.lift(static () => Optional(Application.Instance.BadgeLabel)),
        static value => IO.lift(() => { Application.Instance.BadgeLabel = value.ValueUnsafe(); }));

    public static IO<Unit> Tell(string text) => IO.lift(() => RhinoApp.WriteLine(LocalText.Of(text).Local)).OnMainThread;

    // --- [STATUS_BAR]

    public static IO<Unit> Status(string text) => s_messages.Held(IO.lift(() => StatusBar.SetMessagePane(LocalText.Of(text).Local))).OnMainThread;

    public static IO<Unit> Distance(RhinoDoc doc, UnitsNet.Length distance) => IO.lift(() => StatusBar.SetDistancePane(Quantities.As(distance, doc.ModelUnits))).OnMainThread;

    public static IO<Unit> Position(Point3d point) => IO.lift(() => StatusBar.SetPointPane(point)).OnMainThread;

    public static IO<Unit> Number(double value) => IO.lift(() => StatusBar.SetNumberPane(value)).OnMainThread;

    internal static Preference<IO<Unit>> Display(IO<Unit> clear) {
        Atom<IO<Unit>> active = Atom(clear);
        return Preference.Of(active.ValueIO, next => active.SwapIO(_ => next).Map(unit) >> next);
    }

    // --- [VIEWPORTS]

    public static IO<Unit> Toast(
        RhinoDoc doc, string text, Option<ViewportSet> views = default, Option<int> height = default, Option<System.Drawing.PointF> at = default)
        => (from valid in IO.lift(() => Fault.Unless(at.IsNone || height.IsSome, RhinoReason.Unsupported, (at, height)))
            from rows in Viewports.Resolve(doc, views.IfNone(static () => new ViewportTarget.Active()))
            let said = LocalText.Of(text).Local
            from shown in IO.lift(() => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Traverse(view => height.Match(
                Some: tall => at.Match<Fin<uint>>(Some: place => view.ShowToast(said, tall, place), None: () => view.ShowToast(said, tall)),
                None: () => view.ShowToast(said))).As())
            select unit).OnMainThread;

    // --- [NOTIFICATIONS]

    public static IO<Rhino.Runtime.Notifications.Notification> Post(
        Action<Rhino.Runtime.Notifications.Notification> write, Option<IconResource> icon = default, Option<HostView.Panel> reveals = default)
        => Scopes.Owned(
            from raised in Scopes.Acquired(IO.lift(() => ExecuteAssemblyProtectedCode(() => {
                Rhino.Runtime.Notifications.Notification notice = new([typeof(Notice).Assembly]);
                write(notice);
                Notifications.Add(notice);
                return notice;
            })), static held => Revise(held, static notice => Notifications.Remove(notice)))
            from banner in unless(Application.Instance.IsActive, Bannered(raised, icon, reveals)).As()
            select raised).Map(static raised => raised.Value).OnMainThread;

    public static IO<Unit> Revise(Rhino.Runtime.Notifications.Notification notification, Action<Rhino.Runtime.Notifications.Notification> write)
        => IO.lift(() => ExecuteAssemblyProtectedCode(() => write(notification))).OnMainThread;

    private static IO<Unit> Bannered(Rhino.Runtime.Notifications.Notification raised, Option<IconResource> icon, Option<HostView.Panel> reveals)
        => from image in icon.Traverse(static art => Icons.Frames(art, IconSlot.Banner)).As()
           from banner in Scopes.Acquired(IO.lift(() => new Notification {
               Title = raised.Title,
               Message = (Conversions.Present(raised.Description) | Optional(raised.Message)).ValueUnsafe(),
               UserData = Conversions.Unset(reveals.Map(static panel => panel.Identity.GUID.ToString("D", CultureInfo.InvariantCulture))),
               ContentImage = image.ValueUnsafe(),
           }), static notice => IO.lift(notice.Dispose).OnMainThread)
           from shown in IO.lift(() => banner.Show())
           select unit;

    // --- [DESKTOP]

    public static IO<Unit> Badge(string label) => s_badges.Held(Some(label)).OnMainThread;

    public static IO<Unit> Tray(CommandPresentation presentation, Seq<Seq<CommandItem<IO<Unit>>>> items, Option<CommandItem<IO<Unit>>.Run> primary = default)
        => Scopes.Owned(Trayed(presentation, items, primary)).Map(static _ => unit).OnMainThread;

    private static IO<Unit> Trayed(CommandPresentation presentation, Seq<Seq<CommandItem<IO<Unit>>>> items, Option<CommandItem<IO<Unit>>.Run> pressed)
        => from indicator in Scopes.Acquired(IO.lift(() => new TrayIndicator { Title = presentation.Text }), static held => IO.lift(held.Dispose).OnMainThread)
           from themed in presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.Small, None, frames => indicator.Image = frames)).As()
           let primary = pressed.Filter(static run => run.Presentation.Platforms.IsCurrent)
           let configured = new CommandMenu<IO<Unit>>(items, static (_, action) => action)
           let hasMenu = !configured.Entries.IsEmpty
           let inMenu = hasMenu && OperatingSystem.IsMacOS()
           let arranged = inMenu ? configured with { Groups = primary.Map<CommandItem<IO<Unit>>>(static run => run).ToSeq().Cons(items) } : configured
           from menu in Conversions.Present(hasMenu, arranged).Traverse(static menu => menu.Create).As()
           from assigned in menu.Match(
               Some: held => Scopes.Changed(() => indicator.Menu, next => indicator.Menu = next, held),
               None: static () => unitIO)
           from activated in primary.Filter(_ => !inMenu).Match(
               Some: run => HostEvent.Of<EventArgs>(h => indicator.Activated += h, h => indicator.Activated -= h)
                   .Within(_ => configured.Document.Bind(doc => when(Condition.Applies(run.Enabled, doc), run.Action).As()).OnMainThread, Delivery.Started),
               None: static () => unitIO)
           from shown in IO.lift(indicator.Show)
           select unit;
}
