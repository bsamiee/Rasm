using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rhino;
using Rhino.UI;
using Rhino.UI.Forms;

namespace Rasm.RhinoCommon.UI.Views;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedWindow(HostView.Window view, RhinoDoc document) : Eto.Forms.Form(view.Handler()) {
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
               ClientSize = Eto.Drawing.Size.Ceiling(mounted.Content.GetPreferredSize());
               view.Configure.Iter(configure => configure(this));
               Location = Eto.Drawing.Point.Round((Eto.Drawing.PointF)main.Bounds.Center - (Eto.Drawing.SizeF)Size / 2f);
               this.LocalizeAndRestore(view.Identity);
           })
           from icon in view.Presentation.Drawn.Traverse(art => Icons.Themed(art, IconSlot.Small, Some<Eto.Forms.Control>(this), frames => Icon = frames)).As()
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
            from held in IO.lift(static () => new Settlements())
            let mode = dialog.Commit(held)
            from presented in Commanded(
                 Some(doc),
                 HostedView.Opened(dialog, new RowScope(dialog.Identity, Some(doc), mode)),
                 content => new CommandDialog {
                     Title = dialog.Title.Local,
                     Content = content,
                     SavePosition = false,
                     Buttons = mode switch {
                         CommitMode.Deferred or CommitMode.Revertible => CommandDialog.ShowButtons.OKCancel,
                         CommitMode.Immediate or CommitMode.Targets or CommitMode.Contents => CommandDialog.ShowButtons.Close,
                     },
                     ShowHelpButton = HelpTopic.Of(dialog.Help).IsSome,
                 },
                 shown =>
                     from configured in IO.lift(() => {
                         box.Iter(checkbox => shown.ButtonOptions = checkbox);
                         dialog.Configure.Iter(configure => configure(shown));
                         shown.LocalizeAndRestore(dialog.Identity);
                     })
                     from help in HelpTopic.Of(dialog.Help)
                         .Traverse(topic => HostEvent.Of<EventArgs>(h => shown.HelpButtonClick += h, h => shown.HelpButtonClick -= h).Within(_ => topic.Show))
                         .As()
                     select unit,
                 dialog.Redraw.Match(
                     Some: redraw => Commits.Commit(doc, dialog.Title.Local, held.Accept, redraw).Map(static _ => unit),
                     None: () => held.Accept),
                 held.Discard)
            select presented).OnMainThread;

    internal static IO<Unit> Commanded(
        Option<RhinoDoc> owner, IO<Mounted> mounting, Func<Eto.Forms.Control, CommandDialog> made, Func<CommandDialog, IO<Unit>> attached, IO<Unit> applied, IO<Unit> reverted)
        => (from attended in StockDialog.Attended
            from mounted in mounting
            from shown in use(() => made(mounted.Content))
            from styled in IO.lift(shown.UseRhinoStyle)
            from attach in attached(shown)
            from listened in mounted.Listen
            from ended in IO.lift(() => owner.Match(
                    Some: doc => shown.ShowSemiModal(doc, StockDialog.Parent(owner)),
                    None: () => shown.ShowModal(StockDialog.Parent(owner))).ToFin(shown.Title))
            from done in applied
            select unit)
            .Catch(error => IO.fail<Unit>(error).Ensuring(reverted))
            .As()
            .OnMainThread.Bracket();

    // --- [POPOVERS]

    internal static IO<Unit> Popped(HostView.Popover popover, Eto.Forms.Control owner, Option<Eto.Drawing.RectangleF> frame, Option<RhinoDoc> document = default)
        => (from attended in StockDialog.Attended
            from owned in Scopes.Owned(
                from doc in IO.lift(() => document || Optional(owner.ParentWindow as Eto.Forms.Form).Bind(static form => Optional(form.GetRhinoDoc())))
                from mounted in HostedView.Opened(popover, new RowScope(popover.Identity, doc, new CommitMode.Immediate()))
                from made in use(() => new Eto.Forms.Popover { Content = mounted.Content, Behavior = popover.Behavior })
                from styled in IO.lift(mounted.Content.UseRhinoStyle)
                from listened in mounted.Listen
                select made)
            from shown in (
                from closed in HostEvent.Of<EventArgs>(h => owned.Value.Closed += h, h => owned.Value.Closed -= h).Within(_ => owned.Release).Scoped(owned.Scope)
                from opened in IO.lift(() => owned.Value.Show(owner, frame.ToNullable(), popover.Position))
                select unit).Catch(error => IO.fail<Unit>(error).Ensuring(owned.Release))
            select unit).OnMainThread.Scoped();
}
