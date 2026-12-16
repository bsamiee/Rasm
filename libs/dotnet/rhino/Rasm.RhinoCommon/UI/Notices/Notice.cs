using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Runtime.Notifications;
using Rhino.UI;
using static Rhino.Runtime.Notifications.NotificationCenter;

namespace Rasm.RhinoCommon.UI.Notices;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Notice {
    public sealed record Status(string Text) : Notice;

    public sealed record Distance(RhinoDoc Document, UnitsNet.Length Of) : Notice;

    public sealed record Position(Point3d At) : Notice;

    public sealed record Number(double Value) : Notice;

    public sealed record Badge(string Label) : Notice;

    public sealed record Toast(RhinoDoc Document, ViewportSet Views, string Text) : Notice {
        public Option<int> TextHeight { get; init; }
        public Option<System.Drawing.PointF> At { get; init; }
    }

    public sealed record Posted(Action<Notification> Write) : Notice {
        public Option<IconResource> Icon { get; init; }
        public Option<HostView.Panel> Reveals { get; init; }
    }

    public sealed record TextWindow(LocalizeStringPair Title, string Text) : Notice;

    public sealed record Tray(Presentation Presentation, Seq<Seq<CommandItem<IO<Unit>>>> Groups) : Notice {
        public Option<CommandItem<IO<Unit>>.Run> Primary { get; init; }
    }

    // --- [SHOWING]

    private static readonly Ref<Seq<IO<Unit>>> s_messages = Ref(Seq<IO<Unit>>());

    public IO<Option<Notification>> Show()
        => (this switch {
            Status { Text: var text } => Transient(Message(text)),
            Distance { Document: var doc, Of: var distance } => Transient(IO.lift(() => StatusBar.SetDistancePane(Quantities.As(distance, doc.ModelUnits)))),
            Position { At: var point } => Transient(IO.lift(() => StatusBar.SetPointPane(point))),
            Number { Value: var value } => Transient(IO.lift(() => StatusBar.SetNumberPane(value))),
            Badge { Label: var label } => Transient(Scopes.Acquired(IO.lift(() => {
                Eto.Forms.Application application = Eto.Forms.Application.Instance;
                string? prior = application.BadgeLabel;
                application.BadgeLabel = label;
                return (application, prior);
            }), static held => IO.lift(() => ignore(held.application.BadgeLabel = held.prior)).OnMainThread).Map(unit)),
            Toast toast => Transient(Toasted(toast)),
            Posted posted => Raised(posted).Map(static raised => Some(raised)),
            TextWindow { Title: var title, Text: var text } => Transient(StockDialog.Attended >> IO.lift(() => Dialogs.ShowTextDialog(text, title.Local))),
            Tray tray => Transient(Trayed(tray)),
        }).OnMainThread;

    public static IO<Unit> Revise(Notification notification, Action<Notification> write)
        => IO.lift(() => Notification.ExecuteAssemblyProtectedCode(() => write(notification))).OnMainThread;

    private static IO<Option<Notification>> Transient(IO<Unit> show) => show.Map(static _ => Option<Notification>.None);

    private static IO<Unit> Message(string text) {
        IO<Unit> write = IO.lift(() => StatusBar.SetMessagePane(LocalText.Of(text).Local));
        return Scopes.Acquired(s_messages.SwapIO(held => write.Cons(held)), _ =>
                   s_messages.SwapIO(held => held.Filter(message => !ReferenceEquals(message, write)))
                       .Bind(static held => held.Head.IfNone(() => IO.lift(StatusBar.ClearMessagePane)))
                       .OnMainThread)
               .Bind(_ => write);
    }

    private static IO<Unit> Toasted(Toast toast)
        => from valid in IO.lift(() => Fault.Unless(toast.At.IsNone || toast.TextHeight.IsSome, RhinoReason.Unsupported, (toast.At, toast.TextHeight)))
           from rows in Viewports.Resolve(toast.Document, toast.Views)
           let text = LocalText.Of(toast.Text).Local
           from shown in IO.lift(() => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Traverse(view => toast.TextHeight.Match(
               Some: height => toast.At.Match<Fin<uint>>(Some: at => view.ShowToast(text, height, at), None: () => view.ShowToast(text, height)),
               None: () => view.ShowToast(text))).As())
           select unit;

    private static IO<Notification> Raised(Posted posted)
        => from raised in Scopes.Acquired(IO.lift(() => Notification.ExecuteAssemblyProtectedCode(() => {
               Notification notice = new([typeof(Notice).Assembly]);
               posted.Write(notice);
               Notifications.Add(notice);
               return notice;
           })), held => Revise(held, static notice => Notifications.Remove(notice)))
           from banner in unless(Eto.Forms.Application.Instance.IsActive, Bannered(raised, posted)).As()
           select raised;

    private static IO<Unit> Bannered(Notification raised, Posted posted)
        => from image in posted.Icon.Traverse(static icon => Icons.Frames(icon, IconSlot.Banner)).As()
           from banner in use(() => new Eto.Forms.Notification {
               Title = raised.Title,
               Message = (Conversions.Present(raised.Description) | Optional(raised.Message)).ValueUnsafe(),
               UserData = Conversions.Unset(posted.Reveals.Map(static panel => panel.Identity.GUID.ToString("D", CultureInfo.InvariantCulture))),
               ContentImage = image.ValueUnsafe(),
           }, static notice => IO.lift(notice.Dispose).OnMainThread)
           from shown in IO.lift(() => banner.Show())
           select unit;

    private static IO<Unit> Trayed(Tray tray)
        => from indicator in use(() => new Eto.Forms.TrayIndicator { Title = tray.Presentation.Text }, static tray => IO.lift(tray.Dispose).OnMainThread)
           from themed in tray.Presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.Small, None, frames => indicator.Image = frames)).As()
           from menu in MenuDialog.Menu(tray.Groups)
           from assigned in IO.lift(() => indicator.Menu = menu)
           from activated in tray.Primary.Filter(static primary => primary.Presentation.Platforms.IsCurrent).Traverse(primary =>
               HostEvent.Of<EventArgs>(h => indicator.Activated += h, h => indicator.Activated -= h)
                   .Within(_ => primary.Read(Optional(RhinoDoc.ActiveDoc)).Bind(state => when(state.Enabled, primary.Action).As()), Delivery.Started)).As()
           from shown in IO.lift(indicator.Show)
           select unit;
}
