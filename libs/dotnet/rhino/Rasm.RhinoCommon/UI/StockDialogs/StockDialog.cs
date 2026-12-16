using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record StockDialog<TAnswer>(LocalizeStringPair Title) where TAnswer : notnull {
    public Option<Preference<bool>> Suppression { get; init; }

    public IO<Option<TAnswer>> Ask(Option<RhinoDoc> owner = default)
        => (StockDialog.Attended >> Suppression.Match(
            Some: shows => StockDialog.Suppressing(shows, box => Shown(owner, Some(box))),
            None: () => Shown(owner, None).Map(static answer => Some(answer)))).OnMainThread;

    internal abstract IO<TAnswer> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box);
}

public sealed record MessageDialog(LocalizeStringPair Title, LocalizeStringPair Text) : StockDialog<ShowMessageResult>(Title) {
    public ShowMessageButton Buttons { get; init; } = ShowMessageButton.OK;
    public ShowMessageIcon Icon { get; init; } = ShowMessageIcon.None;
    public ShowMessageDefaultButton Default { get; init; } = ShowMessageDefaultButton.Button1;
    public ShowMessageOptions Options { get; init; }
    public ShowMessageMode Mode { get; init; } = ShowMessageMode.ApplicationModal;

    internal override IO<ShowMessageResult> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => IO.lift(() => Dialogs.ShowMessage(StockDialog.Parent(owner), Text.Local, Title.Local, Buttons, Icon, Default, Options, Mode));
}

public sealed record AboutDialog(LocalizeStringPair Title) : StockDialog<Unit>(Title) {
    public bool Forced { get; init; }

    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box) => IO.lift(() => Dialogs.ShowAboutDialog(Forced));
}

public sealed record SunDialog(LocalizeStringPair Title, Sun Sun) : StockDialog<Unit>(Title) {
    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowSunDialog(Sun), unit));
}

public sealed record MenuDialog(Seq<Seq<CommandItem<IO<Unit>>>> Groups, System.Drawing.Point At) : StockDialog<Unit>(new LocalizeStringPair("", "")) {

    // --- [CONTEXT_MENU]

    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => from groups in Groups.Map(static items => items.Bind(static item => item.Runs).Filter(static run => run.Presentation.Platforms.IsCurrent))
               .Filter(static runs => !runs.IsEmpty).MapM(runs => runs.MapM(run => ContextItem(run, owner)))
           let rows = groups.Intersperse(Seq((Text: "", Mode: 0, Run: Option<IO<Unit>>.None))).Flatten().Strict()
           from chosen in StockDialog.Answered(() => rows.At(Dialogs.ShowContextMenu(rows.Map(static row => row.Text), At, rows.Map(static row => row.Mode))).Bind(static row => row.Run))
           from ran in chosen
           select unit;

    private static IO<(string Text, int Mode, Option<IO<Unit>> Run)> ContextItem(CommandItem<IO<Unit>>.Run run, Option<RhinoDoc> owner)
        => run.Read(owner).Map(state => (
            run.Presentation.Text,
            Mode: (state.Marked.IfNone(noneValue: false) ? 2 : 0) + (state.Enabled ? 0 : 1),
            Run: Conversions.Present(state.Enabled, run.Action)));

    // --- [TRAY_MENU]

    internal static IO<Eto.Forms.ContextMenu> Menu(Seq<Seq<CommandItem<IO<Unit>>>> groups)
        => Items(groups, None).Bind(static items => use(() => new Eto.Forms.ContextMenu(items)));

    private static IO<Seq<Eto.Forms.MenuItem>> Items(Seq<Seq<CommandItem<IO<Unit>>>> groups, Option<ItemRule> parent)
        => groups.Map(group => group.Filter(static item => item.Presentation.Platforms.IsCurrent))
            .Filter(static group => !group.IsEmpty)
            .MapM(group => group.MapM(item => Item(item, parent)))
            .Bind(static built => built.Map((group, index) => index == 0
                ? IO.pure(group)
                : use(static () => new Eto.Forms.SeparatorMenuItem()).Map(separator => group.Cons(separator)))
                .MapM(identity).Map(static groups => groups.Flatten().Strict()));

    private static IO<Eto.Forms.MenuItem> Item(CommandItem<IO<Unit>> item, Option<ItemRule> parent)
        => item switch {
            CommandItem<IO<Unit>>.Run run => Pressed(run.Within(parent)),
            CommandItem<IO<Unit>>.Choice choice => choice.Runs.Filter(static run => run.Presentation.Platforms.IsCurrent).MapM(run => Pressed(run.Within(parent)))
                .Bind(members => Nested(choice.Presentation, members)),
            CommandItem<IO<Unit>>.Menu menu => Items(menu.Groups, (from outer in parent from inner in menu.Enabled select outer & inner) | parent | menu.Enabled)
                .Bind(items => Nested(menu.Presentation, items)),
            CommandItem<IO<Unit>>.Link link => link.Runs.Head.Map(run => Pressed(run.Within(parent)))
                .IfNone(() => use(() => new Eto.Forms.ButtonMenuItem { Text = link.Presentation.Text, Enabled = false }).Map(static item => (Eto.Forms.MenuItem)item)),
        };

    private static IO<Eto.Forms.MenuItem> Nested(Presentation presentation, Seq<Eto.Forms.MenuItem> items)
        => from nested in use(() => new Eto.Forms.ButtonMenuItem { Text = presentation.Text })
           from added in IO.lift(() => nested.Items.AddRange(items))
           select (Eto.Forms.MenuItem)nested;

    private static IO<Eto.Forms.MenuItem> Pressed(CommandItem<IO<Unit>>.Run run)
        => from command in use(() => new Eto.Forms.Command((_, _) => ignore(Session.StartAsync(run.Action))))
           from made in run.Marked.IsSome
               ? use(() => new Eto.Forms.CheckMenuItem { Text = run.Presentation.Text, Command = command }).Map(static item => (Eto.Forms.MenuItem)item)
               : Button(run, command)
           let validate = IO.lift(static () => Optional(RhinoDoc.ActiveDoc)).Bind(owner => run.Read(owner)).Bind(state => IO.lift(() => {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StockDialog {
    internal static IO<Unit> Attended => IO.lift(static () => guard(!RhinoApp.IsRunningUnattended, Errors.Cancelled).ToFin());

    internal static Eto.Forms.Window Parent(Option<RhinoDoc> owner)
        => owner.Bind(static doc => Optional(RhinoEtoApp.MainWindowForDocument(doc))).IfNone(static () => RhinoEtoApp.MainWindow);

    internal static IO<T> Answered<T>(Func<Option<T>> show) => IO.lift(() => show().ToFin(Errors.Cancelled));

    internal static IO<Option<T>> Suppressing<T>(Preference<bool> shows, Func<Eto.Forms.CheckBox, IO<T>> show) where T : notnull
        => shows.Read.Bind(showing => iff(showing,
            (from box in use(static () => new Eto.Forms.CheckBox { Text = LocalText.Of("Do not show again").Local })
             from answer in show(box)
             from kept in when(box.Checked is true, shows.Write(value: false)).As()
             select Some(answer)).Bracket(),
            IO.pure(Option<T>.None)).As());
}
