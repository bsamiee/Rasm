using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rhino.PlugIns;

namespace Arches;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class ArchesPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Load = [Hosts.Follow(ArchState.Definition, ArchHandles.Of)],
        Commands = [ArchCommand.Definition],
        Toolbars = new CommandAppearance(nameof(Arches), nameof(Arches)) switch {
            var appearance => new RuiFile {
                Groups = [new ToolbarGroupRow(appearance, IterableNE.create(new ToolbarTab(new ToolbarRow(
                    appearance,
                    from family in toSeq(ArchFamily.Items)
                    select (from type in family.Types
                            let button = new CommandAppearance(type.Key, type.Caption) { Help = type.Help, Icon = new IconResource(typeof(ArchesPlugIn).Assembly, $"{type.Key}.svg") }
                            let macro = new Macro(ArchCommand.Definition, [new ScriptStep.Assign(nameof(ArchChoice.Type), new ScriptValue.Named(type.Key))])
                            select (Command<Macro>)new Command<Macro>.Run(button, macro) {
                                Alternate = new Command<Macro>.Run(
                                    button with { Help = $"{type.Help}, from midpoint" },
                                    macro with { Steps = macro.Steps.Add(new ScriptStep.Assign(nameof(ArchStage.Starting.BothSides), new ScriptValue.Named(LabelPair.NoYes.On))) }),
                            })))))],
            },
        },
    };
}
