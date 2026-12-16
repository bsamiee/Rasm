using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.UI;
using Rhino.UI.Forms;

namespace Rasm.RhinoCommon.UI.Views;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedWindow : Eto.Forms.Form {
    private readonly HostFrame _frame;

    private HostedWindow(HostView.Window view, RhinoDoc document) : base(view.Handler())
        => (View, _frame) = (view, new HostFrame(() => HostedView.Opened(view, new RowScope(view.Identity, Some(document), new CommitMode.Immediate()))));

    internal HostView.Window View { get; }

    internal static IO<Eto.Forms.Form> Shown(HostView.Window view, RhinoDoc doc)
        => IO.lift(() => toSeq(EtoExtensions.WindowsFromDocument<HostedWindow>(doc)).Find(open => open.View.Identity == view.Identity)).Bind(open => open.Match(
            Some: static found => IO.lift(found.BringToFront).Map(_ => (Eto.Forms.Form)found),
            None: () =>
                from window in IO.lift(() => new HostedWindow(view, doc))
                from prepared in Products.Transfer(() => window, held => held.Opened(doc).Scoped(held._frame.Hosted.Scope))
                from shown in IO.lift(() => window.Show(doc))
                select (Eto.Forms.Form)window));

    private IO<Unit> Opened(RhinoDoc doc)
        => from mounted in _frame.Hosted.Mounting
           from main in IO.lift(() => Conversions.Required(RhinoEtoApp.MainWindowForDocument(doc)))
           from icon in View.Presentation.Drawn.Traverse(art => Icons.Themed(art, IconSlot.Small, Some<Eto.Forms.Control>(this), frames => Icon = frames)).As()
           from placed in IO.lift(() => (Title, Content) = (View.Title.Local, _frame))
           from styled in IO.lift(this.UseRhinoStyle)
           from sized in IO.lift(() => ClientSize = Eto.Drawing.Size.Ceiling(mounted.Content.GetPreferredSize()))
           from configured in IO.lift(() => View.Configure.Iter(configure => configure(this)))
           from centered in IO.lift(() => Location = Eto.Drawing.Point.Round((Eto.Drawing.PointF)main.Bounds.Center - (Eto.Drawing.SizeF)Size / 2f))
           from restored in IO.lift(() => this.LocalizeAndRestore(View.Identity))
           from edges in HostedView.Loaded(this, use(_frame.Hosted.Showing(visible: true), _ => _frame.Hosted.Showing(visible: false)))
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

    internal static IO<Answer<Unit>> Asked(HostView.Dialog dialog, RhinoDoc doc)
        => dialog.Suppression.Match(
            Some: shows => StockDialog.Suppressing(shows, box => Presented(dialog, doc, Some(box))),
            None: () => Presented(dialog, doc, None).Map(static Answer<Unit> (_) => new Answer<Unit>.Given(unit)));

    private static IO<Unit> Presented(HostView.Dialog dialog, RhinoDoc doc, Option<Eto.Forms.CheckBox> box)
        => from applied in IO.lift(static () => Conduit.make<bool>())
           from presented in Commanded(
               Some(doc),
               HostedView.Opened(dialog, new RowScope(dialog.Identity, Some(doc), dialog.Cancelable ? new CommitMode.Deferred(applied.Source) : new CommitMode.Immediate())),
               content => new CommandDialog {
                   Title = dialog.Title.Local,
                   Content = content,
                   SavePosition = false,
                   Buttons = dialog.Cancelable ? CommandDialog.ShowButtons.OKCancel : CommandDialog.ShowButtons.Close,
                   ShowHelpButton = dialog.Help.IsSome,
               },
               shown =>
                   from options in IO.lift(() => box.Iter(held => shown.ButtonOptions = held))
                   from configured in IO.lift(() => dialog.Configure.Iter(configure => configure(shown)))
                   from restored in IO.lift(() => shown.LocalizeAndRestore(dialog.Identity))
                   from help in dialog.Help.Traverse(topic => HostEvent.Of<EventArgs>(h => shown.HelpButtonClick += h, h => shown.HelpButtonClick -= h).Within(_ => topic.Show)).As()
                   select unit,
               dialog.Redraw.Match(
                   Some: redraw => Commits.Commit(doc, dialog.Title.Local, applied.Post(true), redraw).Map(static _ => unit),
                   None: () => applied.Post(true)),
               applied.Post(false)).Ensuring(applied.Complete())
           select presented;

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
                | @catch(static error => error.Is(Errors.Cancelled), error => reverted >> IO.fail<Unit>(error))
            from done in applied
            select unit).Bracket();

    // --- [POPOVERS]

    internal static IO<Unit> Popped(HostView.Popover popover, Eto.Forms.Control owner, Option<Eto.Drawing.RectangleF> frame)
        => from owned in Products.Owned(
               from document in IO.lift(() => Optional(owner.ParentWindow).Bind(static window => Optional(window as Eto.Forms.Form)).Bind(static form => Optional(form.GetRhinoDoc())))
               from mounted in HostedView.Opened(popover, new RowScope(popover.Identity, document, new CommitMode.Immediate()))
               from made in use(() => new Eto.Forms.Popover { Content = mounted.Content, Behavior = popover.Behavior })
               from styled in IO.lift(mounted.Content.UseRhinoStyle)
               from listened in mounted.Listen
               select made)
           from closed in HostEvent.Of<EventArgs>(h => owned.Value.Closed += h, h => owned.Value.Closed -= h).Within(_ => owned.Release).Scoped(owned.Scope)
           from shown in IO.lift(() => owned.Value.Show(owner, frame.ToNullable(), popover.Position))
           select unit;
}
