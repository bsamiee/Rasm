using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.UI;
using Rhino.UI.Forms;

namespace Rasm.RhinoCommon.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Showing {

    // --- [WINDOWS]

    public static IO<Form> Show(View.Window row, RhinoDoc doc)
        => IO.lift(() => toSeq(EtoExtensions.WindowsFromDocument<HostedWindow>(doc)).Find(open => open.Row.Identity == row.Identity)).Bind(open => open.Match(
            Some: static found => IO.lift(found.BringToFront).Map(_ => (Form)found),
            None: () =>
                from window in IO.lift(() => new HostedWindow(row, doc))
                from prepared in Products.Transfer(() => window, held => Opened(held, doc).Scoped(held.Hosted.Scope))
                from shown in IO.lift(() => window.Show(doc))
                select (Form)window));

    private static IO<Unit> Opened(HostedWindow window, RhinoDoc doc)
        => from held in window.Hosted.Realizing
           from main in IO.lift(Conversions.Required(RhinoEtoApp.MainWindowForDocument(doc)))
           from icon in window.Row.Icon.TraverseM(art => Icons.Themed(art, IconSlot.Small, window, frames => window.Icon = frames)).As()
           from configured in IO.lift(() => {
               (window.Title, window.Content) = (window.Row.Title.Local, held.Frame);
               window.UseRhinoStyle();
               window.ClientSize = Size.Ceiling(held.Frame.GetPreferredSize());
               window.Row.Configure.Iter(configure => configure(window));
               window.Location = Eto.Drawing.Point.Round((PointF)main.Bounds.Center - (SizeF)window.Size / 2f);
               window.LocalizeAndRestore(window.Row.Identity);
           })
           from edges in ViewOps.Loaded(window, held.Body.Showing)
           select unit;

    // --- [DIALOGS]

    public static IO<Answer<Unit>> Show(View.Dialog row, RhinoDoc doc)
        => row.Suppression.Match(
            Some: shows => Suppressing(shows, box => Presented(row, doc, Some(box))),
            None: () => Presented(row, doc, None).Map(static Answer<Unit> (accepted) => new Answer<Unit>.Given(accepted)));

    private static IO<Unit> Presented(View.Dialog row, RhinoDoc doc, Option<CheckBox> box)
        => (from attended in s_attended
            from dialog in use(static () => new CommandDialog())
            from body in ViewBody.Open(row, Some(doc), new CommitMode.Deferred(ValueSet.Of([])), None)
            let apply = body.Scope.Apply(body.Group)
            from configured in IO.lift(() => {
                (dialog.Title, dialog.Content, dialog.SavePosition) = (row.Title.Local, body.Content, false);
                dialog.Buttons = row.Cancelable ? CommandDialog.ShowButtons.OKCancel : CommandDialog.ShowButtons.Close;
                dialog.ShowHelpButton = row.Help.IsSome;
                box.Iter(held => dialog.ButtonOptions = held);
                row.Configure.Iter(configure => configure(dialog));
                dialog.UseRhinoStyle();
                dialog.LocalizeAndRestore(row.Identity);
            })
            from shown in body.Shown(visible: true)
            from help in row.Help.Traverse(topic => Subscriptions.On<EventArgs>(h => dialog.HelpButtonClick += h, h => dialog.HelpButtonClick -= h).Attach(_ => topic.Show)).As()
            from accepted in IO.lift(() => Results.Ended(dialog.ShowSemiModal(doc, RhinoEtoApp.MainWindowForDocument(doc))))
                .Catch(static error => error.Is(Errors.Cancelled), error => body.Scope.Revert(body.Group).Bind(_ => IO.fail<Unit>(error)))
            from committed in row.Store.Bind(static store => store.Redraw).Match(
                Some: redraw => Commits.Commit(doc, row.Title.Local, redraw, apply).Map(static done => done.Value),
                None: () => apply)
            select unit).Bracket();

    // --- [PICKS]

    public static IO<T> PushPickButton<T>(Control control, IO<T> pick)
        => from window in IO.lift(() => Conversions.Required(control.ParentWindow))
           from token in cancelToken
           from picked in Products.Captured<T>(answer => IO.lift(() => window.PushPickButton((_, _) => answer(Session.RunSafe(pick, token)))))
           select picked;
}
