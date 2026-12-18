using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record StockDialog<TAnswer> where TAnswer : notnull {
    public IO<TAnswer> Ask(Option<RhinoDoc> owner = default) => (StockDialog.Attended >> Shown(owner)).OnMainThread;

    internal abstract IO<TAnswer> Shown(Option<RhinoDoc> owner);
}

public sealed record MessageDialog(LocalizeStringPair Title, LocalizeStringPair Text) : StockDialog<ShowMessageResult> {
    public ShowMessageButton Buttons { get; init; } = ShowMessageButton.OK;
    public ShowMessageIcon Icon { get; init; } = ShowMessageIcon.None;
    public ShowMessageDefaultButton Default { get; init; } = ShowMessageDefaultButton.Button1;
    public ShowMessageOptions Options { get; init; }
    public ShowMessageMode Mode { get; init; } = ShowMessageMode.ApplicationModal;

    internal override IO<ShowMessageResult> Shown(Option<RhinoDoc> owner)
        => IO.lift(() => Dialogs.ShowMessage(StockDialog.Parent(owner), Text.Local, Title.Local, Buttons, Icon, Default, Options, Mode));
}

public sealed record AboutDialog : StockDialog<Unit> {
    public bool Forced { get; init; }

    internal override IO<Unit> Shown(Option<RhinoDoc> owner) => IO.lift(() => Dialogs.ShowAboutDialog(Forced));
}

public sealed record SunDialog(Sun Sun) : StockDialog<Unit> {
    internal override IO<Unit> Shown(Option<RhinoDoc> owner) => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowSunDialog(Sun), unit));
}

public sealed record MenuDialog(Seq<Seq<CommandItem<IO<Unit>>>> Groups, System.Drawing.Point At) : StockDialog<Unit> {
    internal override IO<Unit> Shown(Option<RhinoDoc> owner)
        => from groups in Groups.Map(static items => items.Bind(static item => item.Runs).Filter(static run => run.Presentation.Platforms.IsCurrent))
               .Filter(static runs => !runs.IsEmpty).MapM(runs => runs.MapM(run => run.Read(owner).Map(state => (
                   run.Presentation.Text,
                   Mode: (state.Marked.IfNone(noneValue: false) ? 2 : 0) + (state.Enabled ? 0 : 1),
                   Run: Conversions.Present(state.Enabled, run.Action)))))
           let rows = groups.Intersperse(Seq((Text: "", Mode: 0, Run: Option<IO<Unit>>.None))).Flatten().Strict()
           from chosen in StockDialog.Answered(() => rows.At(Dialogs.ShowContextMenu(rows.Map(static row => row.Text), At, rows.Map(static row => row.Mode)))
               .Bind(static row => row.Run))
           from ran in chosen
           select unit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StockDialog {
    internal static IO<Unit> Attended => IO.lift(static () => guard(!RhinoApp.IsRunningUnattended, Errors.Cancelled).ToFin());

    internal static Eto.Forms.Window Parent(Option<RhinoDoc> owner)
        => owner.Bind(static doc => Optional(RhinoEtoApp.MainWindowForDocument(doc))).IfNone(static () => RhinoEtoApp.MainWindow);

    internal static IO<T> Answered<T>(Func<Option<T>> show) => IO.lift(() => show().ToFin(Errors.Cancelled));

    internal static IO<T> Suppressing<T>(Option<Preference<bool>> suppression, T suppressed, Func<Option<Eto.Forms.CheckBox>, IO<T>> show) where T : notnull
        => suppression.Match(
            Some: shows => shows.Read.Bind(showing => iff(showing,
                (from box in use(static () => new Eto.Forms.CheckBox { Text = LocalText.Of("Do not show again").Local })
                 from answer in show(Some(box))
                 from kept in when(box.Checked is true, shows.Write(value: false)).As()
                 select answer).Bracket(),
                IO.pure(suppressed)).As()),
            None: () => show(None));
}
