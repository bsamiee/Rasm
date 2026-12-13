using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Rhino;
using Rasm.Rhino.Commands;
using Rasm.Rhino.Persistence;
using Rasm.Telemetry;

namespace Rasm.Grasshopper.UI;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Chrome {

    // --- [COMMANDS]

    public static Command Run(Nomen nomen, Func<Canvas, IO<Unit>> run, Keys shortcut = Keys.None, Func<Canvas, bool>? enabled = null)
        => fun((Canvas? canvas) => Optional(canvas).Filter(enabled ?? (static _ => true))) switch {
            var ready => new Command {
                MenuText = nomen.Name,
                ToolTip = nomen.Info,
                Shortcut = shortcut,
                DelegatedCommand = new RelayCommand<Canvas>(
                    canvas => ready(canvas).Iter(held => Shown(nomen, run(held))),
                    canvas => ready(canvas).IsSome),
            },
        };

    public static CheckCommand Toggle(Nomen nomen, Preference<bool> state)
        => new((sender, _) => Shown(nomen,
            from active in state.Read
            from written in state.Write(!active)
            from shown in IO.lift(() => Optional(sender as CheckCommand).Iter(toggle => toggle.Checked = !active))
            select unit)) {
            MenuText = nomen.Name,
            ToolTip = nomen.Info,
            Tag = state,
        };

    private static Unit Shown(Nomen nomen, IO<Unit> effect)
        => Session.Run(
            effect | @catch(
                static error => !error.IsCancellation,
                error => IO.lift(() => (error.IsExceptional
                    ? new Grasshopper2.UI.ErrorFeedback.Error("Unhandled Error", error.ToException()) { Origin = nomen.Name }
                    : new Grasshopper2.UI.ErrorFeedback.Error("Command Failed") { Origin = nomen.Name, Message = error.Message }).ShowModal()) >> IO.fail<Unit>(error)),
            unit,
            nomen.Name);

    private static void Execute(Command command, FlexControl control) {
        command.CommandParameter = control;
        Conversions.Present((command.DelegatedCommand ?? command).CanExecute(control), command).Iter(static ready => ready.Execute());
    }

    private static bool Refreshed(CheckCommand toggle)
        => toggle.Checked = toggle.Tag is Preference<bool> state ? Session.Run(state.Read, toggle.Checked) : toggle.Checked;

    private static Unit Updated(Seq<Command> commands, Action<Command, RelayCommand<Canvas>> relayed)
        => commands.Iter(command => Optional(command as CheckCommand).Match(
            Some: static toggle => Refreshed(toggle),
            None: () => Optional(command.DelegatedCommand as RelayCommand<Canvas>).Iter(relay => relayed(command, relay))));

    // --- [MENUS]

    public static IO<Unit> Editor(Func<Editor, IO<Unit>> attach)
        => IO.lift(static () => Optional(Grasshopper2.UI.Editor.Instance)).Bind(present => present.Match(Some: attach, None: () => Built(attach)));

    private static IO<Unit> Built(Func<Editor, IO<Unit>> attach)
        => from scope in envIO
           from waiting in use(() => EnvIO.New(token: scope.Token))
           from subscribed in IO.liftVAsync(() => ActiveCommands.Changed
               .Choose(static _ => Optional(Grasshopper2.UI.Editor.Instance))
               .Attach(editor => IO.lift(waiting.Dispose) >> IO.liftVAsync(() => attach(editor).RunAsync(scope)))
               .RunAsync(waiting))
           select subscribed;

    public static IO<Unit> Menu(Seq<Command> commands)
        => unless(commands.IsEmpty, Editor(editor =>
            from host in IO.lift(() => (EditorMainMenu)editor.Menu)
            from menu in use(() => {
                SubMenuItem submenu = new() { Text = Session.PlugIn.Name };
                commands.Iter(command => {
                    command.CommandParameter = editor.Canvas;
                    submenu.Items.Add(command);
                });
                host.Items.Insert(host.Items.IndexOf(host.Help), submenu);
                return submenu;
            }, attached => host.Items.Remove(attached))
            let closed = IO.lift(() => Updated(commands, static (command, _) => command.Enabled = true))
            from opening in Subscriptions.Inline<EventArgs>(h => menu.Opening += h, h => menu.Opening -= h).Attach(_ => IO.lift(() => Updated(commands, static (_, relay) => relay.UpdateCanExecute())))
            from closing in Subscriptions.Inline<EventArgs>(h => menu.Closing += h, h => menu.Closing -= h).Attach(_ => closed)
            from settled in closed
            select unit)).As();

    public static IO<Unit> Context(Canvas canvas, Pick kind, Func<SelectionResult, Seq<Command>> rows)
        => Subscriptions.Inline<PopulateContextMenuEventArgs>(h => canvas.PopulateContextMenu += h, h => canvas.PopulateContextMenu -= h).Attach(args => IO.lift(() => (
            from document in Optional(canvas.Document)
            let pick = canvas.ResolvePick(canvas.Map(args.MouseEvent.Location, CoordinateSystem.Control, CoordinateSystem.Content), includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true)
            where pick.Kind == kind && (!canvas.AllowedActions.AllowObjectMenu || document.Objects.Find(pick.ObjectUnderPick) is null)
            let commands = rows(pick)
            where !commands.IsEmpty
            select commands).Iter(commands => {
                args.Menu.AddSeparator();
                Updated(commands, static (_, relay) => relay.UpdateCanExecute());
                commands.Iter(command => {
                    command.CommandParameter = canvas;
                    args.Menu.Items.Add(command);
                });
            })));

    public static IO<Unit> Floating(FlexControl control, FloatingPosition position, Seq<Command> commands)
        => commands.TraverseM(command => use(() => {
            Memo<Color> rest = memo(() => control.FloatingButtons[command.MenuText].Colour);
            control.FloatingButtons.Add(position, command.MenuText, command.ToolTip, click: (button, _) => {
                Execute(command, control);
                Shaded(button, rest.Value);
                return Response.Handled;
            });
            Shaded(control.FloatingButtons[command.MenuText], rest.Value);
            return command.MenuText;

            Unit Shaded(FloatingButton button, Color colour) => Optional(command as CheckCommand).Iter(toggle => button.ModifyColour(Refreshed(toggle) ? SystemColors.Highlight : colour));
        }, name => control.FloatingButtons.Close(name))).As().Map(unit);

    public static IO<Unit> Shortcuts(Canvas canvas, Seq<Command> commands)
        => Subscriptions.Inline<KeyEventArgs>(h => canvas.KeyDown += h, h => canvas.KeyDown -= h).Attach(args => when(args is { Handled: false, KeyData: not Keys.None }, IO.lift(() =>
            commands.Find(command => command.Shortcut == args.KeyData && (command.DelegatedCommand ?? command).CanExecute(canvas)).Iter(command => {
                Execute(command, canvas);
                args.Handled = true;
            }))).As());
}
