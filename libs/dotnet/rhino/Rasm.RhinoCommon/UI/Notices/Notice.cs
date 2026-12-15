using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.UI;
using static Rhino.Runtime.Notifications.NotificationCenter;

namespace Rasm.RhinoCommon.UI.Notices;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Notified(Option<Rhino.Runtime.Notifications.Notification> Posted) {
    public IO<Unit> Revise(Action<Rhino.Runtime.Notifications.Notification> write)
        => Posted.Traverse(raised => IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => write(raised)))).As().Map(static _ => unit);
}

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

    public sealed record Posted(Action<Rhino.Runtime.Notifications.Notification> Write) : Notice {
        public Option<IconResource> Icon { get; init; }
        public Option<HostView.Panel> Reveals { get; init; }
    }

    public sealed record TextWindow(LocalizeStringPair Title, string Text) : Notice;

    public sealed record Tray(Presentation Presentation, Seq<Seq<CommandItem<IO<Unit>>>> Groups, RowScope Scope) : Notice {
        public Option<CommandItem<IO<Unit>>.Run> Primary { get; init; }
    }

    // --- [SHOWING]

    public IO<Notified> Show()
        => this switch {
            Status { Text: var text } => use(IO.lift(() => StatusBar.SetMessagePane(LocalText.Of(text).Local)), static _ => IO.lift(StatusBar.ClearMessagePane)).Map(static _ => Quiet),
            Distance { Document: var doc, Of: var distance } => IO.lift(() => StatusBar.SetDistancePane(Quantities.As(distance, doc.ModelUnits))).Map(static _ => Quiet),
            Position { At: var at } => IO.lift(() => StatusBar.SetPointPane(at)).Map(static _ => Quiet),
            Number { Value: var value } => IO.lift(() => StatusBar.SetNumberPane(value)).Map(static _ => Quiet),
            Badge { Label: var label } => use(
                    IO.lift(() => Eto.Forms.Application.Instance.BadgeLabel = label).OnMainThread,
                    static _ => IO.lift(static () => Eto.Forms.Application.Instance.BadgeLabel = string.Empty).OnMainThread.Map(static _ => unit))
                .Map(static _ => Quiet),
            Toast toast => Toasted(toast).Map(static _ => Quiet),
            Posted posted => Raised(posted).Map(static raised => new Notified(Some(raised))),
            TextWindow { Title: var title, Text: var text } => StockDialog<Unit>.Attended >> IO.lift(() => Dialogs.ShowTextDialog(text, title.Local)).Map(static _ => Quiet),
            Tray tray => Trayed(tray).Map(static _ => Quiet),
        };

    private static Notified Quiet => new(None);

    private static IO<Seq<uint>> Toasted(Toast toast)
        => from rows in Viewports.Resolve(toast.Document, toast.Views)
           let local = LocalText.Of(toast.Text).Local
           from shown in IO.lift(() => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber)).Traverse(view => toast.TextHeight.Match(
                   Some: height => toast.At.Match(Some: at => FinSucc(view.ShowToast(local, height, at)), None: () => FinSucc(view.ShowToast(local, height))),
                   None: () => toast.At.Match(
                       Some: _ => FinFail<uint>(Fault.Of(RhinoReason.Unsupported, (nameof(toast.At), nameof(toast.TextHeight)))),
                       None: () => FinSucc(view.ShowToast(local))))).As())
           select shown;

    private static IO<Rhino.Runtime.Notifications.Notification> Raised(Posted posted)
        => from raised in use(
               from created in IO.lift(static () => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(static () => new Rhino.Runtime.Notifications.Notification([typeof(Notice).Assembly])))
               from written in IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => posted.Write(created)))
               from added in IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => Notifications.Add(created)))
               select created,
               static held => IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => Notifications.Remove(held))).Map(static _ => unit))
           from active in IO.lift(static () => Eto.Forms.Application.Instance.IsActive).OnMainThread
           from banner in unless(active, Bannered(raised, posted)).As()
           select raised;

    private static IO<Unit> Bannered(Rhino.Runtime.Notifications.Notification raised, Posted posted)
        => from image in posted.Icon.Traverse(static art => Icons.Frames(art, IconSlot.Banner)).As()
           from banner in use(() => new Eto.Forms.Notification {
               Title = raised.Title,
               Message = raised.Description,
               UserData = Conversions.Unset(posted.Reveals.Map(static panel => panel.Identity.GUID.ToString("D", CultureInfo.InvariantCulture))),
               ContentImage = image.ValueUnsafe(),
           })
           from shown in IO.lift(() => banner.Show())
           select unit;

    private static IO<Unit> Trayed(Tray tray)
        => from indicator in use(() => new Eto.Forms.TrayIndicator { Title = tray.Presentation.Text })
           from themed in tray.Presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.Small, None, frames => indicator.Image = frames)).As()
           from menu in MenuDialog.Menu(tray.Groups, tray.Scope)
           from assigned in IO.lift(() => indicator.Menu = menu)
           from activated in tray.Primary.Traverse(primary =>
               HostEvent.Of<EventArgs>(h => indicator.Activated += h, h => indicator.Activated -= h).Within(_ => primary.Action)).As()
           from shown in IO.lift(indicator.Show)
           select unit;
}
