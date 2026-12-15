using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Settings;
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

    // --- [ASKING]

    public IO<Answer<TAnswer>> Ask(Option<RhinoDoc> owner = default)
        => Attended >> Suppression.Match(
            Some: shows => Suppressing(shows, box => Shown(owner, Some(box))),
            None: () => Shown(owner, None).Map(static Answer<TAnswer> (answer) => new Answer<TAnswer>.Given(answer)));

    internal abstract IO<TAnswer> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box);

    internal static IO<Unit> Attended => IO.lift(static () => guard(!RhinoApp.IsRunningUnattended, Errors.Cancelled).ToFin());

    internal static Eto.Forms.Window Parent(Option<RhinoDoc> owner)
        => owner.Bind(static doc => Optional(RhinoEtoApp.MainWindowForDocument(doc))).IfNone(static () => RhinoEtoApp.MainWindow);

    internal static IO<T> Answered<T>(Func<Option<T>> show) => IO.lift(() => show().ToFin(Errors.Cancelled));

    internal static IO<Answer<TAnswer>> Suppressing(Preference<bool> shows, Func<Eto.Forms.CheckBox, IO<TAnswer>> show)
        => shows.Read.Bind(showing => iff(showing,
            (from box in use(static () => new Eto.Forms.CheckBox { Text = LocalText.Of("Do not show again").Local })
             from answer in show(box)
             from kept in when(box.Checked is true, shows.Write(false)).As()
             select (Answer<TAnswer>)new Answer<TAnswer>.Given(answer)).Bracket(),
            IO.pure<Answer<TAnswer>>(new Answer<TAnswer>.Suppressed())).As());
}

public sealed record MessageDialog(LocalizeStringPair Title, LocalizeStringPair Text) : StockDialog<ShowMessageResult>(Title) {
    public ShowMessageButton Buttons { get; init; } = ShowMessageButton.OK;
    public ShowMessageIcon Icon { get; init; } = ShowMessageIcon.None;
    public ShowMessageDefaultButton Default { get; init; } = ShowMessageDefaultButton.Button1;
    public ShowMessageOptions Options { get; init; }
    public ShowMessageMode Mode { get; init; } = ShowMessageMode.ApplicationModal;

    internal override IO<ShowMessageResult> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => IO.lift(() => Dialogs.ShowMessage(Parent(owner), Text.Local, Title.Local, Buttons, Icon, Default, Options, Mode));
}

public sealed record AboutDialog(LocalizeStringPair Title) : StockDialog<Unit>(Title) {
    public bool Forced { get; init; }

    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box) => IO.lift(() => Dialogs.ShowAboutDialog(Forced));
}

public sealed record SunDialog(LocalizeStringPair Title, Sun Sun) : StockDialog<Unit>(Title) {
    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box) => Answered(() => Conversions.Present(Dialogs.ShowSunDialog(Sun), unit));
}

public sealed record MenuDialog(Seq<Seq<CommandItem<IO<Unit>>>> Groups, System.Drawing.Point At, RowScope Scope) : StockDialog<Unit>(new LocalizeStringPair("", "")) {

    // --- [CONTEXT_MENU]

    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => from groups in Groups.MapM(group => group.Bind(static item => item.Runs).MapM(run => Stated(run, Scope)))
           let rows = groups
               .Map(static group => group.Map(static row => (Text: row.Run.Presentation.Text, Mode: (row.Marked.IfNone(false) ? 2 : 0) + (row.Enabled ? 0 : 1), Run: Some(row.Run))))
               .Intersperse(Seq((Text: string.Empty, Mode: 0, Run: Option<CommandItem<IO<Unit>>.Run>.None)))
               .Flatten()
               .Strict()
           from chosen in Answered(() => Conversions.Present(Dialogs.ShowContextMenu(rows.Map(static row => row.Text), At, rows.Map(static row => row.Mode))).Bind(rows.At).Bind(static row => row.Run))
           from ran in chosen.Action
           select unit;

    // --- [TRAY_MENU]

    internal static IO<Eto.Forms.ContextMenu> Menu(Seq<Seq<CommandItem<IO<Unit>>>> groups, RowScope scope)
        => Items(groups, scope).Bind(static items => use(() => new Eto.Forms.ContextMenu(items)));

    private static IO<Seq<Eto.Forms.MenuItem>> Items(Seq<Seq<CommandItem<IO<Unit>>>> groups, RowScope scope)
        => groups.MapM(group => group.MapM(item => Item(item, scope)))
            .Map(static built => built.Map(static (group, index) => index is 0 ? group : group.Cons(new Eto.Forms.SeparatorMenuItem())).Flatten().Strict());

    private static IO<Eto.Forms.MenuItem> Item(CommandItem<IO<Unit>> item, RowScope scope)
        => item switch {
            CommandItem<IO<Unit>>.Run run => Stated(run, scope).Bind(Pressed),
            CommandItem<IO<Unit>>.Choice choice => choice.Members.MapM(run => Stated(run, scope).Bind(Pressed)).Bind(members => Nested(choice.Presentation, members)),
            CommandItem<IO<Unit>>.Menu menu => Items(menu.Groups, scope).Bind(items => Nested(menu.Presentation, items)),
            CommandItem<IO<Unit>>.Link link => link.Primary.Map(primary => Stated(primary, scope).Bind(Pressed))
                .IfNone(() => IO.pure<Eto.Forms.MenuItem>(new Eto.Forms.ButtonMenuItem { Text = link.Presentation.Text, Enabled = false })),
        };

    private static IO<Eto.Forms.MenuItem> Nested(Presentation presentation, Seq<Eto.Forms.MenuItem> items)
        => from nested in IO.lift(() => new Eto.Forms.ButtonMenuItem { Text = presentation.Text })
           from added in IO.lift(() => nested.Items.AddRange(items))
           select (Eto.Forms.MenuItem)nested;

    private static IO<Eto.Forms.MenuItem> Pressed((CommandItem<IO<Unit>>.Run Run, bool Enabled, Option<bool> Marked) row)
        => from image in row.Run.Presentation.Drawn.Traverse(static icon => Icons.Frames(icon, IconSlot.Small)).As()
           let pressed = new Eto.Forms.Command((_, _) => ignore(Session.Run(row.Run.Action)))
           select row.Marked.Match(
               Some: marked => (Eto.Forms.MenuItem)new Eto.Forms.CheckMenuItem { Text = row.Run.Presentation.Text, Enabled = row.Enabled, Checked = marked, Command = pressed },
               None: () => new Eto.Forms.ButtonMenuItem { Text = row.Run.Presentation.Text, Enabled = row.Enabled, Image = image.ValueUnsafe(), Command = pressed });

    private static IO<(CommandItem<IO<Unit>>.Run Run, bool Enabled, Option<bool> Marked)> Stated(CommandItem<IO<Unit>>.Run run, RowScope scope)
        => from enabled in run.Enabled.Map(gate => scope.Document.Map(gate).IfNone(IO.pure(true))).IfNone(IO.pure(true))
           from marked in run.Marked.Traverse(gate => scope.Document.Map(gate).IfNone(IO.pure(false))).As()
           select (run, enabled, marked);
}
