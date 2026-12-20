using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.UI;
using Rhino.UI.Forms;
using static Eto.Drawing.Point;

namespace Rasm.RhinoCommon.UI.Views;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedWindow(HostView.Window view, RhinoDoc document) : Form(view.Handler()) {
    private readonly HostFrame _frame = new(() => HostedView.Opened(view, new RowScope(view.Identity, Some(document), new CommitMode.Immediate())));

    private Type Identity { get; } = view.Identity;

    internal static IO<Unit> Present(HostView.Window view, RhinoDoc doc)
        => StockDialog.Attended >> IO.lift(() => toSeq(EtoExtensions.WindowsFromDocument<HostedWindow>(doc)).Find(open => open.Identity == view.Identity))
            .Bind(open => open.Match(
                Some: static found => IO.lift(found.BringToFront),
                None: () => Scopes.Transfer(() => new HostedWindow(view, doc), window => window.Opened(view, doc).Scoped(window._frame.Hosted.Scope))))
            .OnMainThread;

    private IO<Unit> Opened(HostView.Window view, RhinoDoc doc)
        => from mounted in _frame.Hosted.Mounting
           from main in Calls.Of(() => RhinoEtoApp.MainWindowForDocument(doc))
           from styled in IO.lift(() => {
               (Title, Content) = (view.Title.Local, _frame);
               this.UseRhinoStyle();
               ClientSize = Size.Ceiling(mounted.Content.GetPreferredSize());
               view.Configure.Iter(configure => configure(this));
               Location = Round((PointF)main.Bounds.Center - (SizeF)Size / 2f);
               this.LocalizeAndRestore(view.Identity);
           })
           from icon in view.Presentation.Drawn.Traverse(art => Icons.Themed(art, IconSlot.Small, Some<Control>(this), frames => Icon = frames)).As()
           from edges in HostedView.Loaded(this, _frame.Hosted.Showing(visible: true) >> Scopes.Released(_frame.Hosted.Showing(visible: false)))
           from shown in IO.lift(() => this.Show(doc))
           select unit;

    protected override void OnClosed(EventArgs e) {
        base.OnClosed(e);
        Dispose();
    }

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _frame).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Windows {

    // --- [DIALOGS]

    internal static IO<Unit> Asked(HostView.Dialog dialog, RhinoDoc doc)
        => StockDialog.Suppressing(dialog.Suppression, unit, box =>
            IO.lift(static () => new Settlements()).Bind(held => {
                CommitMode mode = dialog.Commit(held);
                CommandDialog.ShowButtons buttons = mode is CommitMode.Deferred or CommitMode.Revertible ? CommandDialog.ShowButtons.OKCancel : CommandDialog.ShowButtons.Close;
                IO<Unit> apply = dialog.Redraw.Match(
                    Some: redraw => Commits.Commit(doc, dialog.Title.Local, held.Accept, redraw).Map(unit),
                    None: () => held.Accept);
                return (StockDialog.Attended >> Commanded(Some(doc), dialog.Title.Local, HostedView.Opened(dialog, new RowScope(dialog.Identity, Some(doc), mode)),
                        box, buttons, shown => Configure(dialog, shown)) >> apply)
                    .Ensuring(outcome => outcome.IsFail ? held.Discard : unitIO);
            })).OnMainThread;

    private static IO<Unit> Configure(HostView.Dialog dialog, CommandDialog shown)
        => from help in IO.lift(() => HelpTopic.Of(dialog.Help))
           from configured in IO.lift(() => {
               shown.ShowHelpButton = help.IsSome;
               dialog.Configure.Iter(configure => configure(shown));
               shown.LocalizeAndRestore(dialog.Identity);
           })
           from requested in help.Traverse(topic => HostEvent.Of<EventArgs>(h => shown.HelpButtonClick += h, h => shown.HelpButtonClick -= h).Within(_ => topic.Show)).As()
           select unit;

    internal static IO<Unit> Commanded(Option<RhinoDoc> owner, string title, IO<Mounted> mounting, Option<CheckBox> box = default,
        CommandDialog.ShowButtons buttons = CommandDialog.ShowButtons.OKCancel, Func<CommandDialog, IO<Unit>>? configure = null)
        => from mounted in mounting
           from shown in use(() => new CommandDialog { Title = title, Content = mounted.Content, SavePosition = false, Buttons = buttons })
           from styled in IO.lift(() => {
               shown.UseRhinoStyle();
               box.Iter(checkbox => shown.ButtonOptions = checkbox);
           })
           from attached in configure?.Invoke(shown) ?? unitIO
           from listened in mounted.Listen
           from result in StockDialog.Presented(shown, owner)
           from accepted in IO.lift(result.ToFin(shown.Title))
           select unit;

    // --- [POPOVERS]

    internal static IO<Unit> Popped(HostView.Popover popover, Control owner, Option<RectangleF> frame, Option<RhinoDoc> document = default)
        => (StockDialog.Attended >> Scopes.Owned(
            from doc in IO.lift(() => document || Optional(owner.ParentWindow).Bind(static window => window is Form form ? Optional(form.GetRhinoDoc()) : None))
            from mounted in HostedView.Styled(HostedView.Opened(popover, new RowScope(popover.Identity, doc, new CommitMode.Immediate())))
            from made in use(() => new Popover { Content = mounted.Content, Behavior = popover.Behavior })
            from listened in mounted.Listen
            select made).Transferring(owned => (
                from closed in HostEvent.Of<EventArgs>(h => owned.Value.Closed += h, h => owned.Value.Closed -= h).Within(_ => owned.Release, Delivery.Posted)
                from opened in IO.lift(() => owned.Value.Show(owner, frame.ToNullable(), popover.Position))
                select unit).Scoped(owned.Scope), static owned => owned.Release)).OnMainThread.Scoped();
}
