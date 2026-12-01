using Rasm.Rhino;
using Rasm.Rhino.Commands;
using Rasm.Rhino.PlugIns;
using Rasm.Rhino.UI;
using Rasm.Rhino.UI.Rows;
using Rasm.Rhino.UI.Styling;
using Rasm.Rhino.Widgets;
using Rhino.PlugIns;

namespace Arches;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class ArchesPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Load = [Hosts.Follow(ArchObjects.Definition, ArchHandles.Of)],
        Commands = toSeq(ArchFamily.Items).Map(static family =>
            (PlugInCommand)new CommandDefinition<CommandInput.Run>(family.Command, new CommandInput.Run((doc, _, _) => ArchPrompts.Run(doc, family)))),
        Toolbars = new CommandFace(nameof(Arches), nameof(Arches)) switch {
            var face => new RuiFile {
                Groups = [new ToolbarGroupRow(face, IterableNE.create(new ToolbarTab(new ToolbarRow(
                    face,
                    from family in toSeq(ArchFamily.Items)
                    select (from arch in family.Choices
                            let button = new CommandFace(arch.Key, arch.Caption) { Help = arch.Help, Icon = new IconResource(typeof(ArchesPlugIn).Assembly, $"{arch.Key}.svg") }
                            let macro = new Macro(family.Command, [new ScriptStep.Assign(ArchPrompts.Type, new ScriptValue.Named(arch.Key))])
                            select (Command<Macro>)new Command<Macro>.Run(button, macro) {
                                Alternate = new Command<Macro>.Run(
                                    button with { Help = $"{arch.Help}, both sides from the middle" },
                                    macro with { Steps = macro.Steps.Add(new ScriptStep.Assign(ArchPrompts.BothSides, new ScriptValue.Named(LabelPair.NoYes.On))) }),
                            })))))],
            },
        },
    };
}
