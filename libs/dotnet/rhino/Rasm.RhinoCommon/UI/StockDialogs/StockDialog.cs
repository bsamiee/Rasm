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

public closed record Answer<T> where T : notnull {
    public sealed record Given(T Value) : Answer<T>;

    public sealed record Suppressed : Answer<T>;

    internal IO<T> Asked
        => this switch {
            Given { Value: var value } => IO.pure(value),
            Suppressed => IO.fail<T>(Errors.Cancelled),
        };
}

public abstract record StockDialog<TAnswer>(LocalizeStringPair Title) where TAnswer : notnull {
    public Option<Preference<bool>> Suppression { get; init; }

    public IO<Answer<TAnswer>> Ask(Option<RhinoDoc> owner = default)
        => StockDialog.Attended >> Suppression.Match(
            Some: shows => StockDialog.Suppressing(shows, box => Shown(owner, Some(box))),
            None: () => Shown(owner, None).Map(static Answer<TAnswer> (answer) => new Answer<TAnswer>.Given(answer)));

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
    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box) => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowSunDialog(Sun), unit));
}

public sealed record MenuDialog(Seq<Seq<CommandItem<IO<Unit>>>> Groups, System.Drawing.Point At) : StockDialog<Unit>(new LocalizeStringPair("", "")) {

    // --- [CONTEXT_MENU]

    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => from groups in Groups.MapM(items => items.Bind(static item => item.Runs).MapM(run => Stated(run, owner).Map(state => (
               run.Presentation.Text,
               Mode: (state.Marked.IfNone(noneValue: false) ? 2 : 0) + (state.Enabled ? 0 : 1),
               Run: Some(run)))))
           let rows = groups.Intersperse(Seq((Text: "", Mode: 0, Run: Option<CommandItem<IO<Unit>>.Run>.None))).Flatten().Strict()
           from chosen in StockDialog.Answered(() => Conversions.Present(Dialogs.ShowContextMenu(rows.Map(static row => row.Text), At, rows.Map(static row => row.Mode))).Bind(index => rows.At(index)).Bind(static row => row.Run))
           from ran in chosen.Action
           select unit;

    // --- [TRAY_MENU]

    internal static IO<Eto.Forms.ContextMenu> Menu(Seq<Seq<CommandItem<IO<Unit>>>> groups) => Items(groups).Bind(static items => use(() => new Eto.Forms.ContextMenu(items)));

    private static IO<Seq<Eto.Forms.MenuItem>> Items(Seq<Seq<CommandItem<IO<Unit>>>> groups)
        => groups.MapM(static group => group.MapM(Item))
            .Map(static built => built.Map(static (group, index) => index is 0 ? group : new Eto.Forms.SeparatorMenuItem().Cons<Eto.Forms.MenuItem>(group)).Flatten().Strict());

    private static IO<Eto.Forms.MenuItem> Item(CommandItem<IO<Unit>> item)
        => item switch {
            CommandItem<IO<Unit>>.Run run => Pressed(run),
            CommandItem<IO<Unit>>.Choice choice => choice.Runs.MapM(Pressed).Bind(members => Nested(choice.Presentation, members)),
            CommandItem<IO<Unit>>.Menu menu => Items(menu.Groups).Bind(items => Nested(menu.Presentation, items)),
            CommandItem<IO<Unit>>.Link link => link.Runs.Head.Map(Pressed).IfNone(() => IO.pure<Eto.Forms.MenuItem>(new Eto.Forms.ButtonMenuItem { Text = link.Presentation.Text, Enabled = false })),
        };

    private static IO<Eto.Forms.MenuItem> Nested(Presentation presentation, Seq<Eto.Forms.MenuItem> items)
        => from nested in IO.lift(() => new Eto.Forms.ButtonMenuItem { Text = presentation.Text })
           from added in IO.lift(() => nested.Items.AddRange(items))
           select (Eto.Forms.MenuItem)nested;

    private static IO<Eto.Forms.MenuItem> Pressed(CommandItem<IO<Unit>>.Run run)
        => from image in run.Presentation.Drawn.Traverse(static icon => Icons.Frames(icon, IconSlot.Small)).As()
           let pressed = new Eto.Forms.Command((_, _) => ignore(Session.Run(run.Action)))
           let check = run.Marked.Map(_ => new Eto.Forms.CheckMenuItem { Text = run.Presentation.Text, Command = pressed })
           let made = check.Map(static held => (Eto.Forms.MenuItem)held).IfNone(() => new Eto.Forms.ButtonMenuItem { Text = run.Presentation.Text, Image = image.ValueUnsafe(), Command = pressed })
           let validated = Stated(run, Optional(RhinoDoc.ActiveDoc)).Bind(state =>
               IO.lift(() => made.Enabled = state.Enabled).Bind(_ => IO.lift(() => check.Iter(held => held.Checked = state.Marked.IfNone(noneValue: false)))))
           from first in validated
           from follows in HostEvent.Of<EventArgs>(h => made.Validate += h, h => made.Validate -= h).Within(_ => validated)
           select made;

    private static IO<(bool Enabled, Option<bool> Marked)> Stated(CommandItem<IO<Unit>>.Run run, Option<RhinoDoc> owner)
        => from enabled in run.Enabled.Map(rule => rule.Holds(owner)).IfNone(IO.pure(value: true))
           from marked in run.Marked.Traverse(rule => rule.Holds(owner)).As()
           select (enabled, marked);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StockDialog {
    internal static IO<Unit> Attended => IO.lift(static () => guard(!RhinoApp.IsRunningUnattended, Errors.Cancelled).ToFin());

    internal static Eto.Forms.Window Parent(Option<RhinoDoc> owner)
        => owner.Bind(static doc => Optional(RhinoEtoApp.MainWindowForDocument(doc))).IfNone(static () => RhinoEtoApp.MainWindow);

    internal static IO<T> Answered<T>(Func<Option<T>> show) => IO.lift(() => show().ToFin(Errors.Cancelled));

    internal static IO<Answer<T>> Suppressing<T>(Preference<bool> shows, Func<Eto.Forms.CheckBox, IO<T>> show) where T : notnull
        => shows.Read.Bind(showing => iff(showing,
            (from box in use(static () => new Eto.Forms.CheckBox { Text = LocalText.Of("Do not show again").Local })
             from answer in show(box)
             from kept in when(box.Checked is true, shows.Write(value: false)).As()
             select (Answer<T>)new Answer<T>.Given(answer)).Bracket(),
            IO.pure<Answer<T>>(new Answer<T>.Suppressed())).As());
}
