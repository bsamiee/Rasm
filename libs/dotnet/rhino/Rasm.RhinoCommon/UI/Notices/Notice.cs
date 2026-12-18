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
using Rasm.Traversals;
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

    private static readonly Writers s_messages = new(IO.lift(StatusBar.ClearMessagePane));

    public IO<Option<Notification>> Show()
        => (this switch {
            Status { Text: var text } => Transient(s_messages.Held(IO.lift(() => StatusBar.SetMessagePane(LocalText.Of(text).Local)))),
            Distance { Document: var doc, Of: var distance } => Transient(IO.lift(() => StatusBar.SetDistancePane(Quantities.As(distance, doc.ModelUnits)))),
            Position { At: var point } => Transient(IO.lift(() => StatusBar.SetPointPane(point))),
            Number { Value: var value } => Transient(IO.lift(() => StatusBar.SetNumberPane(value))),
            Badge { Label: var label } => Transient(Scopes.Changed(static () => Eto.Forms.Application.Instance.BadgeLabel,
                static next => Eto.Forms.Application.Instance.BadgeLabel = next, label)),
            Toast toast => Transient(Toasted(toast)),
            Posted posted => Raised(posted).Map(static raised => Some(raised)),
            TextWindow { Title: var title, Text: var text } => Transient(StockDialog.Attended >> IO.lift(() => Dialogs.ShowTextDialog(text, title.Local))),
            Tray tray => Transient(Trayed(tray)),
        }).OnMainThread;

    public static IO<Unit> Revise(Notification notification, Action<Notification> write) => IO.lift(() => Notification.ExecuteAssemblyProtectedCode(() => write(notification))).OnMainThread;

    private static IO<Option<Notification>> Transient(IO<Unit> show) => show.Map(static _ => Option<Notification>.None);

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
           from banner in Scopes.Acquired(IO.lift(() => new Eto.Forms.Notification {
               Title = raised.Title,
               Message = (Conversions.Present(raised.Description) | Optional(raised.Message)).ValueUnsafe(),
               UserData = Conversions.Unset(posted.Reveals.Map(static panel => panel.Identity.GUID.ToString("D", CultureInfo.InvariantCulture))),
               ContentImage = image.ValueUnsafe(),
           }), static notice => IO.lift(notice.Dispose).OnMainThread)
           from shown in IO.lift(() => banner.Show())
           select unit;

    private static IO<Unit> Trayed(Tray tray)
        => from indicator in Scopes.Acquired(IO.lift(() => new Eto.Forms.TrayIndicator { Title = tray.Presentation.Text }), static tray => IO.lift(tray.Dispose).OnMainThread)
           from themed in tray.Presentation.Drawn.Traverse(icon => Icons.Themed(icon, IconSlot.Small, None, frames => indicator.Image = frames)).As()
           from menu in Menu(tray.Groups)
           from assigned in IO.lift(() => indicator.Menu = menu)
           from activated in tray.Primary.Filter(static primary => primary.Presentation.Platforms.IsCurrent).Traverse(primary =>
               HostEvent.Of<EventArgs>(h => indicator.Activated += h, h => indicator.Activated -= h)
                   .Within(_ => primary.Read(Optional(RhinoDoc.ActiveDoc)).Bind(state => when(state.Enabled, primary.Action).As()), Delivery.Started)).As()
           from shown in IO.lift(indicator.Show)
           select unit;

    // --- [TRAY_MENU]

    private static IO<Eto.Forms.ContextMenu> Menu(Seq<Seq<CommandItem<IO<Unit>>>> groups) => Items(groups, None).Bind(static items => use(() => new Eto.Forms.ContextMenu(items)));

    private static IO<Seq<Eto.Forms.MenuItem>> Items(Seq<Seq<CommandItem<IO<Unit>>>> groups, Option<Condition<Option<RhinoDoc>>> parent)
        => groups.Map(group => group.Filter(static item => item.Presentation.Platforms.IsCurrent))
            .Filter(static group => !group.IsEmpty)
            .MapM(group => group.MapM(item => Item(item, parent)))
            .Bind(static built => built.Map((group, index) => index is 0
                ? IO.pure(group)
                : use<Eto.Forms.MenuItem>(static () => new Eto.Forms.SeparatorMenuItem()).Map(separator => separator.Cons(group)))
                .MapM(identity).Map(static groups => groups.Flatten().Strict()));

    private static IO<Eto.Forms.MenuItem> Item(CommandItem<IO<Unit>> item, Option<Condition<Option<RhinoDoc>>> parent)
        => item switch {
            CommandItem<IO<Unit>>.Run run => Pressed(run.Within(parent)),
            CommandItem<IO<Unit>>.Choice choice => choice.Runs.Filter(static run => run.Presentation.Platforms.IsCurrent).MapM(run => Pressed(run.Within(parent)))
                .Bind(members => Nested(choice.Presentation, members)),
            CommandItem<IO<Unit>>.Menu menu => Items(menu.Groups, (from outer in parent from inner in menu.Enabled select outer & inner) | parent | menu.Enabled)
                .Bind(items => Nested(menu.Presentation, items)),
            CommandItem<IO<Unit>>.Link link => link.Runs.Find(static run => run.Presentation.Platforms.IsCurrent).Map(run => Pressed(run.Within(parent)))
                .IfNone(() => use(() => new Eto.Forms.ButtonMenuItem { Text = link.Presentation.Text, Enabled = false }).Map(static item => (Eto.Forms.MenuItem)item)),
        };

    private static IO<Eto.Forms.MenuItem> Nested(Presentation presentation, Seq<Eto.Forms.MenuItem> items)
        => from nested in use(() => new Eto.Forms.ButtonMenuItem { Text = presentation.Text })
           from added in IO.lift(() => nested.Items.AddRange(items))
           select (Eto.Forms.MenuItem)nested;

    private static IO<Eto.Forms.MenuItem> Pressed(CommandItem<IO<Unit>>.Run run)
        => from command in IO.lift(() => new Eto.Forms.Command((_, _) => ignore(Session.StartAsync(run.Action))))
           from made in run.Marked.IsSome
               ? use(() => new Eto.Forms.CheckMenuItem { Text = run.Presentation.Text, Command = command }).Map(static item => (Eto.Forms.MenuItem)item)
               : Button(run, command)
           let validate = IO.lift(static () => Optional(RhinoDoc.ActiveDoc)).Bind(run.Read).Bind(state => IO.lift(() => {
               command.Enabled = state.Enabled;
               Optional(made as Eto.Forms.CheckMenuItem).Iter(check => check.Checked = state.Marked.IfNone(noneValue: false));
           }))
           from first in validate
           from follows in HostEvent.Of<EventArgs>(h => made.Validate += h, h => made.Validate -= h).Within(_ => validate)
           select made;

    private static IO<Eto.Forms.MenuItem> Button(CommandItem<IO<Unit>>.Run run, Eto.Forms.Command command)
        => from image in run.Presentation.Drawn.Traverse(static icon => Icons.Frames(icon, IconSlot.Small)).As()
           from button in use(() => new Eto.Forms.ButtonMenuItem { Text = run.Presentation.Text, Image = image.ValueUnsafe(), Command = command })
           select (Eto.Forms.MenuItem)button;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Writers(IO<Unit> clear) {
    private readonly Atom<Seq<(object Holder, IO<Unit> Write)>> _held = Atom(Seq<(object Holder, IO<Unit> Write)>());

    internal IO<Unit> Held(IO<Unit> write)
        => Scopes.Acquired(IO.lift(static () => new object()).Bind(holder => _held.SwapIO(held => (holder, write).Cons(held)).Map(_ => holder)), holder =>
                _held.SwapIO(held => held.Filter(other => !ReferenceEquals(other.Holder, holder)).Strict())
                    .Bind(held => held.Head.Map(static top => top.Write).IfNone(clear))
                    .OnMainThread)
            .Bind(_ => write);

    internal bool Leads(IO<Unit> write) => _held.Value.Head.Exists(top => ReferenceEquals(top.Write, write));
}
