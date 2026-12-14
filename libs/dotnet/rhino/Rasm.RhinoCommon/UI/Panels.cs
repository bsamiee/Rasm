using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Commands;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class WindowLayout {
    public static readonly WindowLayout Restored = new("WindowLayout");
    public static readonly WindowLayout Saved = new("SaveWindowLayout");

    private string Command { get; }

    public IO<Unit> Run(RhinoDoc doc, string name)
        => new Macro(Command, [new ScriptStep.Literal(new ScriptValue.Quoted(name)), ScriptStep.Enter]) { Entry = MacroEntry.Input, Scripted = true }.Run(doc);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Showing {

    // --- [PLACEMENT]

    public static IO<Unit> Show(View.Panel row, Panels.FloatPanelMode mode = Panels.FloatPanelMode.Show)
        => row.Placement.Switch(
            (Panel: row.Identity.GUID, Mode: mode),
            last: static (at, _) => Docked(at.Panel, at.Mode, IO.pure(Option<Guid>.None)),
            into: static (at, into) => Docked(at.Panel, at.Mode, IO.pure(Some(into.DockBar))),
            beside: static (at, beside) => Docked(at.Panel, at.Mode, IO.lift(() => Conversions.Present(Panels.PanelDockBar(beside.Panel)))),
            floating: static (at, _) => Products.Accepted(() => Panels.FloatPanel(at.Panel, at.Mode)));

    private static IO<Unit> Docked(Guid panel, Panels.FloatPanelMode mode, IO<Option<Guid>> dockBar)
        => mode switch {
            Panels.FloatPanelMode.Show => dockBar.Bind(found => IO.lift(() => found.Match(
                Some: bar => { Panels.OpenPanel(bar, panel, makeSelectedPanel: true); },
                None: () => Panels.OpenPanel(panel, makeSelectedPanel: true)))),
            Panels.FloatPanelMode.Hide => IO.lift(() => Panels.ClosePanel(panel)),
            Panels.FloatPanelMode.Toggle => IO.lift(() => Panels.IsPanelVisible(panel, isSelectedTab: true))
                .Bind(shown => Docked(panel, shown ? Panels.FloatPanelMode.Hide : Panels.FloatPanelMode.Show, dockBar)),
        };

    // --- [ICONS]

    public static IO<Unit> Icon(View.Panel row, IconResource icon)
        => Icons.DrawingIcon(icon, IconSlot.PanelTab).Bind(drawn => IO.lift(() => Panels.ChangePanelIcon(row.Identity, drawn)));

    // --- [TOOLBARS]

    public static IO<Seq<ToolbarGroup>> Groups(Guid file)
        => IO.lift(() => Toolbars.OpenGroups(file).ToFin(Fault.Of(RhinoReason.Missing, file)));

    public static Preference<bool> Sidebar { get; } =
        Preference.Property(static () => ToolbarFileCollection.SidebarIsVisible, static shown => ToolbarFileCollection.SidebarIsVisible = shown);

    // --- [EVENTS]

    public static DocumentEvent<PanelEventArgs> Changed(View.Panel row)
        => Subscriptions.Merged(
                Subscriptions.On<ShowPanelEventArgs>(static h => Panels.Show += h, static h => Panels.Show -= h).Choose(static args => Some<PanelEventArgs>(args)),
                Subscriptions.On<PanelEventArgs>(static h => Panels.Closed += h, static h => Panels.Closed -= h))
            .Choose(args => Conversions.Present(args.PanelId == row.Identity.GUID, args))
            .Documents(static args => args.DocumentSerialNumber);

    // --- [COMMANDS]

    public static CommandDefinition<CommandInput.Run> Command(View.Panel row)
        => new(RhinoGet.StringToCommandOptionName(row.Caption), new CommandInput.Run((doc, mode, _) =>
            (mode is RunMode.Scripted
                ? Getters.Choice(doc, new GetterRequest<GetOption, Panels.FloatPanelMode>(row.Caption) {
                    Options = toSeq(Enum.GetValues<Panels.FloatPanelMode>()).Map(static action => OptionSpec.Plain(action.ToString(), None, hidden: false, _ => IO.pure(action))),
                })
                : IO.pure(Panels.FloatPanelMode.Toggle))
            .Bind(action => Show(row, action)))) { Help = row.Help };
}
