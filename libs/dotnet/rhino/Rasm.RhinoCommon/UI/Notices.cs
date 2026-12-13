using System.Globalization;
using Eto.Forms;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.UI;
using UnitsNet;
using static Rhino.Runtime.Notifications.NotificationCenter;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Progress {
    public long Done { get; }
    public long Total { get; }

    public double Fraction => (double)Done / Total;

    public (int Value, int MaxValue) Positions
        => Total <= int.MaxValue ? ((int)Done, (int)Total) : ((int)((decimal)Done * int.MaxValue / Total), int.MaxValue);

    public static Option<Progress> Of(long done, long total) => total > 0 && done >= 0 && done <= total ? Some(new Progress(done, total)) : None;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Loading<T> where T : notnull {
    public Option<T> Held => Switch(pending: static _ => Option<T>.None, ready: static ready => Some(ready.Value), failed: static _ => Option<T>.None);

    public sealed record Pending(Option<Progress> Work) : Loading<T> {
        public Option<string> Stage { get; init; }
    }

    public sealed record Ready(T Value) : Loading<T>;

    public sealed record Failed(Error Error) : Loading<T>;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class WorkProgress<T>(Atom<Loading<T>> work, long total) : IProgress<int>, IProgress<(int Done, string Stage)> where T : notnull {
    public void Report(int value) => work.Swap(_ => new Loading<T>.Pending(Progress.Of(value, total)));

    public void Report((int Done, string Stage) value) => work.Swap(_ => new Loading<T>.Pending(Progress.Of(value.Done, total)) { Stage = Some(value.Stage) });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Notices {

    // --- [PROGRESS]

    public static IO<T> Paced<T>(RhinoDoc doc, string label, int total, Func<WorkProgress<T>, IO<T>> work) where T : notnull
        => (from reading in atomIO<Loading<T>>(new Loading<T>.Pending(None))
            from metered in Metered(doc, label, total, reading).OnUiThread()
            from taskbar in use(reading.ValueIO.Bind(DisplayProgress), static _ => IO.lift(static () => Taskbar.SetProgress(TaskbarProgressState.None, 0f)).OnUiThread())
            from progress in Subscriptions.Changed(reading).Attach(DisplayProgress).OnUiThread()
            from forked in use(work(new WorkProgress<T>(reading, total)).Fork(), static fork => fork.Cancel)
            from escaped in Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.EscapeKeyPressed += h, static h => RhinoApp.EscapeKeyPressed -= h, static handler => handler.Invoke).Attach(_ => forked.Cancel).OnUiThread()
            from value in forked.Await
            select value).Bracket();

    private static IO<Unit> Metered<T>(RhinoDoc doc, string label, int total, Atom<Loading<T>> reading) where T : notnull
        => from serial in IO.lift(() => doc.RuntimeSerialNumber)
           from shown in IO.lift(Fin<Unit> () => StatusBar.ShowProgressMeter(serial, 0, total, LocalText.Of(label).Local, embedLabel: true, showPercentComplete: true) switch {
               1 => unit,
               -1 => Fault.Of(RhinoReason.Taken, label),
               var answer => Fault.Of(RhinoReason.Declined, (label, answer)),
           })
           from hidden in Products.Released(IO.lift(() => StatusBar.HideProgressMeter(serial)).OnUiThread())
           from moved in Subscriptions.Changed(reading).Choose(static work => Optional(work as Loading<T>.Pending)).Attach(pending => IO.lift(() => ignore(StatusBar.UpdateProgressMeter(
               serial, LocalText.Of(pending.Stage.IfNone(label)).Local, pending.Work.Map(static progress => progress.Positions.Value).IfNone(RhinoMath.UnsetIntIndex), absolute: true))).OnUiThread())
           select unit;

    private static IO<Unit> DisplayProgress<T>(Loading<T> work) where T : notnull
        => work.Switch(
            pending: static pending => pending.Work.Match(
                Some: static progress => (State: TaskbarProgressState.Progress, Progress: (float)progress.Fraction),
                None: static () => (State: TaskbarProgressState.Indeterminate, Progress: 0f)),
            ready: static _ => (State: TaskbarProgressState.None, Progress: 0f),
            failed: static _ => (State: TaskbarProgressState.Error, Progress: 0f)) switch {
                var shown => IO.lift(() => Taskbar.SetProgress(shown.State, shown.Progress)).OnUiThread(),
            };

    // --- [PANES]

    public static IO<Unit> Message(string text)
        => use(IO.lift(() => StatusBar.SetMessagePane(LocalText.Of(text).Local)), static _ => IO.lift(StatusBar.ClearMessagePane)).Map(unit);

    public static IO<Unit> Distance(RhinoDoc doc, UnitsNet.Length distance)
        => IO.lift(() => StatusBar.SetDistancePane(Quantities.As(distance, doc.ModelUnits)));

    public static IO<Unit> Badge(string label)
        => use(IO.lift(() => { Application.Instance.BadgeLabel = label; }), static _ => IO.lift(static () => { Application.Instance.BadgeLabel = ""; }).OnUiThread()).OnUiThread().Map(unit);

    // --- [TOASTS]

    public static IO<Seq<uint>> Toast(RhinoDoc doc, ViewportSet views, string message, Option<int> textHeight = default)
        => Viewports.Resolve(doc, views)
            .Bind(rows => IO.lift(() => LocalText.Of(message).Local switch {
                var local => toSeq(rows.Map(static row => row.View).DistinctBy(static view => view.RuntimeSerialNumber))
                    .Map(view => textHeight.Match(Some: height => view.ShowToast(local, height), None: () => view.ShowToast(local)))
                    .Strict(),
            }))
            .Bracket();

    // --- [NOTICES]

    public static IO<Rhino.Runtime.Notifications.Notification> Post(Action<Rhino.Runtime.Notifications.Notification> write, Option<IconResource> icon = default, Option<View.Panel> reveal = default)
        => from raised in use(
            IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => {
                Rhino.Runtime.Notifications.Notification created = new([typeof(Notices).Assembly]);
                write(created);
                Notifications.Add(created);
                return created;
            })),
            static held => IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => Notifications.Remove(held))).Map(unit))
           from banner in IO.lift(static () => Application.Instance.IsActive).Bind(active => unless(active, Banner(raised, icon, reveal)).As())
           select raised;

    public static IO<Unit> Revise(Rhino.Runtime.Notifications.Notification raised, Action<Rhino.Runtime.Notifications.Notification> write)
        => IO.lift(() => Rhino.Runtime.Notifications.Notification.ExecuteAssemblyProtectedCode(() => write(raised)));

    private static IO<Unit> Banner(Rhino.Runtime.Notifications.Notification raised, Option<IconResource> icon, Option<View.Panel> reveal)
        => icon.Traverse(static art => Icons.Frames(art, IconSlot.Banner)).As().Bind(image => use(static () => new Eto.Forms.Notification()).Bind(banner => IO.lift(() => {
            (banner.Title, banner.Message, banner.UserData) = (raised.Title, raised.Description, Conversions.Unset(reveal.Map(static panel => panel.Identity.GUID.ToString("D", CultureInfo.InvariantCulture))));
            banner.ContentImage = image.ValueUnsafe();
            banner.Show();
        })).Bracket());

    // --- [TRAY]

    public static IO<Unit> Tray(Command<Invoke>.Menu menu, RowScope scope)
        => from tray in use(() => new TrayIndicator { Title = menu.Appearance.Text })
           from themed in menu.Appearance.Icon.Traverse(icon => Icons.Themed(icon, IconSlot.Small, None, frames => tray.Image = frames)).As()
           from popup in CommandRows.Menu(menu.Groups, scope)
           from assigned in IO.lift(() => { tray.Menu = popup; })
           from activated in menu.Primary.Traverse(primary => CommandRows.Press(primary, scope).Bind(press =>
               Subscriptions.On<EventArgs>(h => tray.Activated += h, h => tray.Activated -= h).Attach(_ => press))).As()
           from shown in IO.lift(tray.Show)
           select unit;
}
